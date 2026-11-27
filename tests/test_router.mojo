"""Unit tests for Nova Router — Segment Trie routing.

Validates:
- Route registration and dispatch
- 404 for unmatched paths
- Path parameter extraction (single and multi-segment)
- Static segment priority over dynamic segments
- Different HTTP methods on same path
- Query string stripping during match
- Route introspection via walk_routes()
- match() API with manual params dict
"""

from std.collections import List, Dict, Optional
from nova.http import Request, Response
from nova.routing.router import Router, RouteMeta
from nova.core.request import NovaRequest


# ═══════════════════════════════════════════════════════════════════════
# Helpers
# ═══════════════════════════════════════════════════════════════════════

def _bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8](capacity=s.byte_length())
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _body_str(resp: Response) raises -> String:
    """Decode response body bytes into a String for assertions."""
    var s = String(capacity_bytes=len(resp.body) + 1)
    for b in resp.body:
        s += chr(Int(b))
    return s^


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_false(condition: Bool, msg: String = "") raises:
    if condition:
        var detail = msg if msg != "" else "assertion failed (expected false)"
        raise Error(detail)


# ═══════════════════════════════════════════════════════════════════════
# Route handler factories (module-level, used by add_route)
# ═══════════════════════════════════════════════════════════════════════

def _h_echo_ok(req: NovaRequest) raises -> Response:
    var body = _bytes("ok")
    return Response(status=200, body=body^)


def _raw_ok(req: Request) raises -> Response:
    """Raw-lane handler — used to prove Allow asks that lane too."""
    var body = _bytes("raw")
    return Response(status=200, body=body^)


def _h_echo_created(req: NovaRequest) raises -> Response:
    var body = _bytes("created")
    return Response(status=201, body=body^)


def _h_echo_id(req: NovaRequest) raises -> Response:
    """Echo the ``id`` path parameter as response body."""
    var val = req.param("id")
    var body = _bytes(val)
    return Response(status=200, body=body^)


def _h_echo_name(req: NovaRequest) raises -> Response:
    """Echo the ``name`` path parameter as response body."""
    var val = req.param("name")
    var body = _bytes(val)
    return Response(status=200, body=body^)


def _h_echo_two_params(req: NovaRequest) raises -> Response:
    """Echo ``version/id`` as response body."""
    var v = req.param("version")
    var i = req.param("id")
    var body = _bytes(v + "/" + i)
    return Response(status=200, body=body^)


# ═══════════════════════════════════════════════════════════════════════
# Test 1: Basic route registration + dispatch
# ═══════════════════════════════════════════════════════════════════════

def test_register_and_dispatch() raises:
    var router = Router()
    router.add_route("GET", "/hello", _h_echo_ok)

    var req = Request(method="GET", url="/hello")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200, "expected 200, got " + String(resp.status))
    assert_true(_body_str(resp) == "ok", "expected body 'ok'")


# ═══════════════════════════════════════════════════════════════════════
# Test 2: 404 for unmatched paths
# ═══════════════════════════════════════════════════════════════════════

def test_not_found() raises:
    var router = Router()
    router.add_route("GET", "/hello", _h_echo_ok)

    # Different path → 404（路径本身不存在）
    var req = Request(method="GET", url="/goodbye")
    var resp = router.dispatch(req)
    assert_true(resp.status == 404, "expected 404, got " + String(resp.status))

    # Different method → 405（V2-02：路径在，动词不对）
    var req2 = Request(method="POST", url="/hello")
    var resp2 = router.dispatch(req2)
    assert_true(resp2.status == 405, "POST /hello should be 405 when only GET registered, got " + String(resp2.status))
    assert_true(String(resp2.headers.get("Allow")) == "GET", "405 names what does work")


# ═══════════════════════════════════════════════════════════════════════
# Test 3: Single path parameter extraction
# ═══════════════════════════════════════════════════════════════════════

def test_path_param_single() raises:
    var router = Router()
    router.add_route("GET", "/users/{id}", _h_echo_id)

    var req = Request(method="GET", url="/users/42")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "42", "expected '42', got: " + _body_str(resp))

    var req2 = Request(method="GET", url="/users/abc-123")
    var resp2 = router.dispatch(req2)
    assert_true(_body_str(resp2) == "abc-123", "expected 'abc-123', got: " + _body_str(resp2))


# ═══════════════════════════════════════════════════════════════════════
# Test 4: Multi-segment path parameter extraction
# ═══════════════════════════════════════════════════════════════════════

def test_path_param_multi() raises:
    var router = Router()
    router.add_route("GET", "/api/{version}/users/{id}", _h_echo_two_params)

    var req = Request(method="GET", url="/api/v2/users/99")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "v2/99", "expected 'v2/99', got: " + _body_str(resp))


# ═══════════════════════════════════════════════════════════════════════
# Test 5: Static segment priority over dynamic segment
# ═══════════════════════════════════════════════════════════════════════

def test_static_priority() raises:
    """Static /users/me must match before /users/{id}."""
    var router = Router()
    # Register dynamic first, then static
    router.add_route("GET", "/users/{id}", _h_echo_id)
    router.add_route("GET", "/users/me", _h_echo_name)

    # /users/me → must match static, not dynamic
    var req = Request(method="GET", url="/users/me")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "", _body_str(resp))  # name handler returns req.param("name") which is ""

    # /users/42 → must match dynamic
    var req2 = Request(method="GET", url="/users/42")
    var resp2 = router.dispatch(req2)
    assert_true(_body_str(resp2) == "42", "dynamic should match /users/42")


# ═══════════════════════════════════════════════════════════════════════
# Test 6: Different HTTP methods on same path
# ═══════════════════════════════════════════════════════════════════════

def test_multi_method() raises:
    var router = Router()
    router.add_route("GET", "/items", _h_echo_ok)
    router.add_route("POST", "/items", _h_echo_created)

    # GET → ok handler (200)
    var req_get = Request(method="GET", url="/items")
    var resp_get = router.dispatch(req_get)
    assert_true(resp_get.status == 200)
    assert_true(_body_str(resp_get) == "ok")

    # POST → created handler (201)
    var req_post = Request(method="POST", url="/items")
    var resp_post = router.dispatch(req_post)
    assert_true(resp_post.status == 201)
    assert_true(_body_str(resp_post) == "created")

    # PUT → 405（V2-02）：同一条路径注册了两个动词，第三个动词是「不许」而不是「不存在」
    var req_put = Request(method="PUT", url="/items")
    var resp_put = router.dispatch(req_put)
    assert_true(resp_put.status == 405, "PUT /items → 405, got " + String(resp_put.status))
    assert_true(String(resp_put.headers.get("Allow")) == "GET, POST",
                "both registered verbs are advertised")


# ═══════════════════════════════════════════════════════════════════════
# Test 7: Query string is stripped before matching
# ═══════════════════════════════════════════════════════════════════════

def test_query_string_stripping() raises:
    var router = Router()
    router.add_route("GET", "/users/{id}", _h_echo_id)

    var req = Request(method="GET", url="/users/42?name=nova&role=admin")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "42",
                "query string should be stripped, body should be '42', got: " + _body_str(resp))


# ═══════════════════════════════════════════════════════════════════════
# Test 8: walk_routes() introspection
# ═══════════════════════════════════════════════════════════════════════

def test_walk_routes() raises:
    var router = Router()
    router.add_route("GET", "/users/{id}", _h_echo_id)
    router.add_route("POST", "/users", _h_echo_created)
    router.add_route("GET", "/api/{version}/items/{item_id}", _h_echo_two_params)

    var metas = router.walk_routes()
    assert_true(len(metas) == 3, "expected 3 routes, got " + String(len(metas)))

    # Collect into searchable form (order is DFS, not guaranteed)
    var found_get_users_param = False
    var found_post_users = False
    var found_get_api = False

    for i in range(len(metas)):
        var m = metas[i].copy()
        if m.method == "GET" and m.path == "/users/{id}":
            found_get_users_param = True
            assert_true(len(m.path_params) == 1)
            assert_true(m.path_params[0] == "id")
        if m.method == "POST" and m.path == "/users":
            found_post_users = True
            assert_true(len(m.path_params) == 0)
        if m.method == "GET" and m.path == "/api/{version}/items/{item_id}":
            found_get_api = True
            assert_true(len(m.path_params) == 2)
            assert_true(m.path_params[0] == "version")
            assert_true(m.path_params[1] == "item_id")

    assert_true(found_get_users_param, "should find GET /users/{id}")
    assert_true(found_post_users, "should find POST /users")
    assert_true(found_get_api, "should find GET /api/{version}/items/{item_id}")


# ═══════════════════════════════════════════════════════════════════════
# Test 9: match() API returns correct handler index and fills params
# ═══════════════════════════════════════════════════════════════════════

def test_match_api() raises:
    var router = Router()
    router.add_route("GET", "/users/{id}", _h_echo_id)
    router.add_route("POST", "/users", _h_echo_created)

    var params = Dict[String, String]()
    var req = Request(method="GET", url="/users/77")
    var idx_opt = router.match(req, params)

    assert_true(not (not idx_opt), "should match GET /users/77")
    var idx = idx_opt.take()
    assert_true(idx >= 0, "handler index should be >= 0")

    # Check params were filled
    var opt_id = params.find("id")
    assert_true(not (not opt_id), "params should contain 'id'")
    assert_true(opt_id.value() == "77", "id param should be '77'")


# ═══════════════════════════════════════════════════════════════════════
# Test 10: Empty router returns 404 for any request
# ═══════════════════════════════════════════════════════════════════════

def test_empty_router() raises:
    var router = Router()
    var req = Request(method="GET", url="/anything")
    var resp = router.dispatch(req)
    assert_true(resp.status == 404, "empty router should return 404")


# ═══════════════════════════════════════════════════════════════════════
# Test 11: Root path "/"
# ═══════════════════════════════════════════════════════════════════════

def test_root_path() raises:
    var router = Router()
    router.add_route("GET", "/", _h_echo_ok)

    var req = Request(method="GET", url="/")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200)
    assert_true(_body_str(resp) == "ok")


# ═══════════════════════════════════════════════════════════════════════
# Test 12: walk_routes on empty router
# ═══════════════════════════════════════════════════════════════════════

def test_walk_routes_empty() raises:
    var router = Router()
    var metas = router.walk_routes()
    assert_true(len(metas) == 0, "empty router should return no routes")


# ═══════════════════════════════════════════════════════════════════════
# Test 13: V2-02 —— 路径存在但方法没注册：405 + Allow
# ═══════════════════════════════════════════════════════════════════════

def test_method_mismatch_is_405_with_allow() raises:
    """V2-02：路径注册过、方法没注册 → **405**，且必须带 ``Allow``

    RFC 9110 §15.5.6 让 ``Allow`` 成为 405 的必带头部是有原因的：只说「不许」
    不说「哪些许」，客户端只能挨个动词试过去。翻之前这两种未命中都是 404
    （本节原来的钉子钉的就是那个 404），客户端拿到的信息是零。
    """
    var router = Router()
    router.add_route("GET", "/orders", _h_echo_ok)
    router.add_route("POST", "/orders", _h_echo_ok)
    router.add_route("GET", "/orders/{id}", _h_echo_id)

    var resp_put = router.dispatch(Request(method="PUT", url="/orders"))
    assert_true(resp_put.status == 405,
                "PUT /orders → 405, got " + String(resp_put.status))
    assert_true(String(resp_put.headers.get("Allow")) == "GET, POST",
                "Allow lists every method registered on the path")

    # 带参数的路由是另一个答案：/orders/{id} 只注册了 GET
    var resp_delete = router.dispatch(Request(method="DELETE", url="/orders/42"))
    assert_true(resp_delete.status == 405, "DELETE /orders/42 → 405")
    assert_true(String(resp_delete.headers.get("Allow")) == "GET",
                "the param route only registered GET")

    # body 也得说清楚 —— curl 不带 -i 的人看不见 Allow
    var body_delete = _body_str(resp_delete)
    assert_true(body_delete.find("Method Not Allowed") >= 0,
                "405 body names itself")
    assert_true(body_delete.find("DELETE /orders/42") >= 0,
                "405 body echoes method + path")
    assert_true(body_delete.find("allowed: GET") >= 0,
                "405 body repeats the allowed set")

    # OPTIONS 是「我来问这条路怎么走」的请求，正是 405 的主场
    var resp_options = router.dispatch(Request(method="OPTIONS", url="/orders"))
    assert_true(resp_options.status == 405, "OPTIONS on a known path → 405")
    assert_true(String(resp_options.headers.get("Allow")) == "GET, POST",
                "OPTIONS gets the same Allow")


# ═══════════════════════════════════════════════════════════════════════
# Test 14: V2-02 —— 区分开了，但「路径不存在」仍是 404，且不带 Allow
# ═══════════════════════════════════════════════════════════════════════

def test_missing_path_is_still_404_without_allow() raises:
    """做了 405 不能顺手给 404 也加上 ``Allow``

    ``match()`` 对两种未命中的回答依旧一致（都是 ``None``）—— 区分是分发层的
    判断，路由表只是「这条请求没有 handler」。这条钉的是另一半：空 ``Allow``
    列表意味着路径本身不存在，那种请求回 404 且不带 ``Allow``，否则客户端会把
    「没有这条路」读成「这条路有别的动词可用」。
    """
    var router = Router()
    router.add_route("GET", "/orders", _h_echo_ok)

    var params_missing = Dict[String, String]()
    var idx_missing = router.match(Request(method="GET", url="/nope"), params_missing)
    assert_true(not idx_missing, "unknown path still does not match")

    var params_wrong = Dict[String, String]()
    var idx_wrong = router.match(Request(method="DELETE", url="/orders"), params_wrong)
    assert_true(not idx_wrong, "wrong method still does not match")

    var resp_missing = router.dispatch(Request(method="GET", url="/nope"))
    assert_true(resp_missing.status == 404, "unknown path → 404")
    assert_true(String(resp_missing.headers.get("Allow")) == "",
                "404 carries no Allow")
    assert_true(_body_str(resp_missing).find("Method Not Allowed") < 0,
                "404 body must not claim to be a 405")


# ═══════════════════════════════════════════════════════════════════════
# Test 15: V2-02 —— Allow 的顺序不是注册顺序
# ═══════════════════════════════════════════════════════════════════════

def test_allow_order_does_not_follow_registration() raises:
    """同一张路由表必须给出逐字节相同的 ``Allow``

    顺序跟着注册走的话，把 ``app.post`` 移到 ``app.get`` 上面就能改变每一个
    405 响应当中的一个头部 —— 服务端毫无理由的变化，客户端却可能把它当缓存键
    或做字符串比较。
    """
    var first = Router()
    first.add_route("POST", "/checkout", _h_echo_ok)
    first.add_route("GET", "/checkout", _h_echo_ok)
    first.add_route("DELETE", "/checkout", _h_echo_ok)

    var second = Router()
    second.add_route("DELETE", "/checkout", _h_echo_ok)
    second.add_route("GET", "/checkout", _h_echo_ok)
    second.add_route("POST", "/checkout", _h_echo_ok)

    var resp_first = first.dispatch(Request(method="PUT", url="/checkout"))
    var resp_second = second.dispatch(Request(method="PUT", url="/checkout"))
    var allow_first = String(resp_first.headers.get("Allow"))
    var allow_second = String(resp_second.headers.get("Allow"))

    assert_true(allow_first == allow_second,
                "same table ⇒ same Allow, got '" + allow_first + "' vs '" + allow_second + "'")
    assert_true(allow_first == "GET, POST, DELETE",
                "canonical order, got '" + allow_first + "'")


# ═══════════════════════════════════════════════════════════════════════
# Test 16: V2-02 —— Allow 问过 raw 车道，且不报 ``*``
# ═══════════════════════════════════════════════════════════════════════

def test_allow_covers_raw_lane_and_omits_any() raises:
    """``Allow`` 要问过两条车道，也不能把通配方法报出来：``*``

    raw 车道也是路由的一部分：只注册了 ``app.raw_get`` 的路径，在 trie 眼里
    根本不存在，但对客户端是存在的 —— 不问它就把它判成 404。
    ``*`` 相反：它不是一个可以发出去的方法，报出来等于让客户端重试一个服务器
    不认识的词。它会正常匹配，所以压根轮不到 405 出场。
    """
    var router = Router()
    router.add_route("GET", "/both", _h_echo_ok)
    router.add_route("*", "/any", _h_echo_ok)
    router.raw.add("GET", "/raw-only", _raw_ok)

    # ANY 命中 ⇒ 没有 405
    var hit = router.dispatch(Request(method="DELETE", url="/any"))
    assert_true(hit.status == 200, "* covers every verb, so nothing is 'not allowed'")

    # 两条车道各有一个 GET ⇒ Allow 里只出现一次
    router.raw.add("GET", "/both", _raw_ok)
    var resp_both = router.dispatch(Request(method="PUT", url="/both"))
    assert_true(resp_both.status == 405, "PUT /both → 405")
    assert_true(String(resp_both.headers.get("Allow")) == "GET",
                "each method appears once, got '" + String(resp_both.headers.get("Allow")) + "'")

    # 只有 raw 车道认识这条路径
    var resp_raw = router.dispatch(Request(method="PUT", url="/raw-only"))
    assert_true(resp_raw.status == 405, "PUT /raw-only → 405")
    assert_true(String(resp_raw.headers.get("Allow")) == "GET",
                "the raw lane is part of the answer")


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════

def _h_echo_y(req: NovaRequest) raises -> Response:
    """Echo the ``y`` path parameter (ANY fallback probe)."""
    var val = req.param("y")
    var body = _bytes(val)
    return Response(status=200, body=body^)


def test_any_fallback_params_and_slash_equivalence() raises:
    """ANY fallback delivers its own params; slashes are transparent.

    When the concrete method walk fails partway, it may have written
    partial params into the caller's dict — the ANY retry must deliver
    *its* bindings (``y``), not the stale partial ones (``x``), and a
    route must match identically with doubled or trailing slashes,
    since ``_parse_segments`` drops empty parts.
    """
    var router = Router()
    router.add_route("GET", "/a/{x}/c", _h_echo_id)
    router.add_route("*", "/a/{y}", _h_echo_y)

    var resp = router.dispatch(Request(method="GET", url="/a/q"))
    assert_true(
        resp.status == 200, "the ANY fallback fires, got " + String(resp.status)
    )
    assert_true(
        _body_str(resp) == "q",
        "the ANY route sees its own param binding, got '" + _body_str(resp) + "'",
    )

    var slashy = Router()
    slashy.add_route("GET", "/a/b/c", _h_echo_ok)
    var r1 = slashy.dispatch(Request(method="GET", url="/a//b/c"))
    assert_true(r1.status == 200, "a doubled slash matches the same route")
    var r2 = slashy.dispatch(Request(method="GET", url="/a/b/c/"))
    assert_true(r2.status == 200, "a trailing slash matches the same route")



# ######################################################################
# Test: an empty-parameter segment braces stay a literal (123 #cmp3)
# ######################################################################

def test_empty_param_braces_stay_literal() raises:
    var router = Router()
    router.add_route("GET", "/a/{}", _h_echo_ok)
    # the literal path matches itself
    var req = Request(method="GET", url="/a/{}")
    var resp = router.dispatch(req)
    assert_true(resp.status == 200, "the braces segment matches itself literally")
    # flip hazard: treating an empty param as a wildcard would match any value
    var req2 = Request(method="GET", url="/a/x")
    var resp2 = router.dispatch(req2)
    assert_true(resp2.status == 404, "a bare braces segment must not become a wildcard")
def test_url_for_named_roundtrip() raises:
    """A named route round-trips and an unknown name raises verbatim."""
    var router = Router()
    router.add_route("GET", "/users/{id}", _h_echo_ok, name="user")
    var params = Dict[String, String]()
    params["id"] = "42"
    assert_true(
        router.url_for("user", params) == "/users/42",
        "a named route builds its path: " + router.url_for("user", params),
    )
    var caught = False
    var msg = ""
    try:
        _ = router.url_for("no_such_route", params)
    except e:
        caught = True
        msg = String(e)
    assert_true(caught, "an unknown route name raises")
    assert_true(
        msg.startswith("url_for: no route named '"),
        "the error names the route lookup: " + msg,
    )


def main() raises:
    test_url_for_named_roundtrip()
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_register_and_dispatch")
    tests.append("test_not_found")
    tests.append("test_path_param_single")
    tests.append("test_path_param_multi")
    tests.append("test_static_priority")
    tests.append("test_multi_method")
    tests.append("test_query_string_stripping")
    tests.append("test_walk_routes")
    tests.append("test_match_api")
    tests.append("test_empty_router")
    tests.append("test_root_path")
    tests.append("test_walk_routes_empty")
    tests.append("test_method_mismatch_is_405_with_allow")
    tests.append("test_missing_path_is_still_404_without_allow")
    tests.append("test_allow_order_does_not_follow_registration")
    tests.append("test_allow_covers_raw_lane_and_omits_any")
    tests.append("test_any_fallback_params_and_slash_equivalence")
    tests.append("test_empty_param_braces_stay_literal")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_register_and_dispatch":
                test_register_and_dispatch()
            elif name == "test_not_found":
                test_not_found()
            elif name == "test_path_param_single":
                test_path_param_single()
            elif name == "test_path_param_multi":
                test_path_param_multi()
            elif name == "test_static_priority":
                test_static_priority()
            elif name == "test_multi_method":
                test_multi_method()
            elif name == "test_query_string_stripping":
                test_query_string_stripping()
            elif name == "test_walk_routes":
                test_walk_routes()
            elif name == "test_match_api":
                test_match_api()
            elif name == "test_empty_router":
                test_empty_router()
            elif name == "test_root_path":
                test_root_path()
            elif name == "test_walk_routes_empty":
                test_walk_routes_empty()
            elif name == "test_method_mismatch_is_405_with_allow":
                test_method_mismatch_is_405_with_allow()
            elif name == "test_missing_path_is_still_404_without_allow":
                test_missing_path_is_still_404_without_allow()
            elif name == "test_allow_order_does_not_follow_registration":
                test_allow_order_does_not_follow_registration()
            elif name == "test_allow_covers_raw_lane_and_omits_any":
                test_allow_covers_raw_lane_and_omits_any()
            elif name == "test_any_fallback_params_and_slash_equivalence":
                test_any_fallback_params_and_slash_equivalence()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
