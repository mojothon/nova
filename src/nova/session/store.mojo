"""Server-side session store backends.

Two backends ship with the session middleware:

* ``memory`` — a Mojo dict behind :class:`SessionMemory`, **one store per
  middleware install** (not one per process) with lazy TTL expiry.
  Sessions die with the process and do not span workers; pick this for
  single-process deployments or tests.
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
"""
from std.collections import Dict, Optional
from std.ffi import c_int
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads

from nova.core.clock import wall_clock_s
from nova.tasks.redis_client import RedisClient

# --- helpers -------------------------------------------------------------


def _to_int(s: String) raises -> Int:
    """Parse a non-negative decimal integer (a port number, here).

    Digits only: anything else is an error rather than a silent ``0``,
    which would point the session store at a port nobody listens on.
    """
    var n = s.byte_length()
    if n == 0:
        raise Error("session: expected a number, got an empty string")
    var out = 0
    var p = s.unsafe_ptr()
    for i in range(n):
        var b = Int(p[unsafe_offset=i]) - 48
        if b < 0 or b > 9:
            raise Error("session: '" + s + "' is not a number")
        out = out * 10 + b
    return out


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
    var out = Dict[String, String]()
    for k in obj.object_keys():
        var v = obj[k]
        if v.is_string():
            out[k] = v.string_value()
        else:
            out[k] = dumps(v)
    return out^


def _decode_data(text: String) raises -> Dict[String, String]:
    """Decode a JSON object payload."""
    return _decode_object(loads(text))


# --- memory backend ------------------------------------------------------


struct _MemSlots(Movable):
    """Entries (sid → JSON payload) plus a parallel expiry table."""

    var entries: Dict[String, String]
    var expiry: Dict[String, Int]

    def __init__(out self):
        self.entries = Dict[String, String]()
        self.expiry = Dict[String, Int]()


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

    def has(self, sid: String) -> Bool:
        """Whether ``sid`` is stored right now (expired entries are dropped)."""
        try:
            if wall_clock_s() >= self._slots[].expiry[sid]:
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
        """Store ``data`` for ``sid`` with a ``ttl_sec`` lifetime."""
        self._slots[].entries[sid] = _encode_data(data)
        self._slots[].expiry[sid] = wall_clock_s() + ttl_sec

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
        """How many sids are currently held (expired ones included)."""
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
    return Tuple[String, Int](host, _to_int(String(addr[byte=colon + 1:])))


def _redis_client(host: String, port: Int) raises -> RedisClient:
    """Return a ``RedisClient``, reusing the fd parked on ``sys._nova_session_redis_fd``."""
    var sys_mod = Python.import_module("sys")
    try:
        var fd_py = sys_mod._nova_session_redis_fd
        return RedisClient.from_fd(c_int(Int(py=Python.int(fd_py))))
    except:
        var client = RedisClient.connect(host, port)
        sys_mod._nova_session_redis_fd = Python.int(client.fd())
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
    """Standalone Redis-backed session store (exclusive resource: call ``close``)."""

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
