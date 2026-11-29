"""Tests for nova.cache — CacheConfig, ResponseCache, ETag generation, CacheMiddleware install.

The TTL / ``max_entries`` cases below exist because both used to be dead
configuration: nothing ever checked whether an entry had outlived its TTL,
and nothing read ``max_entries``, so the in-process store grew until an
explicit invalidation. They are the executable answer to gap V2-07.
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.cache.types import (
    CacheConfig, ResponseCache, CacheMiddleware, _cc_forbids_sharing,
    _gen_etag, _mem_cache, _response_is_per_user,
)
from nova.cache.store import CacheEntryData

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response, HeaderMap
from nova.http.responses import text
from nova.testing.client import TestClient, body_text


def _str_int(n: Int) raises -> String:
    var _py_str = Python.evaluate("lambda v: str(v)")
    return String(_py_str(Python.int(n)))


def _sleep_ms(ms: Int) raises:
    var nap = Python.evaluate("lambda s: __import__('time').sleep(s)")
    _ = nap(Python.float(Float64(ms) / 1000.0))


def _reset_count() raises:
    var zero = Python.evaluate(
        "lambda: setattr(__import__('sys'), '_nova_cache_probe', 0)"
    )
    _ = zero()


def _next_count() raises -> Int:
    """A call counter that survives across handlers (no module-level vars in Mojo)."""
    var bump = Python.evaluate(
        "lambda: (lambda s: (setattr(s, '_nova_cache_probe',"
        " getattr(s, '_nova_cache_probe', 0) + 1),"
        " getattr(s, '_nova_cache_probe'))[-1])(__import__('sys'))"
    )
    return Int(py=Python.int(bump()))


def h_counted(req: NovaRequest) raises -> Response:
    """Body is the number of times any handler has run — a hit must not bump it."""
    return text(_str_int(_next_count()))


def _has_key(keys: List[String], want: String) -> Bool:
    for i in range(len(keys)):
        if keys[i] == want:
            return True
    return False


def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("ASSERTION FAILED" + (" — " + msg if msg != "" else ""))


def assert_false(cond: Bool, msg: String = "") raises:
    if cond:
        raise Error("ASSERTION FAILED: " + (" — " + msg if msg != "" else ""))


def assert_equal(a: Int, b: Int, msg: String = "") raises:
    if a != b:
        var _py_str = Python.evaluate("lambda v: str(v)")
        var s = String(_py_str(Python.int(a))) + " != " + String(_py_str(Python.int(b)))
        raise Error("ASSERTION FAILED: " + s + ((" — " + msg) if msg != "" else ""))


# ── Tests: ETag generation ─────────────────────────────────────────────


def test_etag_generation() raises:
    """_gen_etag produces consistent hash for same input."""
    var body = List[UInt8]()
    body.resize(11, UInt8(0))
    body[0] = UInt8(104)  # h
    body[1] = UInt8(101)  # e
    body[2] = UInt8(108)  # l
    body[3] = UInt8(108)  # l
    body[4] = UInt8(111)  # o
    body[5] = UInt8(32)   # space
    body[6] = UInt8(119)  # w
    body[7] = UInt8(111)  # o
    body[8] = UInt8(114)  # r
    body[9] = UInt8(108)  # l
    body[10] = UInt8(100) # d

    var etag1 = _gen_etag(body)
    var etag2 = _gen_etag(body)
    assert_true(etag1.byte_length() > 0, "etag should not be empty")
    assert_true(etag1 == etag2, "same body → same etag")

    # Different body → different etag
    var body2 = List[UInt8]()
    body2.resize(12, UInt8(0))
    body2[0] = UInt8(104)
    body2[1] = UInt8(101)
    body2[2] = UInt8(108)
    body2[3] = UInt8(108)
    body2[4] = UInt8(111)
    body2[5] = UInt8(32)
    body2[6] = UInt8(119)
    body2[7] = UInt8(111)
    body2[8] = UInt8(114)
    body2[9] = UInt8(108)
    body2[10] = UInt8(100)
    body2[11] = UInt8(50)

    var etag3 = _gen_etag(body2)
    assert_true(etag1 != etag3, "different body → different etag")


def test_etag_starts_with_quote() raises:
    """ETag is wrapped in double quotes per HTTP spec."""
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(97)
    var etag = _gen_etag(body)
    assert_true(String(etag[byte=0:1]) == '"', "etag starts with quote")


# ── Tests: ResponseCache ───────────────────────────────────────────────


def _present(hit: Optional[CacheEntryData]) -> Bool:
    """``Optional`` 不能隐式当 ``Bool`` 用,断言前先落成一个真的布尔。"""
    if hit:
        return True
    return False


def test_cache_lookup_miss() raises:
    var cache = ResponseCache()
    var hit = cache.lookup("nonexistent")
    assert_false(_present(hit), "查不到的键 → 没有条目")


def test_cache_set_and_lookup() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(4, UInt8(0))
    body[0] = UInt8(99); body[1] = UInt8(97); body[2] = UInt8(99); body[3] = UInt8(104)

    cache.set("key1", '"abc123"', body, "text/plain", 200, 60.0)
    var hit = cache.lookup("key1")
    assert_true(_present(hit), "写入后查得到")
    assert_true(hit.value().etag == '"abc123"', "etag 原样回来")
    assert_equal(len(hit.value().body), 4, "body 原样回来")
    assert_equal(hit.value().status, 200, "status 原样回来")
    assert_true(
        hit.value().content_type == "text/plain", "content_type 原样回来",
    )


def test_cache_size() raises:
    var cache = ResponseCache()
    assert_equal(cache.size(), 0, "fresh cache is empty")
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("k1", '"e1"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 1, "size = 1 after set")
    cache.set("k2", '"e2"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 2, "size = 2 after set")


def test_cache_invalidate() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("k1", '"e1"', body, "text/plain", 200, 60.0)
    cache.set("k2", '"e2"', body, "text/plain", 200, 60.0)
    assert_equal(cache.size(), 2)
    cache.invalidate_key("k1")
    assert_equal(cache.size(), 1, "after invalidate k1")
    cache.invalidate_prefix("k")
    assert_equal(cache.size(), 0, "after invalidate prefix")


def test_cache_clear() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    var _py_str = Python.evaluate("lambda v: str(v)")
    for i in range(5):
        cache.set(
            "k" + String(_py_str(Python.int(i))),
            '"e"',
            body,
            "text/plain",
            200,
            60.0,
        )
    assert_equal(cache.size(), 5)
    cache.clear()
    assert_equal(cache.size(), 0, "clear empties")


def test_cache_keys() raises:
    var cache = ResponseCache()
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    cache.set("a", '"e"', body, "text/plain", 200, 60.0)
    cache.set("b", '"e"', body, "text/plain", 200, 60.0)
    cache.set("c", '"e"', body, "text/plain", 200, 60.0)
    var keys = cache.keys()
    assert_equal(len(keys), 3, "3 keys")


# ── Tests: TTL expiry and max_entries (V2-07) ─────────────────────────


def _x_body() raises -> List[UInt8]:
    var body = List[UInt8]()
    body.resize(1, UInt8(0))
    body[0] = UInt8(120)
    return body^


def test_expired_entry_is_a_miss() raises:
    var cache = ResponseCache(0)  # 0 = 不按条数淘汰，只让 TTL 说话
    cache.set("k", '"e"', _x_body(), "text/plain", 200, -1.0)
    # ttl 取负：``now - cached_at`` 约为 0，恒大于 -1 ⇒ 不必真的睡一觉
    assert_false(_present(cache.lookup("k")), "过期条目按未命中处理")
    assert_equal(cache.size(), 0, "过期条目被顺手清掉")


def test_max_entries_evicts() raises:
    var cache = ResponseCache(2)
    cache.set("a", '"a"', _x_body(), "text/plain", 200, 60.0)
    cache.set("b", '"b"', _x_body(), "text/plain", 200, 60.0)
    cache.set("c", '"c"', _x_body(), "text/plain", 200, 60.0)
    assert_equal(cache.size(), 2, "max_entries=2 → 只剩 2 条")
    assert_false(_present(cache.lookup("a")), "最久未用的 a 被淘汰")
    assert_true(_present(cache.lookup("c")), "最新的 c 还在")


def test_read_refreshes_recency() raises:
    """读也算用 —— 淘汰的是「最久未用」，不是「最先写」."""
    var cache = ResponseCache(2)
    cache.set("a", '"a"', _x_body(), "text/plain", 200, 60.0)
    cache.set("b", '"b"', _x_body(), "text/plain", 200, 60.0)
    _ = cache.lookup("a")  # 触碰 a ⇒ a 比 b 新
    cache.set("c", '"c"', _x_body(), "text/plain", 200, 60.0)
    assert_true(_present(cache.lookup("a")), "读过一次的 a 留下了")
    assert_false(_present(cache.lookup("b")), "一直没碰的 b 被淘汰")
    assert_true(_present(cache.lookup("c")), "刚写的 c 留下了")


def test_unbounded_when_zero() raises:
    var cache = ResponseCache(0)
    cache.set("a", '"a"', _x_body(), "text/plain", 200, 60.0)
    cache.set("b", '"b"', _x_body(), "text/plain", 200, 60.0)
    cache.set("c", '"c"', _x_body(), "text/plain", 200, 60.0)
    assert_equal(cache.size(), 3, "max_entries=0 → 不淘汰")


def test_purge_expired_reports_count() raises:
    var cache = ResponseCache(0)
    cache.set("stale", '"s"', _x_body(), "text/plain", 200, -1.0)
    cache.set("fresh", '"f"', _x_body(), "text/plain", 200, 60.0)
    assert_equal(cache.purge_expired(), 1, "清掉 1 条过期")
    assert_equal(cache.size(), 1, "剩下的是没过期的那条")
    assert_equal(cache.purge_expired(), 0, "再清一次无事发生")


def test_middleware_ttl_expires_then_recomputes() raises:
    """端到端：TTL 之内复用旧答案，TTL 一过就真的重跑 handler.

    body 是「handler 被调用了几次」的计数，所以命中与否直接看得见 ——
    修好之前，第三步读到的仍是旧 body，计数不会增加。
    """
    _reset_count()
    var mc = _mem_cache()
    mc.clear()  # 进程级 store：不清干净会被上一个用例的残留骗过去
    var cfg = CacheConfig()
    cfg.ttl_seconds = 0.05
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())
    app.get("/count", h_counted)
    var client = TestClient.from_app(app)

    var r1 = client.get("/count")
    assert_true(r1.headers.get("X-Cache") == "MISS", "首次请求未命中")
    assert_true(body_text(r1) == "1", "首次请求跑了一次 handler")

    var r2 = client.get("/count")
    assert_true(r2.headers.get("X-Cache") == "HIT", "TTL 内第二次仍是命中")
    assert_true(body_text(r2) == "1", "命中不重跑 handler")

    _sleep_ms(150)  # > 0.05s 的 TTL
    var r3 = client.get("/count")
    assert_true(r3.headers.get("X-Cache") == "MISS", "TTL 过了 → 重新计算")
    assert_true(body_text(r3) == "2", "过期后 handler 第二次被调用")


def test_middleware_cap_bounds_live_entries() raises:
    """端到端：max_entries 真的限制住了进程内的条目数."""
    _reset_count()
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    cfg.ttl_seconds = 30.0
    cfg.max_entries = 2
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())
    app.get("/c1", h_counted)
    app.get("/c2", h_counted)
    app.get("/c3", h_counted)
    var client = TestClient.from_app(app)
    _ = client.get("/c1")
    _ = client.get("/c2")
    _ = client.get("/c3")

    var mc2 = _mem_cache()
    var keys = mc2.keys()
    assert_equal(len(keys), 2, "max_entries=2 → 进程内只留 2 条")
    assert_false(_has_key(keys, "GET:/c1"), "第一条走人了")
    assert_true(_has_key(keys, "GET:/c2"), "第二条还在")
    assert_true(_has_key(keys, "GET:/c3"), "第三条还在")


# ── Tests: CacheConfig ────────────────────────────────────────────────


def test_config_defaults() raises:
    var c = CacheConfig()
    assert_true(c.ttl_seconds > 0, "default ttl > 0")
    assert_equal(c.max_entries, 1000, "default max_entries")
    assert_equal(len(c.cacheable_methods), 1, "default: 1 method")
    assert_equal(len(c.cacheable_statuses), 1, "default: 1 status")


def test_config_permissive() raises:
    var c = CacheConfig.permissive(ttl_sec=30.0)
    assert_true(c.ttl_seconds == 30.0, "permissive honours ttl_sec")
    assert_equal(c.max_entries, 1000, "permissive keeps default entries")
    assert_true(c.backend == "memory", "permissive stays in-process")


def test_config_production() raises:
    var c = CacheConfig.production(ttl_sec=15.0, max_entries=2000)
    assert_equal(c.max_entries, 2000, "production max_entries")
    assert_equal(len(c.cacheable_statuses), 2, "production: 2 statuses")


# ── Tests: CacheMiddleware ────────────────────────────────────────────


def test_middleware_create() raises:
    var mw = CacheMiddleware.permissive()
    var handler = mw.install()
    # install() succeeds without error → handler is valid
    # (cannot directly inspect MiddlewareHandler internals)
    assert_true(True, "install() succeeds")


def test_middleware_production() raises:
    var mw = CacheMiddleware.production()
    var handler = mw.install()
    assert_true(True, "production install() succeeds")


def test_middleware_copy() raises:
    var mw1 = CacheMiddleware.permissive(ttl_sec=10.0)
    var mw2 = mw1.copy()
    # Copy should have same config values
    assert_equal(mw2._config.max_entries, mw1._config.max_entries, "copy preserves config")


# ── Test runner ───────────────────────────────────────────────────────


def h_private(req: NovaRequest) raises -> Response:
    """A per-user answer: private directive plus a session cookie.

    The body is the invocation count, so a cache hit is visible in the
    body itself and not only in the ``X-Cache`` header.
    """
    var out = text(_str_int(_next_count()))
    out.headers.set("Cache-Control", "private, max-age=60")
    out.headers.set("Set-Cookie", "sid=abc")
    return out^


def h_user(req: NovaRequest) raises -> Response:
    """Body varies by the caller's credential, with no privacy directive."""
    var who = String(req.headers.get("Authorization"))
    if who == "":
        who = "anonymous"
    return text("hello " + who)


def test_private_response_is_not_cached() raises:
    """A handler that says private, or sets a cookie, must not be stored.

    The middleware used to overwrite the handler's Cache-Control with
    ``public, max-age=...`` and store the body anyway, so a per-user
    response could be served to the next caller.
    """
    _reset_count()
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())
    app.get("/me", h_private)
    var client = TestClient.from_app(app)

    var r1 = client.get("/me")
    assert_true(
        r1.headers.get("Cache-Control") == "private, max-age=60",
        "handler's Cache-Control is not overwritten",
    )
    assert_true(body_text(r1) == "1", "handler ran once")

    var r2 = client.get("/me")
    assert_true(
        r2.headers.get("X-Cache") == "BYPASS",
        "private response is reported as bypassed, not stored",
    )
    assert_true(
        body_text(r2) == "2", "handler ran again — nothing was served from cache"
    )
    print("[PASS] private_response_is_not_cached")


def test_per_user_signals_independently() raises:
    """Each "do not share" signal must hold on its own.

    ``test_private_response_is_not_cached`` sets ``private`` AND a
    Set-Cookie on the SAME response, so the two checks mask each other:
    dropping either one still leaves the response uncached and the suite
    green.  ``Vary: *`` — the third signal — had no test at all.  Here
    every signal appears alone, plus the two negatives that must NOT
    block (a public directive, a Vary without ``*``).
    """
    # 1. Cache-Control directives, each alone — including a mixed-case
    #    spelling, which only the _lower() call makes match.
    var directives = List[String]()
    directives.append("no-store")
    directives.append("private")
    directives.append("no-cache")
    directives.append("No-Store, max-age=0")
    directives.append("PRIVATE")
    for i in range(len(directives)):
        var r = text("x")
        r.headers.set("Cache-Control", directives[i])
        assert_true(
            _response_is_per_user(r),
            "this directive must block caching on its own: " + directives[i],
        )

    # 2. A session cookie alone.
    var c = text("x")
    c.headers.set("Set-Cookie", "sid=abc")
    assert_true(_response_is_per_user(c), "a Set-Cookie alone must block")

    # 3. Vary: * alone — the response depends on something the key lacks.
    var v = text("x")
    v.headers.set("Vary", "*")
    assert_true(_response_is_per_user(v), "Vary: * alone must block")

    # 4. Negatives — these must be cacheable, or the cache never hits.
    var plain = text("x")
    plain.headers.set("Cache-Control", "public, max-age=60")
    assert_false(
        _response_is_per_user(plain),
        "a public directive must stay cacheable",
    )
    var varied = text("x")
    varied.headers.set("Vary", "Accept-Encoding")
    assert_false(
        _response_is_per_user(varied),
        "a Vary without * must stay cacheable",
    )

    # 5. The predicate itself, spelled out.
    assert_true(_cc_forbids_sharing("NO-STORE"), "matching is case-insensitive")
    assert_false(
        _cc_forbids_sharing("public, max-age=60"),
        "a public directive does not forbid sharing",
    )
    print("[PASS] per_user_signals_independently")


def test_authenticated_request_is_not_cached() raises:
    """Two credentials must never share one cached body."""
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())
    app.get("/who", h_user)
    var client = TestClient.from_app(app)

    var h1 = HeaderMap()
    _ = h1.set("Authorization", "Bearer alice")
    var r1 = client.get("/who", headers=h1^)
    assert_true(body_text(r1) == "hello Bearer alice", "first caller sees own body")

    var h2 = HeaderMap()
    _ = h2.set("Authorization", "Bearer bob")
    var r2 = client.get("/who", headers=h2^)
    assert_true(
        body_text(r2) == "hello Bearer bob",
        "second caller does not receive the first one's body",
    )
    print("[PASS] authenticated_request_is_not_cached")


def test_prefix_anchor_and_reset_self_eviction() raises:
    """Prefix invalidation is anchored, and a re-set key evicts no one.

    ``invalidate_prefix`` matches only at the *start* of a key — the
    same contract ``RedisResponseCache.invalidate_prefix`` keeps via its
    ``prefix + prefix + "*"`` glob — so a key that merely contains the
    prefix mid-string survives.  And re-setting a key under a tight cap
    replaces the entry in place: the set path drops the old recency slot
    *before* appending, so the key never appears twice in the eviction
    order — with ``max_entries=1`` a self-evicting overwrite would wipe
    the very entry it just wrote.
    """
    var body = _x_body()

    # 1. The prefix match is anchored at the key start.
    var cache = ResponseCache(0)
    cache.set("k1", '"a"', body, "text/plain", 200, 60.0)
    cache.set("xk1", '"b"', body, "text/plain", 200, 60.0)
    cache.set("k2", '"c"', body, "text/plain", 200, 60.0)
    cache.invalidate_prefix("k")
    assert_equal(cache.size(), 1, "only the start-anchored keys die")
    assert_true(
        _present(cache.lookup("xk1")),
        "a key containing the prefix mid-string survives",
    )
    cache.clear()

    # 2. A re-set key replaces in place, even under max_entries=1.
    var tight = ResponseCache(1)
    tight.set("k", '"v1"', body, "text/plain", 200, 60.0)
    tight.set("k", '"v2"', body, "text/plain", 200, 60.0)
    var again = tight.lookup("k")
    assert_true(
        _present(again), "an overwrite must not evict the key it wrote"
    )
    assert_true(
        String(again.value().etag) == '"v2"',
        "the overwrite replaced the entry",
    )
    assert_equal(tight.size(), 1, "the recency order keeps one slot per key")


def test_body_hash_etag_is_hex() raises:
    """Body_hash yields 16 legal hex chars, distinct from sha256."""
    var body = List[UInt8]()
    body.resize(1, UInt8(97))
    var et = _gen_etag(body, "body_hash")
    var mid = String(et[byte=1:])
    var n = mid.byte_length()
    var inner = String(mid[byte=0 : n - 1])
    assert_true(inner.byte_length() == 16, "body_hash etag is 16 chars")
    var legal = True
    for ci in range(inner.byte_length()):
        var c = inner[byte=ci : ci + 1]
        var ok = (c >= "0" and c <= "9") or (c >= "a" and c <= "f")
        if not ok:
            legal = False
    assert_true(legal, "body_hash etag chars are all hex")
    assert_true(
        et != _gen_etag(body, "sha256"),
        "body_hash differs from sha256",
    )


def test_cache_headers_fill_and_replay() raises:
    """Defaults fill blank directives; content type replays on hits."""
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    cfg.ttl_seconds = 30.0
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())

    def h_typed(req: NovaRequest) raises -> Response:
        var r = text("typed")
        r.headers.set("Content-Type", "text/html")
        return r^

    app.get("/typed", h_typed)
    var client = TestClient.from_app(app)
    var r1 = client.get("/typed")
    assert_true(
        String(r1.headers.get("Cache-Control")).startswith("public, max-age="),
        "a blank directive gets the default fill",
    )
    assert_true(
        String(r1.headers.get("Content-Type")).startswith("text/html"),
        "handler content type survives",
    )
    var r2 = client.get("/typed")
    assert_true(r2.headers.get("X-Cache") == "HIT", "second is a hit")
    assert_true(
        String(r2.headers.get("Content-Type")).startswith("text/html"),
        "cached content type replays",
    )
    assert_true(
        String(r2.headers.get("Cache-Control")).startswith("public, max-age="),
        "the replayed hit carries the default directive",
    )


def test_cache_credential_bypass_and_304() raises:
    """Cookies disable caching; If-None-Match yields a 304."""
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    cfg.ttl_seconds = 30.0
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())

    def h_plain(req: NovaRequest) raises -> Response:
        return text("plain")

    app.get("/plain", h_plain)
    var client = TestClient.from_app(app)
    var r1 = client.get("/plain")
    var etag = String(r1.headers.get("ETag"))
    assert_true(etag.startswith('\"'), "first response carries an etag")

    # credentialed request: never cached, never a HIT
    var h_cookie = HeaderMap()
    _ = h_cookie.set("Cookie", "session=1")
    var rc1 = client.get("/plain", headers=h_cookie^)
    var h_cookie2 = HeaderMap()
    _ = h_cookie2.set("Cookie", "session=1")
    var rc2 = client.get("/plain", headers=h_cookie2^)
    assert_true(
        rc2.headers.get("X-Cache") != "HIT",
        "a credentialed request is never served from cache",
    )

    # conditional request with a matching etag -> 304
    var h_cond = HeaderMap()
    _ = h_cond.set("If-None-Match", etag)
    var r304 = client.get("/plain", headers=h_cond^)
    assert_true(
        body_text(r304) == "",
        "matching If-None-Match yields an empty body (304)",
    )


def test_cache_preserves_handler_directives() raises:
    """A handler-set cache directive is never overwritten."""
    var mc = _mem_cache()
    mc.clear()
    var cfg = CacheConfig()
    cfg.ttl_seconds = 30.0
    var app = Nova()
    app.add_middleware(CacheMiddleware(cfg).install())

    def h_private(req: NovaRequest) raises -> Response:
        var r = text("secret")
        r.headers.set("Cache-Control", "private, no-store")
        return r^

    app.get("/private", h_private)
    var client = TestClient.from_app(app)
    var r1 = client.get("/private")
    assert_true(
        String(r1.headers.get("Cache-Control")) == "private, no-store",
        "handler cache directive is never overwritten",
    )


def main() raises:
    test_cache_preserves_handler_directives()
    test_cache_credential_bypass_and_304()
    test_cache_headers_fill_and_replay()
    test_body_hash_etag_is_hex()
    var tests = List[String]()
    tests.append("test_etag_generation")
    tests.append("test_etag_starts_with_quote")
    tests.append("test_cache_lookup_miss")
    tests.append("test_cache_set_and_lookup")
    tests.append("test_cache_size")
    tests.append("test_cache_invalidate")
    tests.append("test_cache_clear")
    tests.append("test_cache_keys")
    tests.append("test_expired_entry_is_a_miss")
    tests.append("test_max_entries_evicts")
    tests.append("test_read_refreshes_recency")
    tests.append("test_unbounded_when_zero")
    tests.append("test_purge_expired_reports_count")
    tests.append("test_middleware_ttl_expires_then_recomputes")
    tests.append("test_middleware_cap_bounds_live_entries")
    tests.append("test_config_defaults")
    tests.append("test_config_permissive")
    tests.append("test_config_production")
    tests.append("test_middleware_create")
    tests.append("test_middleware_production")
    tests.append("test_middleware_copy")
    tests.append("test_private_response_is_not_cached")
    tests.append("test_per_user_signals_independently")
    tests.append("test_authenticated_request_is_not_cached")
    tests.append("test_prefix_anchor_and_reset_self_eviction")

    var passed = 0
    var failed = 0
    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_etag_generation":
                test_etag_generation()
            if name == "test_etag_starts_with_quote":
                test_etag_starts_with_quote()
            if name == "test_cache_lookup_miss":
                test_cache_lookup_miss()
            if name == "test_cache_set_and_lookup":
                test_cache_set_and_lookup()
            if name == "test_cache_size":
                test_cache_size()
            if name == "test_cache_invalidate":
                test_cache_invalidate()
            if name == "test_cache_clear":
                test_cache_clear()
            if name == "test_cache_keys":
                test_cache_keys()
            if name == "test_expired_entry_is_a_miss":
                test_expired_entry_is_a_miss()
            if name == "test_max_entries_evicts":
                test_max_entries_evicts()
            if name == "test_read_refreshes_recency":
                test_read_refreshes_recency()
            if name == "test_unbounded_when_zero":
                test_unbounded_when_zero()
            if name == "test_purge_expired_reports_count":
                test_purge_expired_reports_count()
            if name == "test_middleware_ttl_expires_then_recomputes":
                test_middleware_ttl_expires_then_recomputes()
            if name == "test_middleware_cap_bounds_live_entries":
                test_middleware_cap_bounds_live_entries()
            if name == "test_config_defaults":
                test_config_defaults()
            if name == "test_config_permissive":
                test_config_permissive()
            if name == "test_config_production":
                test_config_production()
            if name == "test_middleware_create":
                test_middleware_create()
            if name == "test_middleware_production":
                test_middleware_production()
            if name == "test_middleware_copy":
                test_middleware_copy()
            if name == "test_private_response_is_not_cached":
                test_private_response_is_not_cached()
            if name == "test_per_user_signals_independently":
                test_per_user_signals_independently()
            if name == "test_prefix_anchor_and_reset_self_eviction":
                test_prefix_anchor_and_reset_self_eviction()
            if name == "test_authenticated_request_is_not_cached":
                test_authenticated_request_is_not_cached()
            passed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except e:
            failed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))
            # A bare "FAIL: name" costs a rebuild to diagnose; print why.
            _ = _out2(PythonObject("    -> " + String(e) + "\n"))

    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
