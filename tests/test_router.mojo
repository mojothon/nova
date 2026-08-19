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
from flare.http import Request, Response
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
    var s = String(capacity=len(resp.body) + 1)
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

    # Different path → 404
    var req = Request(method="GET", url="/goodbye")
    var resp = router.dispatch(req)
    assert_true(resp.status == 404, "expected 404, got " + String(resp.status))

    # Different method → 404
    var req2 = Request(method="POST", url="/hello")
    var resp2 = router.dispatch(req2)
    assert_true(resp2.status == 404, "POST /hello should 404 when only GET registered")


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

    # PUT → 404
    var req_put = Request(method="PUT", url="/items")
    var resp_put = router.dispatch(req_put)
    assert_true(resp_put.status == 404)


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
# Runner
# ═══════════════════════════════════════════════════════════════════════

def main() raises:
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
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
