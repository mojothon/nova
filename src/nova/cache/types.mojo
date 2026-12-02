"""Response cache types — ETag + in-memory cache + conditional request support.

Design:
- ``CacheEntryData`` stores response body + content type + etag + timestamp.
- ``ResponseCache`` is an in-memory TTL cache (pure-Mojo store, either
  shared process-wide or private to the instance).
- ``CacheConfig`` drives middleware behaviour (TTL, max entries, ETag hashing).
- ``CacheMiddleware`` intercepts responses, caches them, and serves 304 on hit.

Usage::

    from nova.cache import CacheMiddleware, CacheConfig

    var cache = CacheMiddleware.production()
    app.add_middleware(cache.install()^)
"""

from nova.http import Response
from std.collections import List, Dict
from std.ffi import c_int
from std.python import Python, PythonObject
from nova.core.clock import wall_clock_ns
from nova.security.md5 import md5_hex
from nova.security.sha256 import sha256_hex
from nova.cache.store import (
    CacheEntryData,
    CacheStore,
    _ttl_ran_out,
    cache_store_lock,
    cache_store_unlock,
    shared_cache_store,
)
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.cache.redis_cache import RedisResponseCache
from nova.tasks.redis_client import RedisClient
from nova.middlewares.configs import CacheConfig, middleware_config_cache


# ``CacheConfig`` lives in ``nova.middlewares.configs`` so the request
# path can carry it without a Python round-trip. Imported above, which
# re-exports it — ``from nova.cache.types import CacheConfig`` and the
# presets keep working exactly as before.


# ── Cache helpers ────────────────────────────────────────────────────


def _fnv1a64_hex(data: List[UInt8]) -> String:
    """FNV-1a 64-bit hash of *data* as 16 lowercase hex characters.

    Non-cryptographic and much cheaper than SHA-256 — offered as the
    ``"body_hash"`` ETag algorithm for large bodies on a trusted cache
    path, where an adversary is not trying to force a collision.
    """
    var h = UInt64(0xCBF29CE484222325)
    for i in range(len(data)):
        h = h ^ UInt64(Int(data[i]))
        h = h * UInt64(0x100000001B3)
    var hex = String("0123456789abcdef")
    var s = String("")
    # 64 bits = 16 nibbles, so shift by 4 per digit — shifting by 8 here
    # would ask for shifts >= 64, which are not defined for UInt64.
    for i in range(16):
        var v = Int((h >> UInt64(4 * (15 - i))) & UInt64(0x0F))
        s += String(hex[byte=v])
    return s


def _gen_etag(body: List[UInt8], algorithm: String = "sha256") raises -> String:
    """Generate an ETag from *body* using *algorithm* (pure Mojo).

    *algorithm* is :data:`CacheConfig.etag_algorithm`:

    - ``"sha256"`` (default) — 64 hex chars via ``nova.security.sha256``.
    - ``"md5"`` — 32 hex chars via ``nova.security.md5``.  Acceptable for
      an ETag (a cache validator, not a security primitive); MD5 is
      broken as a hash and must not be used where collisions matter.
    - ``"body_hash"`` — 16 hex chars of FNV-1a 64 (:func:`_fnv1a64_hex`).

    Every digest is computed without leaving Mojo, so a cache miss needs
    no live ``hashlib``.  The results are identical to the ``hashlib``
    versions they replace — verified byte-for-byte, since an ETag is a
    wire value clients compare with ``If-None-Match``.

    Raises:
        Error: *algorithm* is none of the three.  An unknown value is
            never silently downgraded to SHA-256: a cache that quietly
            switched validators would hand clients stale bodies forever.
    """
    if algorithm == "md5":
        return '"' + md5_hex(body) + '"'
    if algorithm == "body_hash":
        return '"' + _fnv1a64_hex(body) + '"'
    if algorithm != "sha256":
        raise Error(
            "CacheConfig.etag_algorithm: expected 'sha256', 'md5' or"
            " 'body_hash', got '" + algorithm + "'"
        )
    return '"' + sha256_hex(body) + '"'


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

    Entries live in a pure-Mojo store (``nova.cache.store``); the read
    path crosses into Python only if you ask it to, through
    :meth:`get`'s dict. Two homes are possible:

    - this instance's own store — what ``ResponseCache()`` has always
      meant, isolated from every other instance;
    - the process-wide store — what :func:`_mem_cache` hands out, shared
      by every request in the process.

    The shared store is guarded by a ``pthread_mutex_t`` that lives in
    its ``mmap`` home, not by a ``threading.Lock``: the point of the
    rewrite is that the request path no longer reaches CPython, so there
    is no interpreter to borrow a lock from.
    """

    var _local: CacheStore
    """This instance's own store, used unless the shared one is selected.

    Inline rather than heap-allocated on purpose: the middleware builds
    one of these per request, and a store leaked per request is not
    acceptable. The shared store is the single object that is
    deliberately never freed.
    """

    var _shared: Optional[Pointer[CacheStore, MutUntrackedOrigin]]
    """Only present in shared mode: a ``Pointer`` cannot be null, so "no
    shared store" has to be modelled as ``None`` rather than as a zero
    address."""

    var _shared_mode: Bool
    var _max_entries: Int
    """Cap on live entries; ``0`` means unbounded. Kept per-instance because
    the store itself is process-global (see ``_mem_cache``)."""

    def __init__(
        out self, max_entries: Int = 1000, shared: Bool = False
    ) raises:
        self._local = CacheStore()
        self._shared = None
        self._shared_mode = shared
        self._max_entries = max_entries
        if shared:
            self._shared = shared_cache_store()

    def lookup(mut self, key: String) raises -> Optional[CacheEntryData]:
        """A **live** entry, or ``None`` — entirely in Mojo.

        This is the entry point the request path uses. Expired entries are
        dropped rather than served — that is what gives ``ttl_seconds`` a
        meaning on this backend — and a hit moves the key to the newest
        end, so ``max_entries`` evicts the least recently *used* entry
        instead of merely the oldest written one.

        The whole read-modify-write is one critical section, which is why
        the lock is taken here rather than inside the store: two workers
        must not both see the same entry as a hit and one of them get the
        recency move wrong.
        """
        if not self._shared_mode:
            return self._local.get(key)
        cache_store_lock()
        var found = self._shared.value()[].get(key)
        cache_store_unlock()
        return found^

    # ⚠️ There used to be a ``get(key) -> PythonObject`` here, returning a
    # Python dict (or None) — the shape it had always had. It is gone as
    # of 5.0.0: the request path had already moved to :meth:`lookup`, and
    # keeping a dict-building reader meant keeping a reason for this type
    # to touch CPython at all. ``lookup`` is the reader now.

    def set(
        mut self,
        key: String,
        etag: String,
        body: List[UInt8],
        content_type: String,
        status: Int,
        ttl: Float64,
    ) raises:
        """Store entry in cache, then evict over the cap (least recently used first).
        """
        var entry = CacheEntryData(etag, body.copy(), content_type, status, ttl)
        if not self._shared_mode:
            self._local.set(key, entry, self._max_entries)
            return
        cache_store_lock()
        self._shared.value()[].set(key, entry, self._max_entries)
        cache_store_unlock()

    def invalidate_key(mut self, key: String) raises:
        """Remove a specific key from cache."""
        if not self._shared_mode:
            self._local.remove(key)
            return
        cache_store_lock()
        self._shared.value()[].remove(key)
        cache_store_unlock()

    def invalidate_prefix(mut self, prefix: String) raises:
        """Remove all keys starting with *prefix*."""
        if not self._shared_mode:
            self._local.remove_prefix(prefix)
            return
        cache_store_lock()
        self._shared.value()[].remove_prefix(prefix)
        cache_store_unlock()

    def clear(mut self) raises:
        """Remove all entries."""
        if not self._shared_mode:
            self._local.clear()
            return
        cache_store_lock()
        self._shared.value()[].clear()
        cache_store_unlock()

    def purge_expired(mut self) raises -> Int:
        """Drop every entry whose TTL has run out; returns how many went."""
        if not self._shared_mode:
            return self._local.purge_expired()
        cache_store_lock()
        var dead = self._shared.value()[].purge_expired()
        cache_store_unlock()
        return dead

    def size(mut self) raises -> Int:
        """Number of **live** entries — expired ones are dropped on the way."""
        if not self._shared_mode:
            return self._local.live_size()
        cache_store_lock()
        var n = self._shared.value()[].live_size()
        cache_store_unlock()
        return n

    def keys(mut self) raises -> List[String]:
        """Keys of the **live** entries — expired ones are dropped first."""
        if not self._shared_mode:
            # 调用结果本来就是 owned 右值,后缀 ^ 在这里没有作用(编译器会告警)。
            return self._local.live_keys()
        cache_store_lock()
        var out = self._shared.value()[].live_keys()
        cache_store_unlock()
        return out^


# ── Cache Middleware ──────────────────────────────────────────────────


def _mem_cache(max_entries: Int = 1000) raises -> ResponseCache:
    """The process-global in-memory store.

    The store is shared across every instance in the process, but the cap is
    carried per call: whichever request is being served decides how far the
    store may grow. Two mounts with different ``max_entries`` therefore share
    one store bounded by the last writer's limit — same class of wart as the
    store being per-process in the first place.

    It used to be parked on ``sys`` as a Python dict; the home is now an
    ``mmap`` (see ``nova.cache.store``), so reaching it costs no Python
    crossing at all.
    """
    return ResponseCache(max_entries, shared=True)


def _redis_cache(config: CacheConfig) raises -> RedisResponseCache:
    """Borrow the process-global Redis connection for this endpoint.

    The returned wrapper must not close the fd; the process slot owns it.
    """
    var sys_mod = Python.import_module("sys")
    var key = config.redis_host + ":" + String(config.redis_port)
    var builtins = Python.import_module("builtins")
    var connections = builtins.getattr(
        sys_mod, "_nova_redis_cache_connections", PythonObject()
    )
    if connections is None:
        connections = Python.dict()
        sys_mod._nova_redis_cache_connections = connections
    var fd = -1
    try:
        fd = Int(py=Python.int(connections[key]))
        var borrowed = RedisClient.from_fd(c_int(fd))
        borrowed.validate()
        return RedisResponseCache.from_fd(fd, config.redis_key_prefix)
    except:
        if fd >= 0:
            connections[key] = Python.int(-1)
            var stale = RedisClient.from_fd(c_int(fd))
            stale.close()
        var c = RedisResponseCache(
            config.redis_host, config.redis_port, config.redis_key_prefix
        )
        connections[key] = Python.int(c.fd())
        return c^


def _hit_response(
    etag: String,
    body: List[UInt8],
    content_type: String,
    status: Int,
    req_etag: String,
    ttl_seconds: Float64,
) raises -> Response:
    """Replay a cached entry: 304 if the client already has it, else the body.

    Shared by both backends so the two agree on what a hit looks like —
    the Redis path reaches this with a body it decoded from Python, the
    in-memory one with a body that never left Mojo.
    """
    var max_age = "public, max-age=" + String(Int(ttl_seconds))
    if req_etag != "" and req_etag == etag:
        var resp = Response(status=304, body=List[UInt8]())
        resp.headers.set("ETag", etag)
        resp.headers.set("Cache-Control", max_age)
        return resp^
    var resp = Response(status=status, body=body.copy())
    resp.headers.set("Content-Type", content_type)
    resp.headers.set("ETag", etag)
    resp.headers.set("Cache-Control", max_age)
    resp.headers.set("X-Cache", "HIT")
    return resp^


def _lower(s: String) -> String:
    """ASCII lower-case — header values are ASCII by construction."""
    var out = List[UInt8]()
    for b in s.as_bytes():
        if b >= UInt8(65) and b <= UInt8(90):
            out.append(b + UInt8(32))
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span[UInt8, _](out))


def _cc_forbids_sharing(cc: String) -> Bool:
    """True when a Cache-Control value asks not to be stored or shared."""
    var low = _lower(cc)
    if low.find("no-store") != -1:
        return True
    if low.find("private") != -1:
        return True
    if low.find("no-cache") != -1:
        return True
    return False


def _req_header(headers: Dict[String, String], name: String) raises -> String:
    """Value of a request header, or ``""`` when absent.

    ``NovaRequest.headers`` is a plain ``Dict``, whose ``get`` hands back
    an ``Optional`` — stringifying that yields the literal ``"None"``, so
    it cannot be used to test for absence.  ``find`` reports it honestly.
    """
    var opt = headers.find(name)
    return opt.value() if opt else ""


def _response_is_per_user(resp: Response) -> Bool:
    """True when a response must not be handed to a different caller.

    Three signals, all of them the handler speaking: it asked for privacy
    in Cache-Control, it set a cookie, or it declared ``Vary: *`` — which
    means the representation depends on something the key does not carry.
    """
    # Response headers are a HeaderMap, whose get() yields "" when absent.
    var cc = String(resp.headers.get("Cache-Control"))
    if cc != "" and _cc_forbids_sharing(cc):
        return True
    if String(resp.headers.get("Set-Cookie")) != "":
        return True
    var vary = String(resp.headers.get("Vary"))
    return vary != "" and _lower(vary).find("*") != -1


def _cache_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware function: check cache → serve / cache miss → store.

    Honors ``config.backend``: ``"memory"`` (default) uses the
    per-process pure-Mojo store, ``"redis"`` uses the shared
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
    # A request that carries a credential is not a shared representation,
    # and the credential is not part of the cache key — so caching it
    # would hand the first caller's body to the next one.
    var credential_bypass = False
    if cacheable and not config.share_authenticated:
        if _req_header(req.headers, "Authorization") != "":
            cacheable = False
            credential_bypass = True
        elif _req_header(req.headers, "Cookie") != "":
            cacheable = False
            credential_bypass = True

    # Check If-None-Match / cache hit
    if cacheable:
        var cache_key = _build_cache_key(req, config.vary_headers)
        var req_etag = String(req.headers.get("If-None-Match"))
        if use_redis:
            # Redis 后端:条目住在别的进程里,取出来必然要说 Python ——
            # 这条路径不参与 python_free 的承诺(见 ``install``)。
            var cached = _redis_cache(config).get(cache_key)
            var b = Python.import_module("builtins")
            var is_miss = b.id(cached) == b.id(Python.none())
            if Int(py=Python.int(is_miss)) == 0:
                var body = List[UInt8]()
                var py_cached_body = cached["body"]
                var n_body = Int(py=Python.int(py_cached_body.__len__()))
                for bi in range(n_body):
                    body.append(
                        UInt8(py=Python.int(py_cached_body[PythonObject(bi)]))
                    )
                return (
                    _hit_response(
                        String(cached["etag"]),
                        body,
                        String(cached["content_type"]),
                        Int(py=Python.int(cached["status"])),
                        req_etag,
                        config.ttl_seconds,
                    )
                )
        else:
            # 内存后端:从查找到组响应,全程留在 Mojo 里 —— 这也是
            # python_free 承诺所指的那条路。
            var store = _mem_cache(mem_cap)
            var hit = store.lookup(cache_key)
            if hit:
                # 只读走到的字段:整个 entry 取出来会连 body 一起复制一遍。
                var body = hit.value().body.copy()
                return (
                    _hit_response(
                        hit.value().etag,
                        body,
                        hit.value().content_type,
                        hit.value().status,
                        req_etag,
                        config.ttl_seconds,
                    )
                )

    # Compute cache key before consuming req
    var cache_key = ""
    if cacheable:
        cache_key = _build_cache_key(req, config.vary_headers)

    # Cache miss — execute handler (req consumed here)
    var resp = pipeline.next(req^)
    if credential_bypass:
        # Report it rather than staying silent: a caller debugging a cache
        # that never hits needs to see why.
        resp.headers.set("X-Cache", "BYPASS")

    # Store in cache if cacheable
    if cacheable:
        var status = resp.status
        var should_cache = False
        for i in range(len(config.cacheable_statuses)):
            if config.cacheable_statuses[i] == status:
                should_cache = True
                break

        if should_cache and _response_is_per_user(resp):
            # Storable by every other rule, but this response names a
            # user — say so instead of storing it quietly.
            should_cache = False
            resp.headers.set("X-Cache", "BYPASS")

        if should_cache:
            var etag = _gen_etag(resp.body, config.etag_algorithm)
            var ct = resp.headers.get("Content-Type")
            var content_type = ct if ct != "" else "text/plain"
            resp.headers.set("ETag", etag)
            # Never overwrite a directive the handler set on purpose; only
            # fill in the default when it said nothing.
            if String(resp.headers.get("Cache-Control")) == "":
                resp.headers.set(
                    "Cache-Control",
                    "public, max-age=" + String(Int(config.ttl_seconds)),
                )
            resp.headers.set("X-Cache", "MISS")
            if use_redis:
                _redis_cache(config).set(
                    cache_key,
                    etag,
                    resp.body,
                    content_type,
                    status,
                    config.ttl_seconds,
                )
            else:
                var store = _mem_cache(mem_cap)
                store.set(
                    cache_key,
                    etag,
                    resp.body,
                    content_type,
                    status,
                    config.ttl_seconds,
                )

    return resp^


struct CacheMiddleware(Copyable, Movable):
    """Response cache middleware with ETag support.

    Intercepts GET responses, caches them, and serves 304 on cache hit.
    The in-memory backend keeps its entries in a pure-Mojo store shared
    across every instance in the process (see ``nova.cache.store``) — not
    in a Python dict parked on ``sys``, which is what it used to do.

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
        ttl_sec: Float64 = 30.0,
        max_entries: Int = 5000,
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

        ``python_free`` is promised **for the in-memory backend only**.
        There the entries are Mojo values in an ``mmap`` home, so serving
        a hit never reaches CPython. Redis is a different animal: it is a
        Python round-trip by construction, so a Redis-backed mount stays
        silent rather than promising what it breaks — and one silent
        middleware is enough to put the whole app back on the
        Python-bound lane, which is the honest answer here.
        """
        var pure = self._config.backend != "redis"
        return MiddlewareHandler(
            _cache_fn,
            middleware_config_cache(self._config.copy()),
            python_free=pure,
        )
