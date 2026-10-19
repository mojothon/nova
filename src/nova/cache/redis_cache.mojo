"""Redis-backed distributed response cache (``nova.cache.redis_cache``).

``RedisResponseCache`` is a drop-in backend for ``CacheMiddleware`` that
keeps cached responses in a shared Redis server instead of a per-process
Python dict.  Every Nova worker (and every separate process / host that
talks to the same Redis) sees the same entries, so a response cached by
one worker is served by all of them — turning the per-worker in-memory
cache into a cluster-wide cache.

Design notes:

* The Redis connection is *process-local*: each worker holds one TCP
  connection (the raw fd is parked on ``sys._nova_redis_cache_fd`` and
  reused across middleware invocations).  Redis itself provides the
  shared state, so no cross-process locking or sockets are needed.
* Entries are serialized to JSON with the Python ``json`` module
  (same shape as the in-memory backend: ``etag`` / ``body`` (byte list)
  / ``content_type`` / ``status`` / ``ttl`` / ``cached_at``), so the
  middleware consumes both backends identically.
* Expiry is delegated to Redis ``SET EX``, so stale entries are evicted
  by the server itself.
* All keys are namespaced under a configurable prefix (default
  ``nova:cache:``) so a Nova cache never collides with other keys on a
  shared Redis instance.
* Explicit :meth:`close` lifecycle — same Mojo move-semantics rationale
  as ``RedisClient``.
"""

from std.collections import List
from std.ffi import c_int
from std.python import Python, PythonObject

from nova.core.clock import wall_clock_s
from nova.tasks.redis_client import RedisClient


def _py_none() raises -> PythonObject:
    """A Python ``None`` singleton (PythonObject cannot be typed None).

    ``PythonObject()`` *is* ``None`` — building it costs nothing, whereas
    ``evaluate("lambda: None")()`` compiled a source string on every cache
    miss.
    """
    return PythonObject()


struct RedisResponseCache(Movable):
    """Distributed response cache stored in Redis.

    Mirrors the public surface of the in-memory ``ResponseCache``
    (``get`` / ``set`` / ``invalidate_key`` / ``invalidate_prefix`` /
    ``clear`` / ``size`` / ``keys``) so both backends plug into
    ``CacheMiddleware`` interchangeably.
    """

    var _client: RedisClient
    var _prefix: String

    def __init__(
        out self,
        host: String = "127.0.0.1",
        port: Int = 6379,
        prefix: String = "nova:cache:",
    ) raises:
        self._client = RedisClient.connect(host, port)
        self._prefix = prefix

    @staticmethod
    def from_fd(fd: Int, prefix: String = "nova:cache:") raises -> Self:
        """Reuse an already-open Redis connection (parked fd on ``sys``)."""
        return Self(fd=fd, prefix=prefix)

    def __init__(out self, *, fd: Int, prefix: String):
        self._client = RedisClient.from_fd(c_int(fd))
        self._prefix = prefix

    def __init__(out self, *, deinit move: Self):
        self._client = move._client^
        self._prefix = move._prefix

    def fd(self) -> Int:
        """The underlying socket descriptor of the shared connection."""
        return Int(self._client.fd())

    def close(mut self):
        """Release the Redis connection.

        Covenant: idempotent and never raises (delegates to
        :class:`RedisClient.close`, which has the same contract).
        Ownership: host/port construction owns the connection and must
        close it explicitly. A ``from_fd`` wrapper shares its caller's fd;
        only the designated owner may close it.
        """
        self._client.close()

    def _full_key(self, key: String) -> String:
        return self._prefix + key

    # ── storage ────────────────────────────────────────────────────────

    def get(self, key: String) raises -> PythonObject:
        """Return the cached entry as a Python dict, or Python ``None``."""
        var raw = self._client.get(self._full_key(key))
        if raw is None:
            return _py_none()
        # import_module hits sys.modules — the lambda it replaces recompiled
        # a source string on every lookup.
        return Python.import_module("json").loads(raw.value())

    def set(
        self,
        key: String,
        etag: String,
        body: List[UInt8],
        content_type: String,
        status: Int,
        ttl: Float64,
    ) raises:
        """Store an entry; expires server-side after ``ceil(ttl)`` seconds."""
        var entry = Python.dict()
        _ = entry.__setitem__("etag", value=PythonObject(etag))
        var py_body = Python.list()
        for bv in body:
            _ = py_body.append(Python.int(Int(bv)))
        _ = entry.__setitem__("body", value=py_body)
        _ = entry.__setitem__("content_type", value=PythonObject(content_type))
        _ = entry.__setitem__("status", value=Python.int(status))
        _ = entry.__setitem__("ttl", value=Python.float(ttl))
        _ = entry.__setitem__(
            "cached_at",
            value=Python.float(wall_clock_s()),
        )
        var text = String(Python.import_module("json").dumps(entry))
        var ttl_int = Int(ttl)
        if Float64(ttl_int) < ttl:
            ttl_int += 1
        _ = self._client.set(self._full_key(key), text, ttl_sec=ttl_int)

    # ── eviction / ops ──────────────────────────────────────────────────

    def invalidate_key(self, key: String) raises:
        """Remove one cached entry."""
        _ = self._client.delete(self._full_key(key))

    def invalidate_prefix(self, prefix: String) raises:
        """Remove every cached entry whose key starts with *prefix*."""
        var full = self._client.keys(self._prefix + prefix + "*")
        for i in range(len(full)):
            _ = self._client.delete(full[i])

    def clear(self) raises:
        """Remove every entry under this cache's namespace."""
        var full = self._client.keys(self._prefix + "*")
        for i in range(len(full)):
            _ = self._client.delete(full[i])

    def size(self) raises -> Int:
        """Number of entries currently cached."""
        return len(self._client.keys(self._prefix + "*"))

    def keys(self) raises -> List[String]:
        """Return all cache keys (namespace prefix stripped)."""
        var full = self._client.keys(self._prefix + "*")
        var plen = self._prefix.byte_length()
        var out = List[String]()
        for i in range(len(full)):
            var k = full[i]
            out.append(String(k[byte=plen:]))
        return out^
