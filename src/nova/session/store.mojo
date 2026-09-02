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

# --- memory backend ------------------------------------------------------


def _mem_store() raises -> PythonObject:
    """Return the session dict parked on ``sys._nova_session_mem``."""
    var sys_mod = Python.import_module("sys")
    try:
        var _ = sys_mod._nova_session_mem
    except:
        sys_mod._nova_session_mem = Python.dict()
    return sys_mod._nova_session_mem


def _mem_get(sid: String) raises -> Optional[PythonObject]:
    """Return the data dict for ``sid``, or ``None`` (expired entries dropped)."""
    var store = _mem_store()
    var entry: PythonObject
    try:
        entry = store[sid]
    except:
        return None
    var expires = Int(py=Python.int(Python.evaluate("lambda e: e['e']")(entry)))
    if wall_clock_s() >= expires:
        _ = Python.evaluate("lambda d, k: d.pop(k, None)")(store, PythonObject(sid))
        return None
    return Python.evaluate("lambda e: e['d']")(entry)


def _mem_set(sid: String, data: PythonObject, ttl_sec: Int) raises:
    """Store ``data`` for ``sid`` with a ``ttl_sec`` lifetime."""
    var store = _mem_store()
    var entry = Python.dict()
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        entry, PythonObject("d"), data
    )
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        entry, PythonObject("e"), Python.int(wall_clock_s() + ttl_sec)
    )
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject(sid), entry
    )


def _mem_delete(sid: String) raises:
    """Drop ``sid`` from the memory store."""
    var store = _mem_store()
    _ = Python.evaluate("lambda d, k: d.pop(k, None)")(store, PythonObject(sid))


# --- redis backend -------------------------------------------------------


def _parse_addr(addr: String) raises -> Tuple[String, Int]:
    """Split ``host:port`` into its two parts."""
    var colon = addr.find(":")
    if colon <= 0:
        raise Error(
            "session: invalid redis address '" + addr + "' (expected host:port)"
        )
    var host = String(addr[byte=0:colon])
    var port = Int(
        py=Python.int(
            Python.evaluate("lambda s: int(s)")(PythonObject(String(addr[byte=colon + 1:])))
        )
    )
    return Tuple[String, Int](host, port)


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
        var payload = Python.evaluate("lambda s: __import__('json').loads(s)")(
            PythonObject(raw.value())
        )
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
        _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
            payload, PythonObject("d"), data
        )
        var s = Python.evaluate("lambda o: __import__('json').dumps(o)")(payload)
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
