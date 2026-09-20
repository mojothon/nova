"""Unit tests for global exception handling (nova.core.exception).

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
from nova.core.exception import (
    http_exception, ExceptionHandler, HTTPErrorInfo,
    _parse_http_error, _default_error_response,
)
from nova.http.responses import text, json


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


def test_unknown_method_on_known_path_is_404() raises:
    """V2-02 在洋葱路径上的钉子：注册过 GET 的路径打 POST → 404，仍无 ``Allow``。

    ``test_route_not_found_404`` 钉的是「路径不存在」那一半；这条钉另一半 ——
    路径存在而方法没注册时，**客户端看到的也是同一个 404**（形状一致，只是
    method / url 不同）。翻成 405 时要改的是这里 + README 第 11 条 +
    ``docs/plans/roadmap-v2.md`` 的 V2-02。
    """
    var app = Nova()
    app.get("/exists", handler_ok)
    var client = TestClient.from_app(app)

    var resp = client.post("/exists")
    assert_eq(resp.status, 404, "POST on a GET-only route → 404 today")
    assert_true(String(resp.headers.get("Allow")) == "",
                "V2-02: no Allow header on the wire today")

    var resp_options = client.options("/exists")
    assert_eq(resp_options.status, 404, "OPTIONS on a GET-only route → 404 today")
    assert_true(String(resp_options.headers.get("Allow")) == "",
                "V2-02: OPTIONS gets no Allow today")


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
    from nova.core.middleware import MiddlewareHandler, Pipeline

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
    from nova.core.middleware import MiddlewareHandler, Pipeline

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
    tests.append("test_unknown_method_on_known_path_is_404")
    tests.append("test_custom_404_handler")
    tests.append("test_custom_500_handler")
    tests.append("test_multiple_exception_handlers")
    tests.append("test_handler_with_no_exception_unchanged")
    tests.append("test_middleware_error_caught")
    tests.append("test_middleware_error_custom_handler")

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
            elif name == "test_unknown_method_on_known_path_is_404":
                test_unknown_method_on_known_path_is_404()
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
            passed += 1
            print("  PASS " + name)
        except e:
            failures.append(name + ": " + String(e))
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if len(failures) > 0:
        raise Error("Some tests FAILED")
