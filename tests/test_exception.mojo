"""Unit tests for global exception handling (nova.http.exception).

Validates:
- ``http_exception(status, detail)`` raises correctly
- ``_parse_http_error()`` extracts status from HTTP:I:D format
- Default error response (JSON, status-appropriate)
- Handler-raised errors caught → dispatched to exception handlers
- Custom exception handler registered via ``add_exception_handler()``
- Non-HTTP errors fall back to 500
- 404 route-not-found passes through error dispatch
- Middleware errors are caught and dispatched
"""

from std.collections import List, Dict

from nova.http import Response

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.testing.client import TestClient, body_text, body_json, body_lines
from nova.http.exception import (
    http_exception, ExceptionHandler, HTTPErrorInfo,
    _parse_http_error, _default_error_response, _parse_int, _status_label,
)
from nova.http import HeaderMap
from nova.http.responses import text, json
from nova.middlewares.cors import CORSMiddleware


# ═══════════════════════════════════════════════════════════════════
#  Test helpers
# ═══════════════════════════════════════════════════════════════════


def _json_field(body: String, key: String) -> String:
    """Extract ``"key":value`` from a JSON body string.

    Returns ``""`` when the key is not found.
    """
    var needle = '"' + key + '":'
    var pos = body.find(needle)
    if pos < 0:
        return ""
    var start = pos + needle.byte_length()
    var end = start
    while end < body.byte_length():
        var c = Int(body.as_bytes()[end])
        if c == ord(",") or c == ord("}") or c == ord("\n"):
            break
        end += 1
    return String(body[byte=start : end])


def _has_substring(body: String, sub: String) -> Bool:
    return body.find(sub) >= 0


def _body_string(resp: Response) raises -> String:
    var s = ""
    for b in resp.body:
        s += chr(Int(b))
    return s


# ═══════════════════════════════════════════════════════════════════
#  Unit tests — HTTPException / parsing
# ═══════════════════════════════════════════════════════════════════


def test_parse_http_404() raises:
    """``_parse_http_error`` extracts status 404 from HTTP:N:detail."""
    try:
        _ = http_exception(404, "User not found")
    except e:
        var parsed = _parse_http_error(String(e))
        assert_eq(parsed.status_code, 404, "status")
        assert_eq(parsed.detail, "User not found", "detail")


def test_parse_http_422() raises:
    """``_parse_http_error`` handles multi-digit status codes."""
    try:
        _ = http_exception(422, "Invalid email format")
    except e:
        var parsed = _parse_http_error(String(e))
        assert_eq(parsed.status_code, 422, "status")


def test_parse_plain_error_fallback() raises:
    """Non-HTTP errors fall back to status 500."""
    try:
        raise Error("database connection lost")
    except e:
        var parsed = _parse_http_error(String(e))
        assert_eq(parsed.status_code, 500, "status")
        assert_eq(parsed.detail, "database connection lost", "detail")


def test_default_error_response_json() raises:
    """Built-in error response is valid JSON with status + detail."""
    var resp = _default_error_response(400, "Bad request")
    assert_eq(resp.status, 400, "status code")
    var body = _body_string(resp)
    assert_true(_has_substring(body, '"status"'), "has status key")
    assert_true(_has_substring(body, "400"), "has status value")
    assert_true(_has_substring(body, "Bad request"), "has detail")


def test_default_error_response_escape() raises:
    """JSON error response escapes special characters in detail."""
    var resp = _default_error_response(500, 'line1\nline2\t"quoted"')
    var body = _body_string(resp)
    assert_true(_has_substring(body, '\\n'), "newline escaped")
    assert_true(_has_substring(body, '\\t'), "tab escaped")
    assert_true(_has_substring(body, '\\"'), "quote escaped")


# ═══════════════════════════════════════════════════════════════════
#  Integration tests — Nova app with exception handlers
# ═══════════════════════════════════════════════════════════════════


def handler_raises_404(req: NovaRequest) raises -> Response:
    _ = http_exception(404, "Item missing")
    return text("unreachable", 500)  # never reached — satisfies return-at-end


def handler_raises_422(req: NovaRequest) raises -> Response:
    _ = http_exception(422, "Validation: name required")
    return text("unreachable", 500)


def handler_raises_plain(req: NovaRequest) raises -> Response:
    raise Error("boom!")


def handler_ok(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def test_handler_404_default_response() raises:
    """Handler raising http_exception(404) → default JSON 404 response."""
    var app = Nova()
    app.get("/items", handler_raises_404)
    var client = TestClient.from_app(app)
    var resp = client.get("/items")
    assert_eq(resp.status, 404, "status")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "Item missing"), "detail present")
    assert_true(_has_substring(body, "404"), "status in body")


def test_handler_422_default_response() raises:
    """Handler raising http_exception(422) → default JSON 422 response."""
    var app = Nova()
    app.get("/validate", handler_raises_422)
    var client = TestClient.from_app(app)
    var resp = client.get("/validate")
    assert_eq(resp.status, 422, "status")


def test_handler_plain_error_500() raises:
    """Plain ``Error`` → 500 with original message as detail."""
    var app = Nova()
    app.get("/boom", handler_raises_plain)
    var client = TestClient.from_app(app)
    var resp = client.get("/boom")
    assert_eq(resp.status, 500, "status")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "boom!"), "original message")


def test_route_not_found_404() raises:
    """Unmatched route → 404 dispatched through error handler."""
    var app = Nova()
    app.get("/exists", handler_ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/nope")
    assert_eq(resp.status, 404, "status")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "Route not found"), "not found message")


def test_unknown_method_on_known_path_is_405() raises:
    """V2-02 落在客户端真正看到的那条路上：注册过 GET 的路径打 POST → 405 + ``Allow``

    ``Router.dispatch`` 那条路绕过中间件，客户端真正走的是洋葱 —— 而洋葱**不能**
    在分发体里提前 return 405：中间件（CORS 预检最典型）得先看一眼，由它决定
    这个请求是不是根本轮不到路由说话。所以 405 是在管道收尾处生成的，允许列表
    由分发层放进请求自己的 state 袋里带过去。
    """
    var app = Nova()
    app.get("/exists", handler_ok)
    var client = TestClient.from_app(app)

    var resp = client.post("/exists")
    assert_eq(resp.status, 405, "POST on a GET-only route → 405")
    assert_eq(String(resp.headers.get("Allow")), "GET", "Allow reaches the wire")

    var resp_options = client.options("/exists")
    assert_eq(resp_options.status, 405, "OPTIONS on a GET-only route → 405")
    assert_eq(String(resp_options.headers.get("Allow")), "GET", "OPTIONS gets the same Allow")


def test_unknown_path_is_still_404_without_allow() raises:
    """做了 405，不能把「路径不存在」也顺手带上 ``Allow``

    两条未命中现在**客户端可辨**了 —— 这是 V2-02 的目的。反过来说：区分一旦
    失效（比如 trie 重构后 ``allowed_methods`` 恒返回非空），这里会先红，而不是
    等到有人发现「404 怎么开始带 Allow 了」。
    """
    var app = Nova()
    app.get("/exists", handler_ok)
    var client = TestClient.from_app(app)

    var resp = client.get("/nope")
    assert_eq(resp.status, 404, "unknown path → 404")
    assert_eq(String(resp.headers.get("Allow")), "", "404 stays quiet about methods")


def test_405_survives_the_middleware_pipeline() raises:
    """有中间件时，405 由管道收尾生成 —— 中间件仍然看得见这次请求 ``Allow``

    这是「为什么不在 serve 里提前 return」的检验：装了中间件之后，未命中的请求
    照样要穿过整条链，再从核心往回带 Allow。钉住它是因为分支在别处容易只写
    一半 —— 只改了无中间件那条路径的应用，装上中间件就退回 404，而且不报错。
    """
    var app = Nova()
    app.get("/exists", handler_ok)
    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install())
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Origin", "https://example.com")
    var resp = client.post("/exists", headers=headers^)
    assert_eq(resp.status, 405, "with middleware installed → 405, not a bare 404")
    assert_eq(String(resp.headers.get("Allow")), "GET", "Allow survives the chain")
    # 中间件确实在这条响应上跑过： Allow 是中途加的，不是绕过它直接返回的
    assert_eq(String(resp.headers.get("Access-Control-Allow-Origin")), "*",
              "the 405 travelled back out through the pipeline")


def test_custom_404_handler() raises:
    """Registered exception handler overrides default 404 response."""
    def my_404(method: String, path: String, status: Int, detail: String) raises -> Response:
        return json('{"error":"custom-404","path":"' + path + '"}', 404)

    var app = Nova()
    app.add_exception_handler(404, my_404)
    app.get("/items", handler_raises_404)
    var client = TestClient.from_app(app)
    var resp = client.get("/items")
    assert_eq(resp.status, 404, "status")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "custom-404"), "custom handler ran")
    assert_true(_has_substring(body, "/items"), "path in response")


def test_custom_500_handler() raises:
    """Custom 500 handler receives plain errors."""
    def my_500(method: String, path: String, status: Int, detail: String) raises -> Response:
        return json('{"error":"internal","hint":"' + detail + '"}', 500)

    var app = Nova()
    app.add_exception_handler(500, my_500)
    app.get("/crash", handler_raises_plain)
    var client = TestClient.from_app(app)
    var resp = client.get("/crash")
    assert_eq(resp.status, 500, "status")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "internal"), "custom handler")
    assert_true(_has_substring(body, "boom!"), "original detail")


def test_multiple_exception_handlers() raises:
    """Different status codes dispatch to different handlers."""
    def h404(method: String, path: String, status: Int, detail: String) raises -> Response:
        return json('{"code":404}', 404)

    def h422(method: String, path: String, status: Int, detail: String) raises -> Response:
        return json('{"code":422}', 422)

    var app = Nova()
    app.add_exception_handler(404, h404)
    app.add_exception_handler(422, h422)
    app.get("/nope", handler_raises_404)
    app.get("/bad", handler_raises_422)
    var client = TestClient.from_app(app)

    var r1 = client.get("/nope")
    assert_eq(r1.status, 404)
    assert_true(_has_substring(_body_string(r1), '"code":404'))

    var r2 = client.get("/bad")
    assert_eq(r2.status, 422)
    assert_true(_has_substring(_body_string(r2), '"code":422'))


def test_handler_with_no_exception_unchanged() raises:
    """Normal (non-raising) handlers still work correctly."""
    var app = Nova()
    app.get("/ok", handler_ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/ok")
    assert_eq(resp.status, 200, "status")
    assert_eq(body_text(resp), "ok", "body")


# ═══════════════════════════════════════════════════════════════════
#  Middleware exception handling
# ═══════════════════════════════════════════════════════════════════


def test_middleware_error_caught() raises:
    """Errors raised in middleware are caught and dispatched (500)."""
    from nova.middlewares.pipeline import MiddlewareHandler, Pipeline

    def err_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
        raise Error("middleware failure")

    var app = Nova()
    app.add_middleware(MiddlewareHandler(err_mw))
    app.get("/any", handler_ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/any")
    assert_eq(resp.status, 500, "mw error → 500")
    var body = _body_string(resp)
    assert_true(_has_substring(body, "middleware failure"), "mw detail")


def test_middleware_error_custom_handler() raises:
    """Middleware errors dispatch to registered handler (not just default)."""
    from nova.middlewares.pipeline import MiddlewareHandler, Pipeline

    def err_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
        raise Error("mw failure")

    def my_500(method: String, path: String, status: Int, detail: String) raises -> Response:
        return json('{"mw_error":"' + detail + '"}', 500)

    var app = Nova()
    app.add_exception_handler(500, my_500)
    app.add_middleware(MiddlewareHandler(err_mw))
    app.get("/any", handler_ok)
    var client = TestClient.from_app(app)
    var resp = client.get("/any")
    assert_eq(resp.status, 500)
    var body = _body_string(resp)
    assert_true(_has_substring(body, "mw_error"), "custom mw handler")


# ═══════════════════════════════════════════════════════════════════
#  Assertion helpers
# ═══════════════════════════════════════════════════════════════════


def assert_eq(v1: Int, v2: Int, msg: String = "") raises:
    if v1 != v2:
        raise Error(
            "FAIL: expected " + String(v1) + " got " + String(v2) + " — " + msg
        )


def assert_eq(v1: String, v2: String, msg: String = "") raises:
    if v1 != v2:
        raise Error(
            "FAIL: expected '" + v1 + "' got '" + v2 + "' — " + msg
        )


def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ═══════════════════════════════════════════════════════════════════
#  Runner
# ═══════════════════════════════════════════════════════════════════


def test_parse_int_edges() raises:
    """The status parser accepts digit strings only: empty and
    non-digit input raise so the caller can fall back to 500."""
    assert_eq(_parse_int("404"), 404, "plain digits")
    assert_eq(_parse_int("007"), 7, "leading zeros still parse")
    var caught_empty = False
    try:
        _ = _parse_int("")
    except e:
        caught_empty = True
        assert_true(
            String(e) == "empty digit string",
            "the empty message is verbatim: " + String(e),
        )
    if not caught_empty:
        raise Error("FAIL: an empty digit string must raise")
    var caught_junk = False
    try:
        _ = _parse_int("4a2")
    except e:
        caught_junk = True
        assert_true(
            String(e) == "non-digit character in status",
            "the junk message is verbatim: " + String(e),
        )
    if not caught_junk:
        raise Error("FAIL: a non-digit character must raise")


def test_status_labels_cover_the_table() raises:
    """Every wired status has its human-readable label; unknown ones
    get the empty string (the response carries the code itself)."""
    assert_eq(_status_label(400), "Bad Request", "400")
    assert_eq(_status_label(401), "Unauthorized", "401")
    assert_eq(_status_label(403), "Forbidden", "403")
    assert_eq(_status_label(404), "Not Found", "404")
    assert_eq(_status_label(405), "Method Not Allowed", "405")
    assert_eq(_status_label(409), "Conflict", "409")
    assert_eq(_status_label(422), "Unprocessable Entity", "422")
    assert_eq(_status_label(429), "Too Many Requests", "429")
    assert_eq(_status_label(500), "Internal Server Error", "500")
    assert_eq(_status_label(599), "Internal Server Error", "all 5xx share the label")
    assert_eq(_status_label(418), "", "an unwired status has no label")


def test_unknown_status_survives_the_round_trip() raises:
    """A status outside the label table still reaches the client as
    itself — the code is the contract, the label is decoration."""
    try:
        _ = http_exception(418, "short and stout")
    except e:
        var parsed = _parse_http_error(String(e))
        assert_eq(parsed.status_code, 418, "status")
        assert_eq(parsed.detail, "short and stout", "detail")


def main() raises:
    var total = 0
    var passed = 0
    var failures = List[String]()

    var tests = List[String]()
    tests.append("test_parse_http_404")
    tests.append("test_parse_http_422")
    tests.append("test_parse_plain_error_fallback")
    tests.append("test_default_error_response_json")
    tests.append("test_default_error_response_escape")
    tests.append("test_handler_404_default_response")
    tests.append("test_handler_422_default_response")
    tests.append("test_handler_plain_error_500")
    tests.append("test_route_not_found_404")
    tests.append("test_unknown_method_on_known_path_is_405")
    tests.append("test_unknown_path_is_still_404_without_allow")
    tests.append("test_405_survives_the_middleware_pipeline")
    tests.append("test_custom_404_handler")
    tests.append("test_custom_500_handler")
    tests.append("test_multiple_exception_handlers")
    tests.append("test_handler_with_no_exception_unchanged")
    tests.append("test_middleware_error_caught")
    tests.append("test_middleware_error_custom_handler")
    tests.append("test_parse_int_edges")
    tests.append("test_status_labels_cover_the_table")
    tests.append("test_unknown_status_survives_the_round_trip")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_parse_http_404":
                test_parse_http_404()
            elif name == "test_parse_http_422":
                test_parse_http_422()
            elif name == "test_parse_plain_error_fallback":
                test_parse_plain_error_fallback()
            elif name == "test_default_error_response_json":
                test_default_error_response_json()
            elif name == "test_default_error_response_escape":
                test_default_error_response_escape()
            elif name == "test_handler_404_default_response":
                test_handler_404_default_response()
            elif name == "test_handler_422_default_response":
                test_handler_422_default_response()
            elif name == "test_handler_plain_error_500":
                test_handler_plain_error_500()
            elif name == "test_route_not_found_404":
                test_route_not_found_404()
            elif name == "test_unknown_method_on_known_path_is_405":
                test_unknown_method_on_known_path_is_405()
            elif name == "test_unknown_path_is_still_404_without_allow":
                test_unknown_path_is_still_404_without_allow()
            elif name == "test_405_survives_the_middleware_pipeline":
                test_405_survives_the_middleware_pipeline()
            elif name == "test_custom_404_handler":
                test_custom_404_handler()
            elif name == "test_custom_500_handler":
                test_custom_500_handler()
            elif name == "test_multiple_exception_handlers":
                test_multiple_exception_handlers()
            elif name == "test_handler_with_no_exception_unchanged":
                test_handler_with_no_exception_unchanged()
            elif name == "test_middleware_error_caught":
                test_middleware_error_caught()
            elif name == "test_middleware_error_custom_handler":
                test_middleware_error_custom_handler()
            elif name == "test_parse_int_edges":
                test_parse_int_edges()
            elif name == "test_status_labels_cover_the_table":
                test_status_labels_cover_the_table()
            elif name == "test_unknown_status_survives_the_round_trip":
                test_unknown_status_survives_the_round_trip()
            passed += 1
            print("  PASS " + name)
        except e:
            failures.append(name + ": " + String(e))
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if len(failures) > 0:
        raise Error("Some tests FAILED")
