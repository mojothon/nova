"""Tests for the Redis-backed distributed response cache.

Covers the ``RedisResponseCache`` backend directly (round-trip, miss,
TTL expiry, invalidation, clear/keys/size, prefix isolation, fd reuse)
plus a full middleware HTTP flow (MISS → HIT → 304) with
``CacheMiddleware.redis()`` against a throwaway ``redis-server``.

Run with a live Redis on ``NOVA_REDIS_PORT`` (default 6399), e.g.:

    pixi run mojo run -I src tests/test_redis_cache.mojo
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http import HeaderMap, Response

from nova.app import Nova
from nova.cache import CacheMiddleware, RedisResponseCache
from nova.cache.types import _redis_cache
from nova.core.request import NovaRequest
from nova.middlewares.configs import CacheConfig
from nova.session.store import _redis_client
from nova.http.responses import text
from nova.testing.client import TestClient, body_text


def _redis_port() raises -> Int:
    var getenv = Python.evaluate(
        "lambda k, d: __import__('os').environ.get(k, d)"
    )
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova Redis cache test FAILED: " + msg)
    print("  ok:", msg)


def _bytes_of(chars: String) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(chars.byte_length()):
        out.append(chars.unsafe_ptr().unsafe_load(i))
    return out^


def _sleep(secs: Float64) raises:
    _ = Python.evaluate("lambda s: __import__('time').sleep(s)")(
        Python.float(secs)
    )


def _is_none(obj: PythonObject) raises -> Bool:
    var r = Python.evaluate("lambda v: v is None")(obj)
    return Int(py=Python.int(r)) != 0


# ═══════════════════════════════════════════════════════════════════
#  Backend tests
# ═══════════════════════════════════════════════════════════════════


def test_set_get_roundtrip() raises:
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t1:")
    var body = _bytes_of("hi")
    c.set("k1", '"etag1"', body, "text/plain", 200, 60.0)
    var v = c.get("k1")
    _assert(not _is_none(v), "hit returns an entry dict")
    _assert(String(v["etag"]) == '"etag1"', "etag round-trips")
    _assert(Int(py=Python.int(v["status"])) == 200, "status round-trips")
    _assert(
        String(v["content_type"]) == "text/plain", "content_type round-trips"
    )
    var py_body = v["body"]
    var n = Int(py=Python.int(Python.evaluate("lambda x: len(x)")(py_body)))
    _assert(n == 2, "body length round-trips")
    var b0 = UInt8(py=Python.int(py_body[PythonObject(0)]))
    var b1 = UInt8(py=Python.int(py_body[PythonObject(1)]))
    _assert(Int(b0) == 104 and Int(b1) == 105, "body bytes round-trip")
    c.close()


def test_get_miss() raises:
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t2:")
    _assert(_is_none(c.get("missing")), "missing key → Python None")
    c.close()


def test_ttl_expiry() raises:
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t3:")
    c.set("exp", '"e"', _bytes_of("x"), "text/plain", 200, 1.0)
    _assert(c.size() == 1, "entry stored with TTL")
    _sleep(1.4)
    _assert(_is_none(c.get("exp")), "entry expired server-side (SET EX)")
    _assert(c.size() == 0, "expired key no longer counted")
    c.close()


def test_invalidate_key_and_prefix() raises:
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t4:")
    var body = _bytes_of("a")
    c.set("a", '"a"', body, "text/plain", 200, 60.0)
    c.set("b", '"b"', body, "text/plain", 200, 60.0)
    c.set("b1", '"b1"', body, "text/plain", 200, 60.0)
    _assert(c.size() == 3, "three entries stored")
    c.invalidate_key("a")
    _assert(c.size() == 2, "invalidate_key removes exactly one")
    c.invalidate_prefix("b")
    _assert(c.size() == 0, "invalidate_prefix removes all b* entries")
    c.close()


def test_clear_keys_size() raises:
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t5:")
    var body = _bytes_of("b")
    c.set("k1", '"k"', body, "text/plain", 200, 60.0)
    c.set("k2", '"k"', body, "text/plain", 200, 60.0)
    var ks = c.keys()
    _assert(len(ks) == 2, "keys() lists both entries")
    _assert(
        (ks[0] == "k1" and ks[1] == "k2") or (ks[0] == "k2" and ks[1] == "k1"),
        "keys() strips the namespace prefix",
    )
    _assert(c.size() == 2, "size() counts entries")
    c.clear()
    _assert(c.size() == 0, "clear() empties the namespace")
    c.close()


def test_prefix_isolation() raises:
    var c1 = RedisResponseCache("127.0.0.1", _redis_port(), "nova:iso1:")
    var c2 = RedisResponseCache("127.0.0.1", _redis_port(), "nova:iso2:")
    c1.set("same", '"v"', _bytes_of("c"), "text/plain", 200, 60.0)
    _assert(_is_none(c2.get("same")), "different namespace → isolated")
    _assert(c1.size() == 1 and c2.size() == 0, "sizes stay isolated")
    c1.close()
    c2.close()


def test_fd_reuse() raises:
    var os = Python.import_module("os")
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t6:")
    c.set("k", '"v"', _bytes_of("d"), "text/plain", 200, 60.0)
    var before = len(os.listdir("/proc/self/fd"))
    var c2 = RedisResponseCache.from_fd(c.fd(), "nova:t6:")
    var after = len(os.listdir("/proc/self/fd"))
    var v = c2.get("k")
    _assert(not _is_none(v), "from_fd reuses the same connection")
    _assert(after == before, "from_fd opens no additional connection")
    c2.close()


def test_endpoint_slots_do_not_cross_reuse() raises:
    var sys_mod = Python.import_module("sys")
    sys_mod._nova_redis_cache_connections = Python.dict()
    sys_mod._nova_session_redis_connections = Python.dict()

    var cache_config = CacheConfig.redis(port=_redis_port())
    var cache = _redis_cache(cache_config)
    _assert(cache.fd() >= 0, "cache slot opens the configured endpoint")
    var msg = ""
    try:
        _ = _redis_cache(CacheConfig.redis(host="not-an-ip", port=6399))
    except e:
        msg = String(e)
    _assert(
        msg.find("invalid IP") >= 0,
        "cache slot does not reuse another endpoint",
    )

    var session = _redis_client("127.0.0.1", _redis_port())
    _assert(
        Int(session.fd()) >= 0, "session slot opens the configured endpoint"
    )
    msg = ""
    try:
        _ = _redis_client("not-an-ip", 6399)
    except e:
        msg = String(e)
    _assert(
        msg.find("invalid IP") >= 0,
        "session slot does not reuse another endpoint",
    )

    var socket = Python.import_module("socket")
    var os = Python.import_module("os")
    var before = len(os.listdir("/proc/self/fd"))
    for _ in range(8):
        var current_cache = _redis_cache(cache_config)
        var cache_socket = socket.socket(fileno=current_cache.fd())
        cache_socket.shutdown(2)
        _ = cache_socket.detach()
        var recovered_cache = _redis_cache(cache_config)
        recovered_cache.set(
            "recovered", '"r"', _bytes_of("ok"), "text/plain", 200, 60.0
        )
        _assert(
            not _is_none(recovered_cache.get("recovered")),
            "cache slot reconnects after invalidation",
        )
        var current_session = _redis_client("127.0.0.1", _redis_port())
        var session_socket = socket.socket(fileno=Int(current_session.fd()))
        session_socket.shutdown(2)
        _ = session_socket.detach()
        var recovered_session = _redis_client("127.0.0.1", _redis_port())
        _assert(
            recovered_session.ping(),
            "session slot reconnects after invalidation",
        )
    var after = len(os.listdir("/proc/self/fd"))
    _assert(after == before, "repeated slot recovery does not leak descriptors")


# ═══════════════════════════════════════════════════════════════════
#  Middleware integration (full HTTP flow through the pipeline)
# ═══════════════════════════════════════════════════════════════════


def h_cached(req: NovaRequest) raises -> Response:
    return text("redis-cache-ok")


def test_middleware_redis_flow() raises:
    var port = _redis_port()
    # flush any leftover entries from previous runs (same Redis server)
    var cleanup = RedisResponseCache("127.0.0.1", port, "nova:mw:")
    cleanup.clear()
    cleanup.close()
    var app = Nova()
    var cache = CacheMiddleware.redis(
        port=port, key_prefix="nova:mw:", ttl_sec=60.0
    )
    app.add_middleware(cache.install())
    app.get("/hello", h_cached)
    var client = TestClient.from_app(app)

    # 1. first GET → 200 + MISS + ETag
    var r1 = client.get("/hello")
    _assert(r1.status == 200, "first GET → 200")
    _assert(r1.headers.get("X-Cache") == "MISS", "first GET → X-Cache: MISS")
    var etag = r1.headers.get("ETag")
    _assert(etag != "", "first GET sets an ETag")
    _assert(body_text(r1) == "redis-cache-ok", "first GET serves the body")

    # 2. second GET (no conditional) → 200 + HIT, served from Redis
    var r2 = client.get("/hello")
    _assert(r2.status == 200, "second GET → 200")
    _assert(r2.headers.get("X-Cache") == "HIT", "second GET → X-Cache: HIT")
    _assert(body_text(r2) == "redis-cache-ok", "HIT serves the cached body")

    # 3. conditional GET with matching ETag → 304
    var h304 = HeaderMap()
    h304.set("If-None-Match", etag)
    var r3 = client.get("/hello", headers=h304^)
    _assert(r3.status == 304, "matching If-None-Match → 304")
    _assert(r3.headers.get("ETag") == etag, "304 echoes the ETag")

    # 4. a second app sharing the same Redis sees the same cache
    #    (simulates another worker / host)
    var app2 = Nova()
    var cache2 = CacheMiddleware.redis(
        port=port, key_prefix="nova:mw:", ttl_sec=60.0
    )
    app2.add_middleware(cache2.install())
    app2.get("/hello", h_cached)
    var client2 = TestClient.from_app(app2)
    var r4 = client2.get("/hello")
    _assert(
        r4.headers.get("X-Cache") == "HIT", "second app reads same Redis entry"
    )


# ═══════════════════════════════════════════════════════════════════
#  Runner
# ═══════════════════════════════════════════════════════════════════


def test_ttl_ceiling_and_entry_shape() raises:
    """``ceil(ttl)`` is the stored EX, and cached_at is on the envelope.

    A fractional TTL must round **up**: ``set(..., 2.5)`` stores ``EX 3``
    — flooring to 2 evicts the entry half a second before its deadline,
    and a cache that dies early is a cache that silently misses.  And
    the stored envelope carries ``cached_at`` (age bookkeeping for the
    middleware) — dropping the field would change the documented entry
    shape with nothing to notice it.
    """
    var c = RedisResponseCache("127.0.0.1", _redis_port(), "nova:t9:")
    var body = _bytes_of("z")
    c.set("ceil", '"c"', body, "text/plain", 200, 2.5)
    var v = c.get("ceil")
    _assert(not _is_none(v), "the fractional-ttl entry is stored")
    _assert(
        Float64(py=Python.float(v["ttl"])) == 2.5,
        "the envelope keeps the fractional ttl verbatim",
    )
    _assert(
        Float64(py=Python.float(v["cached_at"])) > 0,
        "cached_at is on the envelope",
    )
    _sleep(2.2)
    _assert(
        not _is_none(c.get("ceil")),
        "still alive at 2.2s: EX was ceil'd to 3, not floored to 2",
    )
    _sleep(1.2)
    _assert(
        _is_none(c.get("ceil")),
        "expired by 3.4s: the ceiling is the real deadline",
    )
    c.close()


def main() raises:
    print("Redis response-cache tests")
    test_set_get_roundtrip()
    test_get_miss()
    test_ttl_expiry()
    test_invalidate_key_and_prefix()
    test_clear_keys_size()
    test_prefix_isolation()
    test_fd_reuse()
    test_endpoint_slots_do_not_cross_reuse()
    test_middleware_redis_flow()
    test_ttl_ceiling_and_entry_shape()
    print("Nova Redis cache test PASSED.")
