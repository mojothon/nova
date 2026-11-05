"""Pure-Mojo home for the in-memory response cache.

Why an ``mmap`` at a fixed address
----------------------------------

The store has to be **process-wide**: the middleware builds a fresh
``ResponseCache`` per request, and all of them must see the same entries.
Mojo has no global variables, so there is nowhere in the language to put
it. The home is therefore a mapping at a fixed address — the same device
``nova.observability.trace.native`` uses for its span store, and where
this pattern comes from.

What lives in the mapping is only a **pointer**. The store itself is an
ordinary Mojo value on the heap, allocated on first use and never freed
(a singleton that has to outlive every caller; there is no shutdown hook
to free it from). Keeping the entries in Mojo rather than inside the
mapping is what lets them hold ``String`` and ``List[UInt8]`` of any
length: no chunk allocator to write, and no ceiling on how large a
cached response body may be.

The mutex needs no initialiser: ``mmap`` zero-fills, and glibc's
``PTHREAD_MUTEX_INITIALIZER`` is all zeroes.

Two homes, one implementation
-----------------------------

``ResponseCache`` can own its store (a fresh instance is then isolated,
which is what ``ResponseCache()`` has always meant) or point at the
process-wide one. The operations below only ever see a pointer, so the
two homes cost exactly one code path.
"""

from std.collections import Dict, List
from std.ffi import c_int, c_size_t, external_call
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc

from nova.core.clock import wall_clock_ns
from nova.core.mmap import map_anonymous, map_failed, ptr_at, raw_msync

# ── The home ────────────────────────────────────────────────────────────────

comptime _ARENA_ADDR = 0x200000100000
"""Fixed mapping address.

64 KiB clear of the trace span home (``0x2000_0000_0000``, 4 KiB long),
so the two can never overlap.
"""

comptime _ARENA_LEN = 4096
comptime _PROT_RW = 3  # PROT_READ | PROT_WRITE
comptime _MAP_FLAGS = 0x02 | 0x20 | 0x100000
# MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE
comptime _MS_ASYNC = 1

comptime _SLOT_MAGIC = 0
comptime _SLOT_STORE = 1
comptime _SLOT_VERIFIED = 2
comptime _MUTEX_OFF = 24  # byte offset: slot 3, 8-byte aligned
comptime _MAGIC = 0x4E4F564143484331  # "NOVACHC1"


def _slot_addr(i: Int) -> Int:
    return _ARENA_ADDR + i * 8


def _slot_load(i: Int) -> Int:
    return Pointer[Int, MutUntrackedOrigin](
        unsafe_from_address=_slot_addr(i)
    ).unsafe_offset(0)[]


def _slot_store(i: Int, v: Int):
    Pointer[Int, MutUntrackedOrigin](
        unsafe_from_address=_slot_addr(i)
    ).unsafe_offset(0).unsafe_write(v)


def _cache_arena() raises -> Int:
    """Make sure the home exists and is *ours*; return its address.

    ``MAP_FIXED_NOREPLACE`` answers ``MAP_FAILED`` both when the address
    was already taken and when the mapping failed outright, and Mojo has
    nowhere to remember which happened — so the two are told apart by
    looking at what is there: mapped by us the first time, the magic is
    present; taken by somebody else, it is mapped but the magic is not.

    The second case is the bad one and must not be silent: without this
    check every entry would be written into whatever memory the host
    happened to have at this address. ``msync`` is what reports an
    unmapped range *without* faulting, unlike a plain load.
    """
    var r = map_anonymous(_ARENA_ADDR, _ARENA_LEN, _PROT_RW, _MAP_FLAGS)
    if not map_failed(r):
        _slot_store(_SLOT_MAGIC, _MAGIC)
        _slot_store(_SLOT_VERIFIED, 1)
        return _ARENA_ADDR
    if _slot_load(_SLOT_MAGIC) == _MAGIC and _slot_load(_SLOT_VERIFIED) == 1:
        return _ARENA_ADDR
    if (
        raw_msync(ptr_at(_ARENA_ADDR), c_size_t(_ARENA_LEN), c_int(_MS_ASYNC))
        != 0
    ):
        raise Error(
            "cache: the store's fixed home could not be mapped, so no"
            " response can be cached"
        )
    if _slot_load(_SLOT_MAGIC) != _MAGIC:
        raise Error(
            "cache: the store's fixed home is mapped by something else, so"
            " no response can be cached"
        )
    _slot_store(_SLOT_VERIFIED, 1)
    return _ARENA_ADDR


def _lock():
    _ = external_call["pthread_mutex_lock", c_int](
        Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(_ARENA_ADDR + _MUTEX_OFF)
        )
    )


def _unlock():
    _ = external_call["pthread_mutex_unlock", c_int](
        Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(_ARENA_ADDR + _MUTEX_OFF)
        )
    )


def cache_store_lock():
    """Enter the shared store's critical section.

    Only the shared home needs it — an instance-private store is reached
    by one thread at a time by construction. Callers hold it around a
    single operation, never across a request: the read-modify-write of a
    lookup (find, expiry check, recency move) is the unit that has to be
    atomic, and holding it longer would serialise every request.
    """
    _lock()


def cache_store_unlock():
    """Leave the shared store's critical section — see :func:`cache_store_lock`."""
    _unlock()


# ── Entries and the store ───────────────────────────────────────────────────


struct CacheEntryData(Copyable, Movable):
    """One cached response, in the form Mojo keeps it in."""

    var etag: String
    var body: List[UInt8]
    var content_type: String
    var status: Int
    var cached_at_ns: Int
    var ttl_s: Float64

    def __init__(
        out self,
        etag: String,
        body: List[UInt8],
        content_type: String,
        status: Int,
        ttl_s: Float64,
    ):
        self.etag = etag
        self.body = body.copy()
        self.content_type = content_type
        self.status = status
        self.cached_at_ns = wall_clock_ns()
        self.ttl_s = ttl_s


def _ttl_ran_out(cached_at_ns: Int, ttl_s: Float64) -> Bool:
    """Whether the TTL has elapsed, measured against the wall clock in ns.

    ⚠️ There is deliberately **no** "non-positive means forever" branch: a
    zero or negative TTL must read as *already stale*, because
    ``now - cached_at`` is never negative and so the comparison holds
    without sleeping — which is exactly how the expiry tests express
    expiry (``ttl=-1.0``). Reading it the other way turns every expired
    entry into a permanent one.
    """
    var deadline_ns = Int(ttl_s * 1_000_000_000.0)
    return (wall_clock_ns() - cached_at_ns) > deadline_ns


def _drop_from_order(mut order: List[String], key: String):
    """Remove *key* from the recency list; a no-op when it is not there.

    Hand-rolled rather than reached for through a ``List`` method whose
    exact spelling varies — this only needs indexing, writing and slicing
    the tail off.
    """
    var i = 0
    while i < len(order):
        if order[i] == key:
            break
        i += 1
    if i >= len(order):
        return
    while i + 1 < len(order):
        order[i] = order[i + 1]
        i += 1
    order.resize(len(order) - 1, "")


struct CacheStore(Movable):
    """A TTL cache of responses: a map plus the order they were touched in.

    The recency list is kept explicitly because a Mojo ``Dict`` makes no
    promise about iteration order, while "evict the least recently used"
    depends on it — the Python dict this replaced did preserve insertion
    order, so this is the part that has to be spelled out.
    """

    var entries: Dict[String, CacheEntryData]
    var order: List[String]
    """Keys from least to most recently touched."""

    def __init__(out self):
        self.entries = Dict[String, CacheEntryData]()
        self.order = List[String]()

    def get(mut self, key: String) raises -> Optional[CacheEntryData]:
        """A live entry, or ``None`` — expired ones are dropped, not served.

        A hit moves the key to the newest end, so eviction removes the
        least recently *used* entry rather than merely the oldest written
        one.
        """
        var found = self.entries.get(key)
        if not found:
            return None
        var e = found.value().copy()
        if _ttl_ran_out(e.cached_at_ns, e.ttl_s):
            self.remove(key)
            return None
        _drop_from_order(self.order, key)
        self.order.append(key)
        return e^

    def set(mut self, key: String, entry: CacheEntryData, max_entries: Int) raises:
        """Store *entry*, then evict down to *max_entries* (oldest first).

        ``max_entries <= 0`` means unbounded.
        """
        _drop_from_order(self.order, key)
        self.entries[key] = entry.copy()
        self.order.append(key)
        if max_entries > 0:
            while len(self.order) > max_entries:
                # A copy, not a borrow: ``remove`` takes ``mut self``, and
                # handing it a reference into ``self.order`` aliases.
                var oldest = String(self.order[0])
                self.remove(oldest)

    def remove(mut self, key: String) raises:
        _drop_from_order(self.order, key)
        if self.entries.get(key):
            _ = self.entries.pop(key)

    def remove_prefix(mut self, prefix: String) raises:
        var doomed = List[String]()
        for i in range(len(self.order)):
            if self.order[i].find(prefix) == 0:
                doomed.append(self.order[i])
        for i in range(len(doomed)):
            self.remove(doomed[i])

    def clear(mut self) raises:
        self.entries = Dict[String, CacheEntryData]()
        self.order = List[String]()

    def purge_expired(mut self) raises -> Int:
        var dead = 0
        var doomed = List[String]()
        for i in range(len(self.order)):
            var k = self.order[i]
            if _ttl_ran_out(
                self.entries[k].cached_at_ns, self.entries[k].ttl_s
            ):
                doomed.append(k)
        for i in range(len(doomed)):
            self.remove(doomed[i])
            dead += 1
        return dead

    def live_size(mut self) raises -> Int:
        _ = self.purge_expired()
        return len(self.order)

    def live_keys(mut self) raises -> List[String]:
        _ = self.purge_expired()
        return self.order.copy()


def _shared_store_addr() raises -> Int:
    """The process-wide store's address, allocated on first use."""
    _ = _cache_arena()
    return _shared_store_addr_unchecked()


def _shared_store_addr_unchecked() raises -> Int:
    var a = _slot_load(_SLOT_STORE)
    if a != 0:
        return a
    _lock()
    a = _slot_load(_SLOT_STORE)
    if a == 0:
        var p = unsafe_alloc[CacheStore](1)
        p.unsafe_offset(0).unsafe_write(CacheStore())
        a = Int(p)
        _slot_store(_SLOT_STORE, a)
    _unlock()
    return a


def shared_cache_store() raises -> Pointer[CacheStore, MutUntrackedOrigin]:
    """The process-wide store.

    Thread safety is the mutex in the home, not anything in Mojo: two
    workers can be in :meth:`CacheStore.get` at once, and the whole
    read-modify-write (lookup, expiry check, recency move) has to be one
    critical section. Callers hold it around each operation, never across
    a request.
    """
    return Pointer[CacheStore, MutUntrackedOrigin](
        unsafe_from_address=_shared_store_addr()
    ).unsafe_offset(0)
