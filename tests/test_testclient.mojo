"""Unit tests for Nova TestClient — in-process request testing.

Validates:
- Basic GET / POST / PUT / DELETE / PATCH
- Path parameter extraction
- Query string parsing
- Custom headers (Authorization, X-Request-ID, etc.)
- Middleware pipeline execution
- 404 for unmatched routes
- Response body helpers (body_text, body_json, body_lines)
- from_app() constructor
"""

from std.collections import List, Dict

from nova.http import Response, HeaderMap, Request
from flare.net import SocketAddr, IpAddr

from nova.app import Nova, NovaAppHandler, StaticMount
from nova.assembly.app_handler import _path_only
from nova.core.request import NovaRequest
from nova.http.exception import ExceptionHandler
from nova.core.lifecycle import BeforeRequestHook, AfterRequestHook
from nova.routing.router import Router
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.responses import json, text, html
from nova.testing.client import TestClient, body_text, body_json, body_lines
from nova.routing.router import Router


# ═══════════════════════════════════════════════════════════════════
#  Assertion helpers
# ═══════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal(a: String, b: String, msg: String = "") raises:
    if a != b:
        var detail = msg if msg != "" else "assert_equal failed"
        raise Error(detail + ": '" + a + "' != '" + b + "'")


def assert_status(resp: Response, expected: Int, msg: String = "") raises:
    if resp.status != expected:
        var detail = msg if msg != "" else "status mismatch"
        raise Error(
            detail + ": expected " + String(expected) + ", got " + String(resp.status)
        )


# ═══════════════════════════════════════════════════════════════════
#  Route handlers (module-level, used by add_route)
# ═══════════════════════════════════════════════════════════════════


def h_hello(req: NovaRequest) raises -> Response:
    return text("hello")


def h_json_echo(req: NovaRequest) raises -> Response:
    return json('{"status":"ok","message":"hello"}')


def h_echo_id(req: NovaRequest) raises -> Response:
    var val = req.param("id")
    return text(val)


def h_echo_name(req: NovaRequest) raises -> Response:
    var val = req.param("name")
    return text(val)


def h_echo_body(req: NovaRequest) raises -> Response:
    return text(req.body_text())


def h_echo_auth(req: NovaRequest) raises -> Response:
    var auth = req.header("Authorization")
    var ct = req.header("Content-Type")
    var result = "auth=" + auth + " ct=" + ct
    return text(result)


def h_echo_request_id(req: NovaRequest) raises -> Response:
    var rid = req.header("X-Request-ID")
    return text(rid)


def h_created(req: NovaRequest) raises -> Response:
    return json('{"created":true}', 201)


# ── Middleware test handler ──────────────────────────────────


def h_mw_echo(req: NovaRequest) raises -> Response:
    """Return state values set by middleware."""
    var a = req.state.find("mw-a")
    var b = req.state.find("mw-b")
    var sa = "a="
    var sb = " b="
    if a:
        sa += a.value()
    else:
        sa += "none"
    if b:
        sb += b.value()
    else:
        sb += "none"
    return text(sa + sb)


# ── Middleware that sets request state ───────────────────────


def mw_set_a(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    req.state["mw-a"] = "hello-from-mw"
    return pipeline.next(req^)


def mw_set_b(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    req.state["mw-b"] = "world-from-mw"
    return pipeline.next(req^)


# ═══════════════════════════════════════════════════════════════════
#  Test 1: Basic GET
# ═══════════════════════════════════════════════════════════════════


def test_basic_get() raises:
    var app = Nova()
    app.get("/hello", h_hello)
    app.get("/json", h_json_echo)

    var client = TestClient.from_app(app)

    # GET /hello → 200 text/plain
    var resp = client.get("/hello")
    assert_status(resp, 200, "GET /hello")
    assert_equal(body_text(resp), "hello")

    # GET /json → 200 JSON
    var resp2 = client.get("/json")
    assert_status(resp2, 200, "GET /json")
    assert_equal(body_text(resp2), '{"status":"ok","message":"hello"}')


# ═══════════════════════════════════════════════════════════════════
#  Test 2: 404 not found
# ═══════════════════════════════════════════════════════════════════


def test_not_found() raises:
    var app = Nova()
    app.get("/hello", h_hello)

    var client = TestClient.from_app(app)

    var resp = client.get("/goodbye")
    assert_status(resp, 404, "missing path → 404")
    # 路径不存在时不带 Allow；这条是「两种未命中又混回同一个答案」的早期信号
    assert_true(String(resp.headers.get("Allow")) == "", "404 keeps quiet about methods")
    assert_true(
        body_text(resp).find("Route not found") != -1,
        "404 detail names the miss: " + body_text(resp),
    )

    # V2-02：路径在、动词不在 ⇒ 405 + Allow（改之前这里是 404）
    var resp2 = client.post("/hello")
    assert_status(resp2, 405, "wrong method → 405")
    assert_true(String(resp2.headers.get("Allow")) == "GET", "Allow names the method that does work")
    assert_true(
        body_text(resp2).find("allowed: GET") != -1,
        "405 detail names the allowed method: " + body_text(resp2),
    )


def mw_passthrough(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    return pipeline.next(req^)


def test_miss_terminal_405_detail() raises:
    """With an onion, the 405 miss flows through the terminal + problem fill."""
    var app = Nova()
    app.add_middleware(MiddlewareHandler(mw_passthrough))
    app.get("/typed", h_hello)
    var client = TestClient.from_app(app)
    var resp = client.post("/typed")
    assert_status(resp, 405, "wrong verb is a 405 through the terminal")
    assert_true(
        body_text(resp).find("allowed: GET") != -1,
        "the terminal detail names the allowed method: " + body_text(resp),
    )


# ═══════════════════════════════════════════════════════════════════
#  Test 3: Path parameter extraction
# ═══════════════════════════════════════════════════════════════════


def test_path_params() raises:
    var app = Nova()
    app.get("/users/{id}", h_echo_id)
    app.get("/api/{version}/items/{name}", h_echo_name)

    var client = TestClient.from_app(app)

    var resp = client.get("/users/42")
    assert_status(resp, 200)
    assert_equal(body_text(resp), "42")

    var resp2 = client.get("/api/v2/items/nova")
    assert_status(resp2, 200)
    assert_equal(body_text(resp2), "nova")


# ═══════════════════════════════════════════════════════════════════
#  Test 4: Query string parsing
# ═══════════════════════════════════════════════════════════════════


def h_echo_query(req: NovaRequest) raises -> Response:
    var role = req.query("role")
    var page = req.query("page")
    return text("role=" + role + " page=" + page)


def test_query_string() raises:
    var app = Nova()
    app.get("/search", h_echo_query)

    var client = TestClient.from_app(app)

    var resp = client.get("/search?role=admin&page=2")
    assert_status(resp, 200)
    assert_equal(body_text(resp), "role=admin page=2")


# ═══════════════════════════════════════════════════════════════════
#  Test 5: POST / PUT / PATCH / DELETE methods
# ═══════════════════════════════════════════════════════════════════


def test_http_methods() raises:
    var app = Nova()
    app.get("/items", h_hello)
    app.post("/items", h_created)
    app.put("/items/{id}", h_echo_id)
    app.patch("/items/{id}", h_echo_id)
    app.delete("/items/{id}", h_echo_id)

    var client = TestClient.from_app(app)

    # GET → 200
    var r1 = client.get("/items")
    assert_status(r1, 200)
    assert_equal(body_text(r1), "hello")

    # POST → 201
    var r2 = client.post("/items")
    assert_status(r2, 201)
    assert_equal(body_text(r2), '{"created":true}')

    # PUT → 200 with path param
    var r3 = client.put("/items/99")
    assert_status(r3, 200)
    assert_equal(body_text(r3), "99")

    # PATCH → 200 with path param
    var r4 = client.patch("/items/77")
    assert_status(r4, 200)
    assert_equal(body_text(r4), "77")

    # DELETE → 200 with path param
    var r5 = client.delete("/items/55")
    assert_status(r5, 200)
    assert_equal(body_text(r5), "55")


# ═══════════════════════════════════════════════════════════════════
#  Test 6: POST with body
# ═══════════════════════════════════════════════════════════════════


def _str_to_bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def test_post_body() raises:
    var app = Nova()
    app.post("/echo", h_echo_body)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes('{"hello":"world"}')
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var resp = client.post("/echo", body=body^, headers=headers^)
    assert_status(resp, 200)
    assert_equal(body_text(resp), '{"hello":"world"}')


# ═══════════════════════════════════════════════════════════════════
#  Test 7: Custom headers (Authorization, X-Request-ID)
# ═══════════════════════════════════════════════════════════════════


def test_custom_headers() raises:
    var app = Nova()
    app.get("/auth-header", h_echo_auth)
    app.get("/request-id", h_echo_request_id)

    var client = TestClient.from_app(app)

    # Authorization + Content-Type
    var h1 = HeaderMap()
    h1.set("Authorization", "Bearer token-abc")
    h1.set("Content-Type", "application/json")
    var resp = client.get("/auth-header", headers=h1^)
    assert_status(resp, 200)
    assert_equal(
        body_text(resp),
        "auth=Bearer token-abc ct=application/json",
    )

    # X-Request-ID
    var h2 = HeaderMap()
    h2.set("X-Request-ID", "req-12345")
    var resp2 = client.get("/request-id", headers=h2^)
    assert_status(resp2, 200)
    assert_equal(body_text(resp2), "req-12345")


# ═══════════════════════════════════════════════════════════════════
#  Test 8: Middleware pipeline
# ═══════════════════════════════════════════════════════════════════


def test_middleware_pipeline() raises:
    var app = Nova()
    app.add_middleware(MiddlewareHandler(mw_set_a))
    app.add_middleware(MiddlewareHandler(mw_set_b))
    app.get("/mw-test", h_mw_echo)

    var client = TestClient.from_app(app)

    var resp = client.get("/mw-test")
    assert_status(resp, 200)
    assert_equal(
        body_text(resp),
        "a=hello-from-mw b=world-from-mw",
    )


# ═══════════════════════════════════════════════════════════════════
#  Test 9: JSON body parsing in response
# ═══════════════════════════════════════════════════════════════════


def test_response_json() raises:
    var app = Nova()
    app.get("/json", h_json_echo)

    var client = TestClient.from_app(app)

    var resp = client.get("/json")
    assert_status(resp, 200)

    # Parse the JSON body — just verifying no parse error.
    var val = body_json(resp)

    # Value.__str__() produces JSON repr; string values include quotes.
    assert_equal(
        String(val["status"]),
        '"ok"',
        "json status field",
    )
    assert_equal(
        String(val["message"]),
        '"hello"',
        "json message field",
    )


# ═══════════════════════════════════════════════════════════════════
#  Test 10: body_lines helper
# ═══════════════════════════════════════════════════════════════════


def h_multi_line(req: NovaRequest) raises -> Response:
    return text("line1\nline2\nline3\n")


def test_body_lines() raises:
    var app = Nova()
    app.get("/lines", h_multi_line)

    var client = TestClient.from_app(app)

    var resp = client.get("/lines")
    var lines = body_lines(resp)
    assert_true(len(lines) == 3, "expected 3 lines, got " + String(len(lines)))
    assert_equal(lines[0], "line1")
    assert_equal(lines[1], "line2")
    assert_equal(lines[2], "line3")


# ═══════════════════════════════════════════════════════════════════
#  Test 11: TestClient(NovaAppHandler) constructor
# ═══════════════════════════════════════════════════════════════════


def test_handler_constructor() raises:
    """Verify TestClient accepts a pre-built NovaAppHandler."""
    var router = Router()
    router.add_route("GET", "/direct", h_hello)
    var mws = List[MiddlewareHandler]()
    var exc_handlers = Dict[Int, ExceptionHandler]()
    var before_hooks = List[BeforeRequestHook]()
    var after_hooks = List[AfterRequestHook]()
    var max_body_size = Optional[Int]()
    var static_mounts = List[StaticMount]()
    var trusted_proxies = List[String]()
    var handler = NovaAppHandler(
        router^, mws^, exc_handlers^, before_hooks^, after_hooks^,
        max_body_size^, static_mounts^, trusted_proxies^,
    )
    var client = TestClient(handler^)

    var resp = client.get("/direct")
    assert_status(resp, 200)
    assert_equal(body_text(resp), "hello")


# ═══════════════════════════════════════════════════════════════════
#  Runner
# ═══════════════════════════════════════════════════════════════════


def test_path_only_query_strip() raises:
    """`_path_only` strips from the first '?' — including position 0.

    The guard is `q >= 0`; every routed request carries the '?' well
    past position 0, so a `> 0` bound (which returns the WHOLE url,
    query and all, when the url starts with '?') was never walked.
    """
    assert_true(_path_only("/echo?x=1") == "/echo", "a query is stripped")
    assert_true(_path_only("/echo") == "/echo", "no query leaves the path alone")
    assert_true(_path_only("?x=1") == "", "a leading '?' strips to empty")


def test_typed_empty_error_body_is_untouched() raises:
    """An empty 4xx that already has a Content-Type is not rewritten."""
    var app = Nova()

    def h_empty(req: NovaRequest) raises -> Response:
        var r = Response(status=429)
        r.headers.set("Content-Type", "application/vnd.custom")
        return r^

    app.get("/throttled", h_empty)
    var client = TestClient.from_app(app)
    var resp = client.get("/throttled")
    assert_status(resp, 429, "the typed empty error body is untouched")
    assert_equal(body_text(resp), "", "no problem body is invented")


def main() raises:
    test_miss_terminal_405_detail()
    test_typed_empty_error_body_is_untouched()
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_path_only_query_strip")
    tests.append("test_basic_get")
    tests.append("test_not_found")
    tests.append("test_path_params")
    tests.append("test_query_string")
    tests.append("test_http_methods")
    tests.append("test_post_body")
    tests.append("test_custom_headers")
    tests.append("test_middleware_pipeline")
    tests.append("test_response_json")
    tests.append("test_body_lines")
    tests.append("test_handler_constructor")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_path_only_query_strip":
                test_path_only_query_strip()
            elif name == "test_basic_get":
                test_basic_get()
            elif name == "test_not_found":
                test_not_found()
            elif name == "test_path_params":
                test_path_params()
            elif name == "test_query_string":
                test_query_string()
            elif name == "test_http_methods":
                test_http_methods()
            elif name == "test_post_body":
                test_post_body()
            elif name == "test_custom_headers":
                test_custom_headers()
            elif name == "test_middleware_pipeline":
                test_middleware_pipeline()
            elif name == "test_response_json":
                test_response_json()
            elif name == "test_body_lines":
                test_body_lines()
            elif name == "test_handler_constructor":
                test_handler_constructor()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
