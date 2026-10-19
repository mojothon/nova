"""Server-side session store backends.

Two backends ship with the session middleware:

* ``memory`` — a Mojo dict behind :class:`SessionMemory`, **one store per
  middleware install** (not one per process) with lazy TTL expiry that a
  sweeper backs up.  Sessions die with the process and do not span
  workers; pick this for single-process deployments or tests.
* ``redis`` — shared ``nova:session:<sid>`` keys through the pure-Mojo
  :class:`nova.tasks.RedisClient`. A single TCP connection is parked on
  ``sys._nova_session_redis_fd`` and reused across requests (the same
  fd-parking pattern as ``RedisResponseCache``). Pick this for
  multi-worker / multi-node deployments.

Both encode the session data as one JSON object with ``json.prelude``
instead of CPython's ``json``: the memory backend keeps the encoded text
next to a per-sid expiry, and the redis backend hands the same text to
Redis with a native TTL.  The redis wire format is unchanged
(``{"d": {...}}``), so upgrading does not invalidate live sessions.

The memory backend measures lifetimes on the **monotonic** clock
(:func:`nova.core.clock.monotonic_ms`): a session deadline must not move
when the wall clock is stepped — an NTP correction, a VM restored from a
snapshot, an operator setting the date — because a step backwards keeps
expired sessions alive (the expiry control silently stops working) and a
step forwards logs every user out at once.  The redis backend keeps using
native Redis TTLs, which are server-side wall clock by definition.

Expiry is checked whenever a sid is *read*, and an abandoned session is
never read again — nothing ever comes back to look it up.  So
:meth:`SessionMemory.set` also sweeps: it drops the expired entries every
``_SWEEP_EVERY`` writes, and whenever the table grows past
``_SWEEP_MAX_PENDING``.  Without that, every session that was created and
then forgotten (a visitor who never returns, a bot that keeps touching
the session without a cookie) stayed in the dict for the life of the
process — growth driven by traffic, i.e. by anyone who can send requests.
"""
from std.collections import Dict, List, Optional
from std.ffi import c_int
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads

from nova.core.clock import monotonic_ms
from nova.tasks.redis_client import RedisClient

# Sweeping is amortised, not per-write: a full pass over the table on
# every ``set`` would be quadratic under a write burst.  Every
# ``_SWEEP_EVERY`` writes is O(1) amortised; the capacity trigger keeps
# the table bounded when most entries are still live, and ``sweep`` moves
# its own threshold up geometrically so a table of live sessions is not
# re-scanned on every insert.
comptime _SWEEP_EVERY = 64
comptime _SWEEP_MAX_PENDING = 4096

# --- helpers -------------------------------------------------------------


def _to_int(s: String) raises -> Int:
    """Parse a non-negative decimal integer (a port number, here).

    Digits only: anything else is an error rather than a silent ``0``,
    which would point the session store at a port nobody listens on.
    """
    var n = s.byte_length()
    if n == 0:
        raise Error("session: expected a number, got an empty string")
    var value = 0
    var p = s.unsafe_ptr()
    for i in range(n):
        var b = Int(p[unsafe_offset=i]) - 48
        if b < 0 or b > 9:
            raise Error("session: '" + s + "' is not a number")
        value = value * 10 + b
    return value


# --- encoding ------------------------------------------------------------


def _encode_data(data: Dict[String, String]) raises -> String:
    """Encode a flat string dict as a JSON object.

    Every payload in the store goes through here, so the two backends
    cannot drift apart in how they spell a session.
    """
    var obj = loads("{}")
    for k in data.keys():
        obj.set(k, Value(data[k]))
    return dumps(obj)


def _decode_object(obj: Value) raises -> Dict[String, String]:
    """Decode a JSON object into a flat string dict.

    Values that are not strings (older payloads written before sessions
    became all-text) keep their JSON spelling rather than being dropped.
    """
    var data = Dict[String, String]()
    for k in obj.object_keys():
        var v = obj[k]
        if v.is_string():
            data[k] = v.string_value()
        else:
            data[k] = dumps(v)
    return data^


def _decode_data(text: String) raises -> Dict[String, String]:
    """Decode a JSON object payload."""
    return _decode_object(loads(text))


# --- memory backend ------------------------------------------------------


struct _MemSlots(Movable):
    """Entries (sid → JSON payload) plus a parallel expiry table.

    ``expiry`` holds monotonic-millisecond deadlines (not wall clock
    seconds) — see the module docstring.  ``writes`` counts ``set`` calls
    and ``sweep_at`` is the table size at which the next capacity sweep
    fires; both belong to the cell so every copy of a
    :class:`SessionMemory` shares the same sweeping state.
    """

    var entries: Dict[String, String]
    var expiry: Dict[String, Int64]
    var writes: Int
    var sweep_at: Int

    def __init__(out self):
        self.entries = Dict[String, String]()
        self.expiry = Dict[String, Int64]()
        self.writes = 0
        self.sweep_at = _SWEEP_MAX_PENDING


struct SessionMemory(Copyable, Movable):
    """One middleware install's memory store: a heap cell copies share.

    The store used to be a Python dict parked on ``sys._nova_session_mem``
    — one per *process*, shared by every app running in it, and reachable
    (and resettable) by anything that could import ``sys``.  It now
    belongs to the install that created it: ``SessionMiddleware.install``
    allocates the cell once and carries the handle in its
    :class:`~nova.middlewares.configs.SessionConfig`, so two mounts — two
    apps, or two fixtures in one test binary — keep their sessions apart.

    The cell is deliberately never freed: it lives as long as the
    process, which is what the ``sys`` slot did before it.
    """

    var _slots: Pointer[_MemSlots, MutUntrackedOrigin]

    def __init__(out self):
        self._slots = unsafe_alloc[_MemSlots](1)
        self._slots.unsafe_write(_MemSlots())

    def __init__(out self, slots: Pointer[_MemSlots, MutUntrackedOrigin]):
        self._slots = slots

    def raw(self) -> Pointer[UInt8, MutUntrackedOrigin]:
        """Opaque handle for :class:`SessionConfig.mem` (configs.mojo
        cannot import this module without closing an import cycle)."""
        return self._slots.unsafe_bitcast[UInt8]()

    def _now_ms(self) -> Int64:
        """The monotonic clock, as the deadline table's unit."""
        return Int64(monotonic_ms())

    def has(self, sid: String) -> Bool:
        """Whether ``sid`` is stored right now (expired entries are dropped)."""
        try:
            if self._now_ms() >= self._slots[].expiry[sid]:
                self.delete(sid)
                return False
            var _ = self._slots[].entries[sid]
            return True
        except:
            return False

    def get(self, sid: String) raises -> Dict[String, String]:
        """Decode ``sid``'s data; empty when absent or expired.

        The expiry check runs in :meth:`has` so the decode below is not
        wrapped in ``try`` — a ``try`` body narrows the error context to
        the calls already in it, which would reject the (broader) JSON
        errors here.
        """
        if not self.has(sid):
            return Dict[String, String]()
        return _decode_data(self._slots[].entries[sid])

    def set(self, sid: String, data: Dict[String, String], ttl_sec: Int) raises:
        """Store ``data`` for ``sid`` with a ``ttl_sec`` lifetime.

        The deadline is ``monotonic + ttl``, so a wall-clock step cannot
        lengthen or shorten a session.  The write may also trigger a
        sweep: an entry whose cookie is never presented again has no
        read to expire on, so nothing else would ever free it.
        """
        self._slots[].entries[sid] = _encode_data(data)
        self._slots[].expiry[sid] = self._now_ms() + Int64(ttl_sec) * 1000
        self._slots[].writes += 1
        self._sweep_maybe()

    def sweep(self) -> Int:
        """Drop every expired entry; return how many went away.

        Public so a caller that knows it just invalidated sessions — a
        logout-all, a config reload, a test — can reclaim the memory
        without waiting for the next write.  Entries are collected first
        and deleted after the scan: mutating a ``Dict`` while iterating
        its keys is not safe.
        """
        var now = self._now_ms()
        var dead = List[String]()
        for sid in self._slots[].expiry.keys():
            try:
                if now >= self._slots[].expiry[sid]:
                    dead.append(sid)
            except:
                pass
        for i in range(len(dead)):
            self.delete(dead[i])
        var live = len(self._slots[].entries)
        # Next capacity sweep only once the table has grown again: 1.5x
        # is enough to keep the total work linear in the number of writes
        # even when every entry is still live.
        var next_at = live + live // 2
        if next_at < _SWEEP_MAX_PENDING:
            next_at = _SWEEP_MAX_PENDING
        self._slots[].sweep_at = next_at
        return len(dead)

    def _sweep_maybe(self):
        """Sweep on the periodic or the capacity trigger; otherwise no-op."""
        if self._slots[].writes % _SWEEP_EVERY == 0:
            _ = self.sweep()
        elif len(self._slots[].entries) >= self._slots[].sweep_at:
            _ = self.sweep()

    def delete(self, sid: String):
        """Drop ``sid``; absent keys are not an error."""
        try:
            _ = self._slots[].entries.pop(sid)
        except:
            pass
        try:
            _ = self._slots[].expiry.pop(sid)
        except:
            pass

    def count(self) -> Int:
        """How many sids are currently held (expired ones included).

        "Currently held" is what sweeping bounds: the number is the
        table's size right now, and a sweep is the only thing that drops
        an entry nobody has looked up.
        """
        return len(self._slots[].entries)


def session_memory_of(
    mem: Optional[Pointer[UInt8, MutUntrackedOrigin]]
) raises -> SessionMemory:
    """Rebuild the store handle from :class:`SessionConfig.mem`.

    Raises when the middleware was configured for the memory backend
    without a store cell — that is a bug in the install path, not
    something a request can recover from.
    """
    if not mem:
        raise Error("session: no memory store was installed for this backend")
    return SessionMemory(mem.value().unsafe_bitcast[_MemSlots]())


# --- redis backend -------------------------------------------------------


def _parse_addr(addr: String) raises -> Tuple[String, Int]:
    """Split ``host:port`` into its two parts."""
    var colon = addr.find(":")
    if colon <= 0:
        raise Error(
            "session: invalid redis address '" + addr + "' (expected host:port)"
        )
    var host = String(addr[byte=0:colon])
    return Tuple[String, Int](host, _to_int(String(addr[byte = colon + 1 :])))


def _redis_client(host: String, port: Int) raises -> RedisClient:
    """Borrow the process-global Redis connection for this endpoint.

    The returned wrapper must not close the fd; the process slot owns it.
    """
    var sys_mod = Python.import_module("sys")
    var key = host + ":" + String(port)
    var builtins = Python.import_module("builtins")
    var connections = builtins.getattr(
        sys_mod, "_nova_session_redis_connections", PythonObject()
    )
    if connections is None:
        connections = Python.dict()
        sys_mod._nova_session_redis_connections = connections
    var fd = -1
    try:
        fd = Int(py=Python.int(connections[key]))
        var borrowed = RedisClient.from_fd(c_int(fd))
        borrowed.validate()
        return borrowed^
    except:
        if fd >= 0:
            connections[key] = Python.int(-1)
            var stale = RedisClient.from_fd(c_int(fd))
            stale.close()
        var client = RedisClient.connect(host, port)
        connections[key] = Python.int(client.fd())
        return client^


def _store_get(
    backend: String,
    sid: String,
    redis_addr: String,
    mem: Optional[Pointer[UInt8, MutUntrackedOrigin]],
    mut data: Dict[String, String],
) raises -> Bool:
    """Load ``sid``'s data into ``data``; ``False`` when ``sid`` is absent.

    Filling a caller-owned dict keeps the "absent" and "present but
    empty" cases apart without an ``Optional`` around a non-copyable
    ``Dict`` — an empty session must keep its id, a missing one must not.
    """
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        var raw = client.get("nova:session:" + sid)
        if not raw:
            return False
        data = _decode_object(loads(raw.value())["d"])
        return True
    var store = session_memory_of(mem)
    if not store.has(sid):
        return False
    data = store.get(sid)
    return True


def _store_set(
    backend: String,
    sid: String,
    data: Dict[String, String],
    ttl_sec: Int,
    redis_addr: String,
    mem: Optional[Pointer[UInt8, MutUntrackedOrigin]],
) raises:
    """Persist ``data`` for ``sid`` with a ``ttl_sec`` lifetime."""
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        var payload = loads("{}")
        payload.set("d", loads(_encode_data(data)))
        _ = client.set("nova:session:" + sid, dumps(payload), ttl_sec)
    else:
        session_memory_of(mem).set(sid, data, ttl_sec)


def _store_delete(
    backend: String,
    sid: String,
    redis_addr: String,
    mem: Optional[Pointer[UInt8, MutUntrackedOrigin]],
) raises:
    """Drop ``sid`` from the selected backend."""
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        _ = client.delete("nova:session:" + sid)
    else:
        session_memory_of(mem).delete(sid)


struct RedisSessionStore(Movable):
    """Standalone Redis-backed session store (exclusive resource: call ``close``).
    """

    var client: RedisClient

    def __init__(out self, host: String = "127.0.0.1", port: Int = 6379) raises:
        self.client = RedisClient.connect(host, port)

    def get(self, sid: String) raises -> Optional[String]:
        """Return the raw JSON payload for ``sid``, or ``None``."""
        return self.client.get("nova:session:" + sid)

    def set(self, sid: String, value: String, ttl_sec: Int) raises:
        """Store ``value`` for ``sid`` with a ``ttl_sec`` lifetime."""
        _ = self.client.set("nova:session:" + sid, value, ttl_sec)

    def delete(self, sid: String) raises:
        """Drop ``sid``."""
        _ = self.client.delete("nova:session:" + sid)

    def close(mut self):
        """Release the underlying connection.

        Covenant: idempotent and never raises (delegates to
        :class:`RedisClient.close`, which has the same contract).
        """
        self.client.close()
