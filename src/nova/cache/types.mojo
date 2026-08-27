"""Response cache types — ETag + in-memory cache + conditional request support.

Design:
- ``CacheEntry`` stores response body + headers + etag + timestamp.
- ``ResponseCache`` is an in-memory TTL cache (Python dict backend).
- ``CacheConfig`` drives middleware behaviour (TTL, max entries, ETag hashing).
- ``CacheMiddleware`` intercepts responses, caches them, and serves 304 on hit.

Usage::

    from nova.cache import CacheMiddleware, CacheConfig

    var cache = CacheMiddleware.production()
    app.add_middleware(cache.install()^)
"""

from flare.http import Response
from std.collections import List, Dict
from std.python import Python, PythonObject
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.cache.redis_cache import RedisResponseCache
from nova.middlewares._config import (
    _next_id, _mw_config_store, _mw_config_get,
)


# ── CacheEntry ────────────────────────────────────────────────────────


struct CacheEntry(Movable):
    """A single cached response."""
    var etag: String
    var body: List[UInt8]
    var content_type: String
    var status: Int
    var cached_at: Float64  # Python time.time()
    var ttl: Float64

    def __init__(
        out self,
        etag: String,
        body: List[UInt8],
        content_type: String,
        status: Int,
        cached_at: Float64,
        ttl: Float64,
    ):
        self.etag = etag
        self.body = body.copy()
        self.content_type = content_type
        self.status = status
        self.cached_at = cached_at
        self.ttl = ttl

    def is_expired(self) raises -> Bool:
        """Check if entry has exceeded its TTL."""
        var _time = Python.evaluate("lambda: __import__('time').time()")
        var now = Float64(py=Python.float(_time()))
        return (now - self.cached_at) > self.ttl


# ── CacheConfig ───────────────────────────────────────────────────────


struct CacheConfig(Movable, Copyable):
    """Configuration for ``CacheMiddleware``."""

    var ttl_seconds: Float64      # default TTL for cached entries
    var max_entries: Int          # max cache entries (LRU eviction)
    var cacheable_methods: List[String]  # which methods to cache
    var cacheable_statuses: List[Int]    # only cache these status codes
    var etag_algorithm: String    # "sha256" / "md5" / "body_hash"
    var exclude_paths: List[String]      # paths never cached
    var vary_headers: List[String]       # Vary header values for cache key
    var backend: String            # "memory" (default) / "redis"
    var redis_host: String
    var redis_port: Int
    var redis_key_prefix: String

    def __init__(out self) raises:
        self.ttl_seconds = 60.0
        self.max_entries = 1000
        self.cacheable_methods = List[String]()
        self.cacheable_methods.append("GET")
        self.cacheable_statuses = List[Int]()
        self.cacheable_statuses.append(200)
        self.etag_algorithm = "sha256"
        self.exclude_paths = List[String]()
        self.vary_headers = List[String]()
        self.backend = "memory"
        self.redis_host = "127.0.0.1"
        self.redis_port = 6379
        self.redis_key_prefix = "nova:cache:"

    @staticmethod
    def permissive(ttl_sec: Float64 = 60.0) raises -> Self:
        var c = Self()
        c.ttl_seconds = ttl_sec
        return c^

    @staticmethod
    def production(
        ttl_sec: Float64 = 30.0, max_entries: Int = 5000,
    ) raises -> Self:
        var c = Self()
        c.ttl_seconds = ttl_sec
        c.max_entries = max_entries
        c.cacheable_statuses = List[Int]()
        c.cacheable_statuses.append(200)
        c.cacheable_statuses.append(304)
        return c^

    @staticmethod
    def redis(
        host: String = "127.0.0.1",
        port: Int = 6379,
        key_prefix: String = "nova:cache:",
        ttl_sec: Float64 = 60.0,
    ) raises -> Self:
        """Preset backed by a shared Redis server (cluster-wide cache)."""
        var c = Self()
        c.ttl_seconds = ttl_sec
        c.backend = "redis"
        c.redis_host = host
        c.redis_port = port
        c.redis_key_prefix = key_prefix
        return c^


# ── Cache helpers ────────────────────────────────────────────────────


def _gen_etag(body: List[UInt8]) raises -> String:
    """Generate an ETag from body content using SHA-256 (via Python hashlib)."""
    # Convert body to Python bytes object for hashing
    var py_body_list = Python.list()
    for bv in body:
        _ = py_body_list.append(Python.int(Int(bv)))
    var py_bytes = Python.evaluate("lambda lst: bytes(lst)")(py_body_list)
    var _hash = Python.evaluate(
        "lambda b: __import__('hashlib').sha256(b).hexdigest()"
    )
    var py_etag = _hash(py_bytes)
    return '"' + String(py_etag) + '"'


def _build_cache_key(req: NovaRequest, vary: List[String]) raises -> String:
    """Build a deterministic cache key from method + path + Vary headers."""
    var parts = req.method + ":" + req.url
    for i in range(len(vary)):
        var hdr = vary[i]
        var val_opt = req.headers.find(hdr)
        var val = val_opt.value() if val_opt else ""
        parts += ":" + hdr + "=" + val
    return parts


def _to_py_config(config: CacheConfig) raises -> PythonObject:
    """Convert CacheConfig to Python dict for storage."""
    var d = Python.dict()
    _ = d.__setitem__("ttl_seconds", value=Python.float(config.ttl_seconds))
    _ = d.__setitem__("max_entries", value=Python.int(config.max_entries))
    _ = d.__setitem__("cacheable_methods", value=Python.list())
    for mid in range(len(config.cacheable_methods)):
        _ = d["cacheable_methods"].append(PythonObject(config.cacheable_methods[mid]))
    _ = d.__setitem__("cacheable_statuses", value=Python.list())
    for sid in range(len(config.cacheable_statuses)):
        _ = d["cacheable_statuses"].append(Python.int(config.cacheable_statuses[sid]))
    _ = d.__setitem__("etag_algorithm", value=PythonObject(config.etag_algorithm))
    _ = d.__setitem__("exclude_paths", value=Python.list())
    for eid in range(len(config.exclude_paths)):
        _ = d["exclude_paths"].append(PythonObject(config.exclude_paths[eid]))
    _ = d.__setitem__("vary_headers", value=Python.list())
    for vid in range(len(config.vary_headers)):
        _ = d["vary_headers"].append(PythonObject(config.vary_headers[vid]))
    _ = d.__setitem__("backend", value=PythonObject(config.backend))
    _ = d.__setitem__("redis_host", value=PythonObject(config.redis_host))
    _ = d.__setitem__("redis_port", value=Python.int(config.redis_port))
    _ = d.__setitem__(
        "redis_key_prefix", value=PythonObject(config.redis_key_prefix)
    )
    return d


def _from_py_config(d: PythonObject) raises -> CacheConfig:
    """Convert Python dict back to CacheConfig."""
    var c = CacheConfig()
    c.ttl_seconds = Float64(py=Python.float(d["ttl_seconds"]))
    c.max_entries = Int(py=Python.int(d["max_entries"]))
    # methods — build directly into config field (List is not ImplicitlyCopyable)
    var py_methods = d["cacheable_methods"]
    var py_len = Python.evaluate("lambda x: len(x)")
    var n_methods = Int(py=Python.int(py_len(py_methods)))
    for i in range(n_methods):
        c.cacheable_methods.append(String(py_methods[PythonObject(i)]))
    # statuses
    var py_statuses = d["cacheable_statuses"]
    var n_statuses = Int(py=Python.int(py_len(py_statuses)))
    for i in range(n_statuses):
        c.cacheable_statuses.append(Int(py=Python.int(py_statuses[PythonObject(i)])))
    # exclude paths
    var py_exclude = d["exclude_paths"]
    var n_exclude = Int(py=Python.int(py_len(py_exclude)))
    for i in range(n_exclude):
        c.exclude_paths.append(String(py_exclude[PythonObject(i)]))
    # vary headers
    var py_vary = d["vary_headers"]
    var n_vary = Int(py=Python.int(py_len(py_vary)))
    for i in range(n_vary):
        c.vary_headers.append(String(py_vary[PythonObject(i)]))
    # redis backend
    c.backend = String(d["backend"])
    c.redis_host = String(d["redis_host"])
    c.redis_port = Int(py=Python.int(d["redis_port"]))
    c.redis_key_prefix = String(d["redis_key_prefix"])
    return c^


# ── Response Cache (in-memory, Python dict backend) ──────────────────


struct ResponseCache(Movable):
    """Thread-safe in-memory response cache.

    Uses Python dict for storage (simplifies thread-safety via Python GIL).
    """

    var _store: PythonObject  # Python dict: key → (CacheEntry JSON)
    var _lock: PythonObject   # threading.Lock

    def __init__(out self) raises:
        self._store = Python.dict()
        self._lock = Python.evaluate(
            "lambda: __import__('threading').Lock()"
        )()

    def get(self, key: String) raises -> PythonObject:
        """Get cached entry as Python dict, or None."""
        var _get = Python.evaluate(
            "lambda store, lock, k: (lock.acquire(), v := store.get(k), lock.release(), v)[-1]"
        )
        return _get(self._store, self._lock, PythonObject(key))

    def set(self, key: String, etag: String, body: List[UInt8], content_type: String, status: Int, ttl: Float64) raises:
        """Store entry in cache."""
        var _set = Python.evaluate(
            "lambda store, lock, k, e: (lock.acquire(), store.__setitem__(k, e), lock.release(), None)[-1]"
        )
        # Convert body to Python list
        var py_body = Python.list()
        for bv in body:
            _ = py_body.append(Python.int(Int(bv)))
        var entry = Python.dict()
        _ = entry.__setitem__("etag", value=PythonObject(etag))
        _ = entry.__setitem__("body", value=py_body)
        _ = entry.__setitem__("content_type", value=PythonObject(content_type))
        _ = entry.__setitem__("status", value=Python.int(status))
        _ = entry.__setitem__("ttl", value=Python.float(ttl))
        _ = entry.__setitem__(
            "cached_at",
            value=Python.evaluate(
                "lambda: __import__('time').time()"
            )(),
        )
        _ = _set(self._store, self._lock, PythonObject(key), entry)

    def invalidate_key(self, key: String) raises:
        """Remove a specific key from cache."""
        var _pop = Python.evaluate(
            "lambda store, lock, k: (lock.acquire(), store.pop(k, None), lock.release(), None)[-1]"
        )
        _ = _pop(self._store, self._lock, PythonObject(key))

    def invalidate_prefix(self, prefix: String) raises:
        """Remove all keys starting with *prefix*."""
        var _clear_prefix = Python.evaluate(
            "lambda store, lock, p: (lock.acquire(), "
            "[store.pop(k, None) for k in list(store.keys()) if k.startswith(p)], "
            "lock.release(), None)[-1]"
        )
        _ = _clear_prefix(self._store, self._lock, PythonObject(prefix))

    def clear(self) raises:
        """Remove all entries."""
        var _clear = Python.evaluate(
            "lambda store, lock: (lock.acquire(), store.clear(), lock.release(), None)[-1]"
        )
        _ = _clear(self._store, self._lock)

    def size(self) raises -> Int:
        """Number of entries in cache."""
        var _len = Python.evaluate("lambda x: len(x)")
        return Int(py=Python.int(_len(self._store)))

    def keys(self) raises -> List[String]:
        """Return all cache keys."""
        var _keys = Python.evaluate("lambda d: list(d.keys())")
        var py_keys = _keys(self._store)
        var _len = Python.evaluate("lambda x: len(x)")
        var n = Int(py=Python.int(_len(py_keys)))
        var out = List[String]()
        for i in range(n):
            out.append(String(py_keys[PythonObject(i)]))
        return out^


# ── Cache Middleware ──────────────────────────────────────────────────


def _cache_none() raises -> PythonObject:
    """A Python ``None`` used as the cache-miss sentinel."""
    return Python.evaluate("lambda: None")()


def _mem_cache() raises -> ResponseCache:
    """The process-global in-memory store (parked on ``sys``)."""
    var cache = ResponseCache()
    var sys_mod = Python.import_module("sys")
    try:
        cache._store = sys_mod._nova_cache_store
    except:
        sys_mod._nova_cache_store = Python.dict()
        cache._store = sys_mod._nova_cache_store
    return cache^


def _redis_cache(config: CacheConfig) raises -> RedisResponseCache:
    """Reuse the process-global Redis connection (fd parked on ``sys``)."""
    var sys_mod = Python.import_module("sys")
    var get_fd = Python.evaluate(
        "lambda s: getattr(s, '_nova_redis_cache_fd', -1)"
    )
    var fd = Int(py=Python.int(get_fd(sys_mod)))
    if fd >= 0:
        return RedisResponseCache.from_fd(fd, config.redis_key_prefix)
    var c = RedisResponseCache(
        config.redis_host, config.redis_port, config.redis_key_prefix
    )
    sys_mod._nova_redis_cache_fd = Python.int(c.fd())
    return c^


def _cache_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: check cache → serve / cache miss → store.

    Honors ``config.backend``: ``"memory"`` (default) uses the
    per-process Python-dict store, ``"redis"`` uses the shared
    ``RedisResponseCache`` (entries visible to every worker / host
    talking to the same Redis server).
    """
    var config = _from_py_config(_mw_config_get("cache"))
    var use_redis = config.backend == "redis"

    # Skip non-cacheable methods
    var method = req.method
    var cacheable = False
    for i in range(len(config.cacheable_methods)):
        if config.cacheable_methods[i] == method:
            cacheable = True
            break
    # Also skip excluded paths
    if cacheable:
        for i in range(len(config.exclude_paths)):
            if req.url.find(config.exclude_paths[i]) != -1:
                cacheable = False
                break

    # Check If-None-Match / cache hit
    if cacheable:
        var cache_key = _build_cache_key(req, config.vary_headers)
        var cached = _cache_none()
        if use_redis:
            cached = _redis_cache(config).get(cache_key)
        else:
            cached = _mem_cache().get(cache_key)
        var is_miss = Python.evaluate("lambda v: v is None")(cached)
        if Int(py=Python.int(is_miss)) == 0:
            # Cache hit — check ETag
            var cached_etag = String(cached["etag"])
            var req_etag = String(req.headers.get("If-None-Match"))
            var py_len = Python.evaluate("lambda x: len(x)")

            if req_etag != "" and req_etag == cached_etag:
                # 304 Not Modified
                var resp = Response(status=304, body=List[UInt8]())
                resp.headers.set("ETag", cached_etag)
                resp.headers.set("Cache-Control", "public, max-age=" + String(
                    Python.evaluate("lambda v: str(v)")(Python.int(Int(config.ttl_seconds)))
                ))
                return resp^

            # Cache hit — serve from cache
            var body = List[UInt8]()
            var py_cached_body = cached["body"]
            var n_body = Int(py=Python.int(py_len(py_cached_body)))
            for bi in range(n_body):
                body.append(UInt8(py=Python.int(py_cached_body[PythonObject(bi)])))

            var resp = Response(
                status=Int(py=Python.int(cached["status"])),
                body=body.copy(),
            )
            resp.headers.set("Content-Type", String(cached["content_type"]))
            resp.headers.set("ETag", cached_etag)
            resp.headers.set("Cache-Control", "public, max-age=" + String(
                Python.evaluate("lambda v: str(v)")(Python.int(Int(config.ttl_seconds)))
            ))
            resp.headers.set("X-Cache", "HIT")
            return resp^

    # Compute cache key before consuming req
    var cache_key = ""
    if cacheable:
        cache_key = _build_cache_key(req, config.vary_headers)

    # Cache miss — execute handler (req consumed here)
    var resp = pipeline.next(req^)

    # Store in cache if cacheable
    if cacheable:
        var status = resp.status
        var should_cache = False
        for i in range(len(config.cacheable_statuses)):
            if config.cacheable_statuses[i] == status:
                should_cache = True
                break

        if should_cache:
            var etag = _gen_etag(resp.body)
            var ct = resp.headers.get("Content-Type")
            var content_type = ct if ct != "" else "text/plain"
            resp.headers.set("ETag", etag)
            resp.headers.set("Cache-Control", "public, max-age=" + String(
                Python.evaluate("lambda v: str(v)")(Python.int(Int(config.ttl_seconds)))
            ))
            resp.headers.set("X-Cache", "MISS")
            if use_redis:
                _redis_cache(config).set(
                    cache_key, etag, resp.body, content_type,
                    status, config.ttl_seconds,
                )
            else:
                _mem_cache().set(
                    cache_key, etag, resp.body, content_type,
                    status, config.ttl_seconds,
                )

    return resp^


struct CacheMiddleware(Movable, Copyable):
    """Response cache middleware with ETag support.

    Intercepts GET responses, caches them, and serves 304 on cache hit.
    Uses an in-memory Python dict backend shared across instances via
    ``sys._nova_cache_store``.

    Usage::

        var cache = CacheMiddleware.permissive(ttl_sec=30)
        app.add_middleware(cache.install()^)
    """

    var _config: CacheConfig

    def __init__(out self, config: CacheConfig) raises:
        self._config = config.copy()

    @staticmethod
    def permissive(ttl_sec: Float64 = 60.0) raises -> Self:
        return Self(CacheConfig.permissive(ttl_sec))

    @staticmethod
    def production(
        ttl_sec: Float64 = 30.0, max_entries: Int = 5000,
    ) raises -> Self:
        return Self(CacheConfig.production(ttl_sec, max_entries))

    @staticmethod
    def redis(
        host: String = "127.0.0.1",
        port: Int = 6379,
        key_prefix: String = "nova:cache:",
        ttl_sec: Float64 = 60.0,
    ) raises -> Self:
        """Middleware backed by a shared Redis server.

        Entries are shared across every Nova worker / host that talks to
        the same Redis — a response cached by one worker is served by
        all of them.  Requires a reachable ``redis-server``; use the
        in-memory preset otherwise.
        """
        return Self(CacheConfig.redis(host, port, key_prefix, ttl_sec))

    def install(self) raises -> MiddlewareHandler:
        var py_config = _to_py_config(self._config)
        _mw_config_store("cache", py_config)
        return MiddlewareHandler(_cache_fn)
