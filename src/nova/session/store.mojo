"""Server-side session store backends.

Two backends ship with the session middleware:

* ``memory`` — per-process Python dict parked on ``sys._nova_session_mem``
  with lazy TTL expiry. Sessions die with the process and do not span
  workers; pick this for single-process deployments or tests.
* ``redis`` — shared ``nova:session:<sid>`` keys through the pure-Mojo
  :class:`nova.tasks.RedisClient`. A single TCP connection is parked on
  ``sys._nova_session_redis_fd`` and reused across requests (the same
  fd-parking pattern as ``RedisResponseCache``). Pick this for
  multi-worker / multi-node deployments.
"""
from std.ffi import c_int
from std.python import Python, PythonObject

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


# --- memory backend ------------------------------------------------------


def _mem_store() raises -> PythonObject:
    """Return the session dict parked on ``sys._nova_session_mem``."""
    var sys_mod = Python.import_module("sys")
    try:
        var _ = sys_mod._nova_session_mem
    except:
        sys_mod._nova_session_mem = Python.dict()
    return sys_mod._nova_session_mem


def _drop(store: PythonObject, sid: String) raises:
    """Remove ``sid`` from the memory store; absent keys are not an error."""
    try:
        _ = store.pop(PythonObject(sid))
    except:
        pass


def _mem_get(sid: String) raises -> Optional[PythonObject]:
    """Return the data dict for ``sid``, or ``None`` (expired entries dropped)."""
    var store = _mem_store()
    var entry: PythonObject
    try:
        entry = store[sid]
    except:
        return None
    var expires = Int(py=Python.int(entry["e"]))
    if wall_clock_s() >= expires:
        _drop(store, sid)
        return None
    return entry["d"]


def _mem_set(sid: String, data: PythonObject, ttl_sec: Int) raises:
    """Store ``data`` for ``sid`` with a ``ttl_sec`` lifetime."""
    var store = _mem_store()
    var entry = Python.dict()
    _ = entry.__setitem__(PythonObject("d"), value=data)
    _ = entry.__setitem__(
        PythonObject("e"), value=Python.int(wall_clock_s() + ttl_sec)
    )
    _ = store.__setitem__(PythonObject(sid), value=entry)


def _mem_delete(sid: String) raises:
    """Drop ``sid`` from the memory store."""
    _drop(_mem_store(), sid)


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
    backend: String, sid: String, redis_addr: String
) raises -> Optional[PythonObject]:
    """Load the data dict for ``sid`` from the selected backend."""
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        var raw = client.get("nova:session:" + sid)
        if raw is None:
            return None
        # ``import_module`` hits sys.modules (cheap, cached); the lambda it
        # replaces recompiled a source string on every request.
        var payload = Python.import_module("json").loads(raw.value())
        return payload["d"]
    return _mem_get(sid)


def _store_set(
    backend: String, sid: String, data: PythonObject, ttl_sec: Int, redis_addr: String
) raises:
    """Persist ``data`` for ``sid`` with a ``ttl_sec`` lifetime."""
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        var payload = Python.dict()
        _ = payload.__setitem__(PythonObject("d"), value=data)
        var s = Python.import_module("json").dumps(payload)
        _ = client.set("nova:session:" + sid, String(s), ttl_sec)
    else:
        _mem_set(sid, data, ttl_sec)


def _store_delete(backend: String, sid: String, redis_addr: String) raises:
    """Drop ``sid`` from the selected backend."""
    if backend == "redis":
        var host, port = _parse_addr(redis_addr)
        var client = _redis_client(host, port)
        _ = client.delete("nova:session:" + sid)
    else:
        _mem_delete(sid)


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
