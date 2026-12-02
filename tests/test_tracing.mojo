"""Tests for OpenTelemetry-style distributed tracing (nova.observability.trace).

Covers:
- W3C traceparent parsing (valid / malformed / all-zero / unknown version)
- traceparent building
- Nested span tree + parent context restore + status/duration export
- Standalone root span (no middleware) when no context is active
- trace_reset clearing
- TraceMiddleware via TestClient: root span creation, response
  traceparent injection, inbound propagation (parent join), exclude path
"""

from std.collections import List, Dict

from nova.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler
from nova.http.responses import text
from nova.testing.client import TestClient, body_text
from nova.observability import (
    TraceContext,
    TraceMiddleware,
)
from nova.observability.trace import (
    trace_parse_traceparent,
    trace_build_traceparent,
    trace_span_start,
    trace_span_end,
    trace_export_ndjson,
    trace_reset,
)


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


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) >= 0


# ═══════════════════════════════════════════════════════════════════
#  traceparent building / parsing
# ═══════════════════════════════════════════════════════════════════


def test_build_traceparent() raises:
    var tp = trace_build_traceparent(
        "0123456789abcdef0123456789abcdef", "0123456789abcdef"
    )
    assert_equal(tp, "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01")

    var tp_ns = trace_build_traceparent(
        "0123456789abcdef0123456789abcdef", "0123456789abcdef", sampled=False
    )
    assert_equal(tp_ns, "00-0123456789abcdef0123456789abcdef-0123456789abcdef-00")


def test_parse_valid() raises:
    var parsed = trace_parse_traceparent(
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01"
    )
    if not parsed:
        raise Error("valid traceparent should parse")
    var ctx = parsed.value().copy()
    assert_equal(ctx.trace_id, "0123456789abcdef0123456789abcdef")
    assert_equal(ctx.span_id, "fedcba9876543210")
    assert_true(ctx.sampled, "sampled flag should be true")

    var parsed2 = trace_parse_traceparent(
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-00"
    )
    if not parsed2:
        raise Error("valid traceparent (unsampled) should parse")
    assert_true(not parsed2.value().sampled, "flags 00 should be unsampled")


def test_parse_invalid() raises:
    # Empty.
    if trace_parse_traceparent(""):
        raise Error("empty header should be None")
    # Wrong number of segments.
    if trace_parse_traceparent("00-abc"):
        raise Error("truncated header should be None")
    if trace_parse_traceparent("00-a-b-c-d"):
        raise Error("too many segments should be None")
    # Bad hex.
    if trace_parse_traceparent("00-zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz-fedcba9876543210-01"):
        raise Error("non-hex trace id should be None")
    if trace_parse_traceparent("00-0123456789abcdef0123456789abcdef-gggggggggggggggg-01"):
        raise Error("non-hex span id should be None")
    # All-zero ids.
    if trace_parse_traceparent("00-00000000000000000000000000000000-fedcba9876543210-01"):
        raise Error("all-zero trace id should be None")
    if trace_parse_traceparent("00-0123456789abcdef0123456789abcdef-0000000000000000-01"):
        raise Error("all-zero span id should be None")
    # Unknown version.
    if trace_parse_traceparent("01-0123456789abcdef0123456789abcdef-fedcba9876543210-01"):
        raise Error("unknown version should be None")
    # Wrong id lengths.
    if trace_parse_traceparent("00-0123456789abcdef-fedcba9876543210-01"):
        raise Error("short trace id should be None")


# ═══════════════════════════════════════════════════════════════════
#  Span lifecycle (no middleware — raw API)
# ═══════════════════════════════════════════════════════════════════


def test_span_tree_and_context() raises:
    trace_reset()
    var root = trace_span_start("root")
    var child = trace_span_start("child", {"k": "v"})
    var grand = trace_span_start("grand")
    trace_span_end(grand, "error")

    # After grand ends, context must be back on child — a new span is its sibling.
    var sibling = trace_span_start("sibling")
    trace_span_end(sibling)

    trace_span_end(child)
    trace_span_end(root)

    var ndjson = trace_export_ndjson()
    # Span records serialize as {traceId, spanId, parentSpanId, name, ...}.
    # Sibling's parent is child (context restored), not grand.
    assert_true(_contains(ndjson, '"parentSpanId":"' + child + '","name":"sibling"'),
        "sibling should be a child of child (context restored)")
    # Grand's parent is child.
    assert_true(_contains(ndjson, '"parentSpanId":"' + child + '","name":"grand"'),
        "grand should be a child of child")
    # Root has no parent.
    assert_true(_contains(ndjson, '"parentSpanId":"","name":"root"'),
        "root should have empty parent")
    # Error status propagates.
    assert_true(_contains(ndjson, '"name":"grand"') and _contains(ndjson, '"status":"error"'),
        "grand span should be marked error")
    # Attributes are exported.
    assert_true(_contains(ndjson, '"attrs":{"k":"v"}'),
        "child attrs should be exported")


def test_span_duration_closed() raises:
    trace_reset()
    var sid = trace_span_start("fast")
    trace_span_end(sid)
    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"durationMs":') and not _contains(ndjson, '"durationMs":null'),
        "closed span should have a numeric durationMs")


def test_standalone_root_span() raises:
    trace_reset()
    # No middleware / no active context → a fresh trace root is created.
    var sid = trace_span_start("standalone")
    trace_span_end(sid)
    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"parentSpanId":"","name":"standalone"'),
        "standalone span should be a root")


def test_span_end_unknown_id_is_noop() raises:
    trace_reset()
    var sid = trace_span_start("keep")
    trace_span_end("0000000000000000")  # unknown id — must not crash
    trace_span_end(sid)
    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"name":"keep"'), "span should still exist")


def test_trace_reset() raises:
    trace_reset()
    var sid = trace_span_start("x")
    trace_span_end(sid)
    var before = trace_export_ndjson()
    assert_true(before != "", "should have a span before reset")
    trace_reset()
    var after = trace_export_ndjson()
    assert_true(after == "", "reset should clear all spans")


# ═══════════════════════════════════════════════════════════════════
#  TraceMiddleware integration (via TestClient)
# ═══════════════════════════════════════════════════════════════════


def h_ping(req: NovaRequest) raises -> Response:
    return text("pong")


def test_middleware_root_span() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(service_name="payments")
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_status(resp, 200)
    assert_equal(body_text(resp), "pong")

    # Response carries a valid traceparent.
    var tp = resp.headers.get("traceparent")
    assert_true(tp != "", "response should inject a traceparent header")
    var parsed = trace_parse_traceparent(tp)
    if not parsed:
        raise Error("response traceparent should be valid")
    var pctx = parsed.value().copy()
    if pctx.trace_id == "" or pctx.span_id == "":
        raise Error("response traceparent ids should be non-empty")

    # The root span was recorded with method/url/service attrs.
    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"name":"HTTP GET /ping"'),
        "root span should be named after the request")
    assert_true(_contains(ndjson, '"attrs":{"http.method":"GET","http.url":"/ping","service.name":"payments"}'),
        "root span should carry http/service attrs")


def test_middleware_inbound_propagation() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(service_name="nova")
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set(
        "traceparent",
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01",
    )
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)

    # Root span joins the inbound trace: same trace id, parent = inbound span.
    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"traceId":"0123456789abcdef0123456789abcdef"'),
        "root span should reuse the inbound trace id")
    assert_true(_contains(ndjson, '"parentSpanId":"fedcba9876543210"'),
        "root span should be a child of the inbound span")

    # Response traceparent reuses the same trace id (span id differs).
    var tp = resp.headers.get("traceparent")
    assert_true(_contains(tp, "00-0123456789abcdef0123456789abcdef-"),
        "response traceparent should continue the inbound trace")


def test_middleware_invalid_inbound_is_ignored() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware()
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var h = HeaderMap()
    h.set("traceparent", "not-a-traceparent")
    var resp = client.get("/ping", headers=h^)
    assert_status(resp, 200)

    var ndjson = trace_export_ndjson()
    # A fresh trace is used; the root span has no parent.
    assert_true(_contains(ndjson, '"parentSpanId":"","name":"HTTP GET /ping"'),
        "invalid inbound header should start a fresh root span")


def test_middleware_exclude_path() raises:
    trace_reset()
    var app = Nova()
    var tm = TraceMiddleware(exclude_path="/ping")
    app.add_middleware(tm.install())
    app.get("/ping", h_ping)

    var client = TestClient.from_app(app)
    var resp = client.get("/ping")
    assert_status(resp, 200)

    var tp = resp.headers.get("traceparent")
    assert_true(tp == "", "excluded path should not inject traceparent")
    var ndjson = trace_export_ndjson()
    assert_true(ndjson == "", "excluded path should not record a span")


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def main() raises:
    var tests = List[String]()
    tests.append("test_build_traceparent")
    tests.append("test_parse_valid")
    tests.append("test_parse_invalid")
    tests.append("test_span_tree_and_context")
    tests.append("test_span_duration_closed")
    tests.append("test_standalone_root_span")
    tests.append("test_span_end_unknown_id_is_noop")
    tests.append("test_trace_reset")
    tests.append("test_middleware_root_span")
    tests.append("test_middleware_inbound_propagation")
    tests.append("test_middleware_invalid_inbound_is_ignored")
    tests.append("test_middleware_exclude_path")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_build_traceparent":
                test_build_traceparent()
            elif name == "test_parse_valid":
                test_parse_valid()
            elif name == "test_parse_invalid":
                test_parse_invalid()
            elif name == "test_span_tree_and_context":
                test_span_tree_and_context()
            elif name == "test_span_duration_closed":
                test_span_duration_closed()
            elif name == "test_standalone_root_span":
                test_standalone_root_span()
            elif name == "test_span_end_unknown_id_is_noop":
                test_span_end_unknown_id_is_noop()
            elif name == "test_trace_reset":
                test_trace_reset()
            elif name == "test_middleware_root_span":
                test_middleware_root_span()
            elif name == "test_middleware_inbound_propagation":
                test_middleware_inbound_propagation()
            elif name == "test_middleware_invalid_inbound_is_ignored":
                test_middleware_invalid_inbound_is_ignored()
            elif name == "test_middleware_exclude_path":
                test_middleware_exclude_path()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
