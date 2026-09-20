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

from nova.http import Response
from std.collections import List, Dict
from std.python import Python, PythonObject
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.cache.redis_cache import RedisResponseCache
from nova.middlewares.configs import CacheConfig, middleware_config_cache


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


# ``CacheConfig`` lives in ``nova.middlewares.configs`` so the request
# path can carry it without a Python round-trip. Imported above, which
# re-exports it — ``from nova.cache.types import CacheConfig`` and the
# presets keep working exactly as before.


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


# ── Response Cache (in-memory, Python dict backend) ──────────────────


struct ResponseCache(Movable):
    """In-memory response cache with real TTL expiry and a real entry cap.

    Uses Python dict for storage (simplifies thread-safety via Python GIL).

    It used to be a plain dict with nothing ever leaving it: entries sat
    there until an explicit ``invalidate_*`` / ``clear()``, and
    ``max_entries`` was read by nobody. Both now mean what they say, so this
    backend and the Redis one agree on what "cached" means — an expired
    entry is a miss, and the store never holds more than ``max_entries``
    live entries.
    """

    var _store: PythonObject  # Python dict: key → entry dict
    var _lock: PythonObject   # threading.Lock
    var _max_entries: Int
    """Cap on live entries; ``0`` means unbounded. Kept per-instance because
    the store itself is process-global (see ``_mem_cache``)."""

    def __init__(out self, max_entries: Int = 1000) raises:
        self._store = Python.dict()
        self._lock = Python.evaluate(
            "lambda: __import__('threading').Lock()"
        )()
        self._max_entries = max_entries

    def get(self, key: String) raises -> PythonObject:
        """Get a **live** entry as a Python dict, or None.

        Expired entries are dropped rather than served — that is what gives
        ``ttl_seconds`` a meaning on this backend. A hit also moves the key
        to the newest end of the store, so ``max_entries`` evicts the least
        recently *used* entry instead of merely the oldest written one.
        """
        var _get = Python.evaluate(
            "lambda store, lock, k: (lock.acquire(), v := store.get(k),"
            " stale := v is not None and (__import__('time').time()"
            " - v.get('cached_at', 0.0)) > v.get('ttl', float('inf')),"
            " store.pop(k, None) if stale else None,"
            " store.__setitem__(k, store.pop(k))"
            " if (v is not None and not stale) else None,"
            " lock.release(), None if (v is None or stale) else v)[-1]"
        )
        return _get(self._store, self._lock, PythonObject(key))

    def set(self, key: String, etag: String, body: List[UInt8], content_type: String, status: Int, ttl: Float64) raises:
        """Store entry in cache, then evict over the cap (least recently used first)."""
        var _set = Python.evaluate(
            "lambda store, lock, k, e, maxn: (lock.acquire(), store.pop(k, None),"
            " store.__setitem__(k, e),"
            " [store.pop(next(iter(store)), None)"
            " for _ in range(max(0, len(store) - maxn))] if maxn > 0 else None,"
            " lock.release(), None)[-1]"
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
        _ = _set(
            self._store, self._lock, PythonObject(key), entry,
            Python.int(self._max_entries),
        )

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

    def purge_expired(self) raises -> Int:
        """Drop every entry whose TTL has run out; returns how many went."""
        var _purge = Python.evaluate(
            "lambda store, lock: (lock.acquire(),"
            " dead := [kk for kk in list(store.keys())"
            " if (__import__('time').time() - store[kk].get('cached_at', 0.0))"
            " > store[kk].get('ttl', float('inf'))],"
            " [store.pop(kk, None) for kk in dead],"
            " lock.release(), len(dead))[-1]"
        )
        return Int(py=Python.int(_purge(self._store, self._lock)))

    def size(self) raises -> Int:
        """Number of **live** entries — expired ones are dropped on the way."""
        _ = self.purge_expired()
        var _len = Python.evaluate("lambda x: len(x)")
        return Int(py=Python.int(_len(self._store)))

    def keys(self) raises -> List[String]:
        """Keys of the **live** entries — expired ones are dropped first."""
        _ = self.purge_expired()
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


def _mem_cache(max_entries: Int = 1000) raises -> ResponseCache:
    """The process-global in-memory store (parked on ``sys``).

    The store is shared across every instance in the process, but the cap is
    carried per call: whichever request is being served decides how far the
    store may grow. Two mounts with different ``max_entries`` therefore share
    one store bounded by the last writer's limit — same class of wart as the
    store being per-process in the first place.
    """
    var cache = ResponseCache(max_entries)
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
    var config = pipeline.cfg().value()[].cache.copy()
    var use_redis = config.backend == "redis"
    var mem_cap = config.max_entries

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
            cached = _mem_cache(mem_cap).get(cache_key)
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
                resp.headers.set("Cache-Control", "public, max-age=" + String(Int(config.ttl_seconds)))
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
            resp.headers.set("Cache-Control", "public, max-age=" + String(Int(config.ttl_seconds)))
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
            resp.headers.set("Cache-Control", "public, max-age=" + String(Int(config.ttl_seconds)))
            resp.headers.set("X-Cache", "MISS")
            if use_redis:
                _redis_cache(config).set(
                    cache_key, etag, resp.body, content_type,
                    status, config.ttl_seconds,
                )
            else:
                _mem_cache(mem_cap).set(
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
        """Return a ``MiddlewareHandler`` carrying this instance's config.

        Stored under the constant key ``"cache"`` before, which meant the cache
        actually serving your app was whichever instance installed last in the
        process — one Redis-backed whale quietly overriding every other mount.
        """
        return MiddlewareHandler(
            _cache_fn, middleware_config_cache(self._config.copy())
        )
