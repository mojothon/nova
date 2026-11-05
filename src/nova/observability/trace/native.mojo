"""Trace 的 Mojo 原生载体 —— 进程级 span store 与每线程当前上下文.

Fifth layer of the ``nova.observability.trace`` package: where recorded
spans and the current span *live*. Consumed by ``span`` (which writes
them) and ``export`` / ``otlp`` (which read them out).

Why not the Python containers they replace: every step of a span's life
reads and writes both, and each of those was a Python crossing (GIL plus
object creation) — measured at ~85 µs per request. Here they are Mojo
values, and Python only re-enters the picture once, at export.

The catch, and why this file looks the way it does: **Mojo has no global
variables** (``error: global variables are not supported`` — only
``comptime`` constants). Anything that has to survive between calls
therefore needs a home outside Mojo. This one is an ``mmap`` at a fixed
address:

- process-wide and shared between threads (the store is summed across
  threads at export, so it cannot be per-thread);
- ``MAP_PRIVATE|MAP_ANONYMOUS``, so a fork hands the child a copy-on-write
  copy — matching today's "each worker process exports its own spans";
- ``MAP_FIXED_NOREPLACE``, so a clash fails instead of replacing whatever
  else lives there.

That costs one ``mmap`` call per lookup (measured 437 ns; once mapped it
fails harmlessly and the address is a constant anyway), which is why the
callers fetch the home once per operation rather than per field.

Layout, in 8-byte slots from ``_ARENA_ADDR``:

    0   magic          1   pthread TLS key      2   SpanStore address
    3..7                a pthread_mutex_t (40 bytes)

The mutex needs no initialiser: ``mmap`` zeroes, and glibc's
``PTHREAD_MUTEX_INITIALIZER`` is all zeroes. The TLS key is created once,
under that mutex, and cached in slot 1.
"""

from std.collections import List
from std.ffi import c_int, c_size_t, external_call
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc

from nova.core.clock import wall_clock_ns
from nova.core.mmap import map_anonymous, map_failed, ptr_at, raw_msync
from nova.core.rand import random_bytes

# ── The home ────────────────────────────────────────────────────────────────

comptime _ARENA_ADDR = 0x200000000000
"""Fixed mapping address — see the module docstring for why it is fixed."""
comptime _ARENA_LEN = 4096
comptime _PROT_RW = 3  # PROT_READ | PROT_WRITE
comptime _MAP_FLAGS = 0x02 | 0x20 | 0x100000
# MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE
comptime _MS_ASYNC = 1

comptime _SLOT_MAGIC = 0
comptime _SLOT_KEY = 1
comptime _SLOT_STORE = 2
comptime _SLOT_TS_KEY = 8
"""Second TLS key — the per-thread request tracestate (see below)."""

comptime _SLOT_VERIFIED = 10
"""Set once the home has been recognised as ours — see :func:`_arena`."""

comptime _SLOT_RAND_AVAIL = 9
comptime _POOL_SLOT = 16  # 64 slots = 512 bytes of pooled randomness
comptime _POOL_BYTES = 512
comptime _MUTEX_OFF = 24  # byte offset: slot 3, 8-byte aligned
comptime _MAGIC = 0x4E4F564154524331  # "NOVATRC1"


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


def _arena() raises -> Int:
    """Make sure the home exists and is *ours*; return its address.

    ``MAP_FIXED_NOREPLACE`` answers ``MAP_FAILED`` both when the address
    was already taken and when the mapping failed outright, and Mojo has
    nowhere to remember which happened — so the two are told apart by
    looking at what is at the address:

    - mapped by us the first time: the magic is there;
    - taken by somebody else: it is mapped, but the magic is not.

    The second one used to be silent, and it is the bad case — every
    span would be written into whatever memory the host had there. Now
    it raises.

    The check has to be cheap, because this runs twice per span, so it
    is a pair of loads in the ordinary case: ``msync`` (which reports an
    unmapped range *without* faulting, unlike a load) only runs on the
    one call that cannot yet recognise the home.
    """
    var r = map_anonymous(_ARENA_ADDR, _ARENA_LEN, _PROT_RW, _MAP_FLAGS)
    if not map_failed(r):
        # Mapped it just now: leave the mark that identifies it later.
        _slot_store(_SLOT_MAGIC, _MAGIC)
        _slot_store(_SLOT_VERIFIED, 1)
        return _ARENA_ADDR
    if _slot_load(_SLOT_MAGIC) == _MAGIC and _slot_load(_SLOT_VERIFIED) == 1:
        return _ARENA_ADDR
    # Not recognisable yet. Is the address mapped at all?
    if (
        raw_msync(ptr_at(_ARENA_ADDR), c_size_t(_ARENA_LEN), c_int(_MS_ASYNC))
        != 0
    ):
        raise Error(
            "trace native: the span home could not be mapped at its fixed"
            " address, so no span can be recorded"
        )
    if _slot_load(_SLOT_MAGIC) != _MAGIC:
        raise Error(
            "trace native: the span home's fixed address is mapped by"
            " something else, so no span can be recorded"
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


# ── Per-thread current span ─────────────────────────────────────────────────


struct SpanContext(Movable, Copyable):
    """This thread's current span.

    ``idx`` is that span's own position in the store, carried so closing
    it is constant time instead of a walk over every span the process has
    recorded.
    """

    var trace_id: String
    var span_id: String
    var idx: Int
    var active: Bool

    def __init__(out self):
        self.trace_id = String("")
        self.span_id = String("")
        self.idx = -1
        self.active = False

    def __init__(out self, trace_id: String, span_id: String, idx: Int):
        self.trace_id = trace_id
        self.span_id = span_id
        self.idx = idx
        self.active = True


def _tls_key_at(slot: Int) raises -> Int:
    """The TLS key held in *slot*, creating it once under the lock.

    *slot* is where ``pthread_key_create`` writes it: a ``pthread_key_t``
    is a 4-byte unsigned int, and the mapping's high half is already
    zero, so the slot can be both the home and the value.
    """
    _ = _arena()
    return _tls_key_unchecked(slot)


def _tls_key_unchecked(slot: Int) raises -> Int:
    """As :func:`_tls_key_at`, for a caller that has already mapped.

    "Unchecked" means the home is *known to exist*, not that anything
    goes: reaching one of these without :func:`_arena` faults. They are
    module-private for exactly that reason — the public operations each
    pay for the mapping once at their own entry and hand the address
    down from there.
    """
    var k = _slot_load(slot)
    if k != 0:
        return k
    _lock()
    k = _slot_load(slot)
    if k == 0:
        if (
            external_call["pthread_key_create", c_int](
                UInt64(_slot_addr(slot)), UInt64(0)
            )
            != 0
        ):
            _unlock()
            raise Error("trace native: pthread_key_create failed")
        k = _slot_load(slot)
    _unlock()
    if k == 0:
        raise Error("trace native: pthread_key_create returned no key")
    return k


def _tls_key() raises -> Int:
    """The key the per-thread span context lives under."""
    return _tls_key_at(_SLOT_KEY)


def _tls_get() raises -> Int:
    return Int(external_call["pthread_getspecific", UInt64](c_int(_tls_key())))


def _tls_set(v: Int) raises:
    _ = external_call["pthread_setspecific", c_int](c_int(_tls_key()), UInt64(v))


def _tls_get_unchecked() raises -> Int:
    return Int(
        external_call["pthread_getspecific", UInt64](
            c_int(_tls_key_unchecked(_SLOT_KEY))
        )
    )


def _tls_set_unchecked(v: Int) raises:
    _ = external_call["pthread_setspecific", c_int](
        c_int(_tls_key_unchecked(_SLOT_KEY)), UInt64(v)
    )


def _ctx_addr() raises -> Int:
    """This thread's ``SpanContext``, allocated on first use."""
    _ = _arena()
    return _ctx_addr_unchecked()


def _ctx_addr_unchecked() raises -> Int:
    var a = _tls_get_unchecked()
    if a == 0:
        var p = unsafe_alloc[SpanContext](1)
        p.unsafe_offset(0).unsafe_write(SpanContext())
        a = Int(p)
        _tls_set_unchecked(a)
    return a


def native_current() raises -> SpanContext:
    """This thread's current span (``active=False`` when there is none)."""
    return Pointer[SpanContext, MutUntrackedOrigin](
        unsafe_from_address=_ctx_addr()
    ).unsafe_offset(0)[].copy()


def native_set_current(trace_id: String, span_id: String, idx: Int) raises:
    """Make *span_id* this thread's current span."""
    var p = Pointer[SpanContext, MutUntrackedOrigin](
        unsafe_from_address=_ctx_addr()
    ).unsafe_offset(0)
    p[].trace_id = trace_id
    p[].span_id = span_id
    p[].idx = idx
    p[].active = True


def native_clear_current() raises:
    var p = Pointer[SpanContext, MutUntrackedOrigin](
        unsafe_from_address=_ctx_addr()
    ).unsafe_offset(0)
    p[].trace_id = String("")
    p[].span_id = String("")
    p[].idx = -1
    p[].active = False


# ── The span store (process-wide) ───────────────────────────────────────────


struct SpanRecord(Movable, Copyable):
    """One recorded span.

    Flat on purpose: ``attrs`` rides as ``[k, v, k, v]`` and only becomes
    a dict when an export needs one.
    """

    var trace_id: String
    var span_id: String
    var parent_span_id: String
    var name: String
    var start_ns: Int
    var end_ns: Int
    var status: String
    var parent_idx: Int
    var attrs: List[String]

    def __init__(
        out self,
        trace_id: String,
        span_id: String,
        parent_span_id: String,
        name: String,
        start_ns: Int,
        attrs: List[String],
        parent_idx: Int,
    ):
        self.trace_id = trace_id
        self.span_id = span_id
        self.parent_span_id = parent_span_id
        self.name = name
        self.start_ns = start_ns
        self.end_ns = 0
        self.status = String("ok")
        self.parent_idx = parent_idx
        self.attrs = attrs.copy()


struct SpanStore(Movable):
    """Every span recorded since the last export, in order."""

    var records: List[SpanRecord]

    def __init__(out self):
        self.records = List[SpanRecord]()


def _store_addr() raises -> Int:
    """The process's ``SpanStore``, allocated on first use.

    Leaked on purpose, like the per-thread context: it is a singleton that
    has to outlive every caller, and there is no shutdown hook to free it
    from.
    """
    _ = _arena()
    return _store_addr_unchecked()


def _store_addr_unchecked() raises -> Int:
    var a = _slot_load(_SLOT_STORE)
    if a != 0:
        return a
    _lock()
    a = _slot_load(_SLOT_STORE)
    if a == 0:
        var p = unsafe_alloc[SpanStore](1)
        p.unsafe_offset(0).unsafe_write(SpanStore())
        a = Int(p)
        _slot_store(_SLOT_STORE, a)
    _unlock()
    return a


def _store() raises -> Pointer[SpanStore, MutUntrackedOrigin]:
    return Pointer[SpanStore, MutUntrackedOrigin](
        unsafe_from_address=_store_addr()
    ).unsafe_offset(0)


def _store_unchecked() raises -> Pointer[SpanStore, MutUntrackedOrigin]:
    return Pointer[SpanStore, MutUntrackedOrigin](
        unsafe_from_address=_store_addr_unchecked()
    ).unsafe_offset(0)


def now_ns() -> Int:
    """Wall-clock nanoseconds — the clock the spans are stamped with.

    ``CLOCK_REALTIME``, not a monotonic reading: exports publish these
    straight out as epoch timestamps, which a monotonic clock cannot
    supply.
    """
    return wall_clock_ns()


def native_append(
    trace_id: String,
    span_id: String,
    parent_span_id: String,
    name: String,
    attrs: List[String],
    parent_idx: Int,
) raises -> Int:
    """Record a started span; returns its index in the store."""
    var s = _store()
    var rec = SpanRecord(
        trace_id,
        span_id,
        parent_span_id,
        name,
        now_ns(),
        attrs,
        parent_idx,
    )
    s[].records.append(rec^)
    return len(s[].records) - 1


def native_len() raises -> Int:
    return len(_store()[].records)


def native_at(i: Int) raises -> SpanRecord:
    """The span at *i* (a copy — exports read, they do not mutate)."""
    return _store()[].records[i].copy()


def native_span_id_at(i: Int) raises -> String:
    return String(_store()[].records[i].span_id)


def native_close(i: Int, end_ns: Int, status: String) raises:
    """Stamp *i* with its end time and status."""
    var s = _store()
    if i < 0 or i >= len(s[].records):
        return
    s[].records[i].end_ns = end_ns
    s[].records[i].status = status


def native_find(span_id: String) raises -> Int:
    """Index of the span with *span_id*, or ``-1``.

    Only the out-of-order close needs this; the normal path carries its
    own index.
    """
    var s = _store()
    for i in range(len(s[].records)):
        if s[].records[i].span_id == span_id:
            return i
    return -1


def native_clear() raises:
    """Drop every recorded span (called once an export has drained them)."""
    var s = _store()
    s[].records = List[SpanRecord]()


def native_drain_upto(span_id: String) raises:
    """Drop every span up to and including *span_id*.

    How a background export drains the store. The exporter's worker runs
    on the Python side and has no way to call back into Mojo, so it
    leaves the id of the last span it shipped and the next read of the
    store drops everything up to it.

    Keyed on the id rather than a count, and that is the whole point: a
    count would take the spans recorded *after* the export began with it,
    and if the store was reset meanwhile the id is simply absent and
    nothing is dropped.
    """
    var s = _store()
    for i in range(len(s[].records)):
        if s[].records[i].span_id == span_id:
            var rest = List[SpanRecord]()
            for j in range(i + 1, len(s[].records)):
                rest.append(s[].records[j].copy())
            s[].records = rest^
            return


# ── Per-thread request tracestate ───────────────────────────────────────────


struct TraceStateSlot(Movable):
    """This thread's request tracestate — ``[k, v, k, v]`` plus a set flag.

    ``active`` is separate from "is it empty" on purpose: a request may
    adopt an empty-but-present tracestate, and W3C says that still
    propagates — as an empty header, not as an absent one.
    """

    var pairs: List[String]
    var active: Bool

    def __init__(out self):
        self.pairs = List[String]()
        self.active = False


def _ts_addr() raises -> Int:
    """This thread's ``TraceStateSlot``, allocated on first use.

    Its own TLS key rather than a field on the span context: the two
    have different lifetimes (a tracestate outlives the span it was
    adopted for) and keeping them apart leaves the span path untouched.
    """
    var k = _tls_key_at(_SLOT_TS_KEY)
    var a = Int(external_call["pthread_getspecific", UInt64](c_int(k)))
    if a == 0:
        var p = unsafe_alloc[TraceStateSlot](1)
        p.unsafe_offset(0).unsafe_write(TraceStateSlot())
        a = Int(p)
        _ = external_call["pthread_setspecific", c_int](c_int(k), UInt64(a))
    return a


def _ts_slot() raises -> Pointer[TraceStateSlot, MutUntrackedOrigin]:
    return Pointer[TraceStateSlot, MutUntrackedOrigin](
        unsafe_from_address=_ts_addr()
    ).unsafe_offset(0)


def native_ts_active() raises -> Bool:
    """Whether this thread has a tracestate (possibly an empty one)."""
    return _ts_slot()[].active


def native_ts_pairs() raises -> List[String]:
    """This thread's tracestate as ``[k, v, k, v]`` — empty when unset."""
    return _ts_slot()[].pairs.copy()


def native_ts_set(pairs: List[String]) raises:
    """Adopt *pairs* as this thread's tracestate."""
    var s = _ts_slot()
    s[].pairs = pairs.copy()
    s[].active = True


def native_ts_clear() raises:
    """Drop this thread's tracestate — unset, not merely emptied."""
    var s = _ts_slot()
    s[].pairs = List[String]()
    s[].active = False


def native_ts_index_of(key: String) raises -> Int:
    """Pair-index of *key*, or ``-1``.

    The index into the flat list, not the member number: members are two
    slots wide.
    """
    var s = _ts_slot()
    var i = 0
    while i < len(s[].pairs):
        if s[].pairs[i] == key:
            return i
        i += 2
    return -1


def native_ts_upsert(key: String, value: String) raises:
    """Set *key* to *value*, keeping its position, else append it."""
    var s = _ts_slot()
    var i = native_ts_index_of(key)
    if i >= 0:
        s[].pairs[i + 1] = value
        return
    s[].pairs.append(key)
    s[].pairs.append(value)
    s[].active = True


def native_ts_remove(key: String) raises -> Bool:
    """Remove *key*; ``False`` when it was not there."""
    var s = _ts_slot()
    var i = native_ts_index_of(key)
    if i < 0:
        return False
    var rest = List[String]()
    for j in range(len(s[].pairs)):
        if j != i and j != i + 1:
            rest.append(s[].pairs[j])
    s[].pairs = rest^
    return True


# ── Pooled randomness for span and trace ids ────────────────────────────────

comptime _HEX = "0123456789abcdef"


def native_random_hex(n_bytes: Int) raises -> String:
    """*n_bytes* CSPRNG bytes as lowercase hex, drawn from a pool.

    Drawing 16 bytes straight from ``/dev/urandom`` measures ~3.3 µs:
    one open plus one read per id, twice per span, which made id
    generation the largest single cost on the span path. The pool turns
    that into one 512-byte read every ~21 spans.

    It does not weaken the randomness — same device, same bytes, each
    handed out once — and it is deliberately *not*
    :func:`nova.core.rand.random_bytes`: that one is on the CSRF and
    password-salt path, where a shared pool is a change nobody asked for.
    """
    _ = _arena()
    return _random_hex_unchecked(n_bytes)


def _random_hex_unchecked(n_bytes: Int) raises -> String:
    var raw = _rand_bytes(n_bytes)
    var out = String(capacity_bytes=n_bytes * 2 + 1)
    for i in range(n_bytes):
        out += _HEX[byte=Int(raw[i]) >> 4]
        out += _HEX[byte=Int(raw[i]) & 0xF]
    return out^


def _rand_bytes(n: Int) raises -> List[UInt8]:
    """*n* bytes from the pool, refilling it when it cannot serve them.

    The slot counts bytes *left*, not bytes used. It has to: a freshly
    mapped arena reads as zero, and "zero bytes left" is the pool being
    empty — whereas "zero bytes used" would read as a full, untouched
    pool and hand out the mapping's zeros as random ids.
    """
    _lock()
    var avail = _slot_load(_SLOT_RAND_AVAIL)
    if avail < n:
        try:
            var fresh = random_bytes(_POOL_BYTES)
            var p = Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=_slot_addr(_POOL_SLOT)
            )
            for i in range(_POOL_BYTES):
                p.unsafe_offset(i).unsafe_write(fresh[i])
            avail = _POOL_BYTES
        except e:
            # An id that cannot be drawn is an error the caller can
            # see; a mutex left taken is a deadlock nobody can.
            _slot_store(_SLOT_RAND_AVAIL, 0)
            _unlock()
            raise Error(String(e))
    var start = _POOL_BYTES - avail
    var pool = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=_slot_addr(_POOL_SLOT)
    )
    var out = List[UInt8](capacity=n)
    for i in range(n):
        out.append(pool.unsafe_offset(start + i)[])
    _slot_store(_SLOT_RAND_AVAIL, avail - n)
    _unlock()
    return out^


# ── Composite span operations ───────────────────────────────────────────────


def native_start(
    name: String,
    attrs: List[String],
    trace_id: String = String(""),
    parent_span_id: String = String(""),
) raises -> String:
    """Start a span under this thread's current context; return its id.

    One mapping for the whole operation. Split into separate calls —
    read the context, draw both ids, append, push the new context — each
    one pays an ``mmap`` to find a home that is already there, 444 ns
    apiece and five of them per span.

    An empty *trace_id* means "inherit this thread's trace, or open a
    new one"; an empty *parent_span_id* means "child of whatever is
    current". Both are what :func:`trace_span_start` wants, and both can
    be overridden by :func:`_span_start_with_parent`.
    """
    _ = _arena()
    var ctx = Pointer[SpanContext, MutUntrackedOrigin](
        unsafe_from_address=_ctx_addr_unchecked()
    ).unsafe_offset(0)
    var tid = trace_id
    if tid == "":
        tid = ctx[].trace_id if ctx[].active else String("")
    if tid == "":
        tid = _random_hex_unchecked(16)
    var parent = parent_span_id
    # Where the parent sits, so closing this span can hand the context
    # back to it without searching — carried even when the parent was
    # named explicitly, which is how a nested span rejoins its chain.
    var parent_idx = ctx[].idx if ctx[].active else -1
    if parent == "":
        parent = ctx[].span_id if ctx[].active else String("")
    var span_id = _random_hex_unchecked(8)
    var store = _store_unchecked()
    store[].records.append(
        SpanRecord(tid, span_id, parent, name, now_ns(), attrs, parent_idx)
    )
    var idx = len(store[].records) - 1
    ctx[].trace_id = tid
    ctx[].span_id = span_id
    ctx[].idx = idx
    ctx[].active = True
    return span_id


def native_finish(span_id: String, end_ns: Int, status: String) raises -> Bool:
    """Close *span_id* and hand the context back to its parent.

    ``False`` when no open span carries that id. Otherwise the same
    contract :func:`trace_span_end` documents: when the span is not this
    thread's current one — already closed, or closed out of order — the
    record is closed but the context is left alone.
    """
    _ = _arena()
    var ctx = Pointer[SpanContext, MutUntrackedOrigin](
        unsafe_from_address=_ctx_addr_unchecked()
    ).unsafe_offset(0)
    var store = _store_unchecked()
    var n = len(store[].records)
    var is_current = ctx[].active and ctx[].span_id == span_id
    var close_idx = -1
    if is_current and ctx[].idx >= 0 and ctx[].idx < n:
        # Trust the carried index only while it still names this span:
        # an export may have emptied the store underneath us.
        if String(store[].records[ctx[].idx].span_id) == span_id:
            close_idx = ctx[].idx
    if close_idx == -1:
        close_idx = _find_unchecked(span_id)
    if close_idx == -1:
        return False
    var parent_id = String(store[].records[close_idx].parent_span_id)
    var parent_idx = store[].records[close_idx].parent_idx
    store[].records[close_idx].end_ns = end_ns
    store[].records[close_idx].status = status
    if not is_current:
        return True
    if parent_id == "":
        ctx[].trace_id = String("")
        ctx[].span_id = String("")
        ctx[].idx = -1
        ctx[].active = False
    else:
        # The trace id is the parent's too: a span never changes traces.
        ctx[].span_id = parent_id
        ctx[].idx = parent_idx
        ctx[].active = True
    return True


def _find_unchecked(span_id: String) raises -> Int:
    var s = _store_unchecked()
    for i in range(len(s[].records)):
        if s[].records[i].span_id == span_id:
            return i
    return -1
