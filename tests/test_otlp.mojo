"""Tests for the OTLP/HTTP exporter (nova.observability.otlp).

Covers:
- build_payload: OTLP/HTTP+JSON structure (base64 ids, string nanos,
  kind=2, status code, attributes, parent omission)
- Error spans export as status.code=2
- Empty store produces an empty spans array
- export against an in-process mock collector: HTTP 200 clears the
  store, the recorded request has the right path/content-type/body
- Connection failure keeps the store (retryable) and returns "0: ..."
- export_async exports in the background and clears the store on 2xx
- Empty store export returns "(no spans)" without sending
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.observability import OtlpExporter
from nova.observability.trace import (
    trace_reset,
    trace_span_start,
    trace_span_end,
    trace_export_ndjson,
)
from nova.observability.otlp import _sdk_version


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


def _contains(haystack: String, needle: String) -> Bool:
    return haystack.find(needle) >= 0


# ═══════════════════════════════════════════════════════════════════
#  Mock collector (in-process HTTP server via Python exec)
# ═══════════════════════════════════════════════════════════════════


def _mock_code() -> String:
    return String(
        """
import http.server
import threading

_REQUESTS = []


class _Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(length).decode("utf-8")
        _REQUESTS.append(
            {
                "path": self.path,
                "content_type": self.headers.get("Content-Type", ""),
                "body": body,
            }
        )
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"partialSuccess":{}}')

    def log_message(self, *args):
        pass


def start_mock():
    srv = http.server.HTTPServer(("127.0.0.1", 0), _Handler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv.server_address[1], srv, _REQUESTS


def stop_mock(srv):
    srv.shutdown()
    srv.server_close()
"""
    )


def _mock_ns() raises -> PythonObject:
    var ns = Python.dict()
    _ = Python.evaluate("lambda c, n: exec(c, n)")(
        PythonObject(_mock_code()), ns
    )
    return ns


def _py_get(obj: PythonObject, path: String) raises -> PythonObject:
    """``obj[path]`` on a Python object (string key)."""
    return Python.evaluate("lambda o, k: o[k]")(obj, PythonObject(path))


def _py_idx(obj: PythonObject, i: Int) raises -> PythonObject:
    """``obj[i]`` on a Python object (integer index)."""
    return Python.evaluate("lambda o, i: o[i]")(obj, Python.int(i))


def _py_len(obj: PythonObject) raises -> Int:
    return Int(py=Python.int(Python.evaluate("lambda o: len(o)")(obj)))


# ═══════════════════════════════════════════════════════════════════
#  build_payload structure
# ═══════════════════════════════════════════════════════════════════


def test_payload_structure() raises:
    trace_reset()
    var root = trace_span_start("root", {"k": "v"})
    var child = trace_span_start("child")
    trace_span_end(child)
    trace_span_end(root)

    var exp = OtlpExporter(service_name="payments")
    var payload = exp.build_payload()
    var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
        PythonObject(payload)
    )

    # Resource spans → one resource + one scope.
    var rs = _py_get(parsed, "resourceSpans")
    assert_true(_py_len(rs) == 1, "one resourceSpans entry")
    var resource = _py_get(_py_idx(rs, 0), "resource")
    var res_attrs = _py_get(resource, "attributes")
    var res_json = String(
        Python.evaluate("lambda a: __import__('json').dumps(a, separators=(',', ':'))")(
            res_attrs
        )
    )
    assert_true(_contains(res_json, '"key":"service.name"'), "service.name attr present")
    assert_true(_contains(res_json, '"stringValue":"payments"'),
        "service.name = payments")
    assert_true(_contains(res_json, '"key":"telemetry.sdk.language"'), "sdk language attr")
    assert_true(_contains(res_json, '"key":"telemetry.sdk.version"'), "sdk version attr")
    assert_true(_contains(res_json, '"stringValue":"' + _sdk_version() + '"'),
        "sdk version reads VERSION file")

    var spans = _py_get(_py_idx(_py_get(_py_idx(rs, 0), "scopeSpans"), 0), "spans")
    assert_true(_py_len(spans) == 2, "two spans recorded")

    # Span 0 = root: base64 ids decodable to hex, string nanos, kind=2, ok.
    var s0 = _py_idx(spans, 0)
    var tid = String(_py_get(s0, "traceId"))
    var sid = String(_py_get(s0, "spanId"))
    var tid_hex = String(
        Python.evaluate("lambda b: __import__('base64').b64decode(b).hex()")(
            PythonObject(tid)
        )
    )
    var sid_hex = String(
        Python.evaluate("lambda b: __import__('base64').b64decode(b).hex()")(
            PythonObject(sid)
        )
    )
    assert_true(tid_hex.byte_length() == 32, "traceId base64 -> 32 hex chars")
    assert_true(sid_hex.byte_length() == 16, "spanId base64 -> 16 hex chars")

    var start = String(_py_get(s0, "startTimeUnixNano"))
    var end = String(_py_get(s0, "endTimeUnixNano"))
    assert_true(start != "" and end != "", "nanos are non-empty strings")
    var kind = Int(py=Python.int(_py_get(s0, "kind")))
    assert_true(kind == 2, "span kind = 2 (SERVER)")
    var status = Int(py=Python.int(_py_get(_py_get(s0, "status"), "code")))
    assert_true(status == 1, "ok span status.code = 1")
    assert_true(_contains(payload, '"name":"root"'), "root span name in payload")

    # Attributes: child's attrs are empty (root has k=v in this store).
    var attr_json = String(
        Python.evaluate("lambda a: __import__('json').dumps(a, separators=(',', ':'))")(
            _py_get(s0, "attributes")
        )
    )
    assert_true(_contains(attr_json, '"key":"k"'), "root attrs include k")


def test_payload_error_status() raises:
    trace_reset()
    var sid = trace_span_start("failing")
    trace_span_end(sid, "error")
    var exp = OtlpExporter()
    var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
        PythonObject(exp.build_payload())
    )
    var spans = _py_idx(_py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0)
    var s0 = _py_idx(_py_get(spans, "spans"), 0)
    var code = Int(py=Python.int(_py_get(_py_get(s0, "status"), "code")))
    assert_true(code == 2, "error span status.code = 2")


def test_payload_empty() raises:
    trace_reset()
    var exp = OtlpExporter()
    var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
        PythonObject(exp.build_payload())
    )
    var spans = _py_idx(_py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0)
    var lst = _py_get(spans, "spans")
    assert_true(_py_len(lst) == 0, "empty store -> empty spans array")


def test_payload_parent_omitted() raises:
    trace_reset()
    var root = trace_span_start("root")
    trace_span_end(root)
    var exp = OtlpExporter()
    var payload = exp.build_payload()
    var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
        PythonObject(payload)
    )
    var spans = _py_idx(_py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0)
    var s0 = _py_idx(_py_get(spans, "spans"), 0)
    var has_parent = Python.evaluate("lambda s: int('parentSpanId' in s)")(s0)
    assert_true(Int(py=Python.int(has_parent)) == 0, "root span omits parentSpanId")


# ═══════════════════════════════════════════════════════════════════
#  export against a mock collector
# ═══════════════════════════════════════════════════════════════════


def test_export_mock_200() raises:
    trace_reset()
    var sid = trace_span_start("http-handler")
    trace_span_end(sid)

    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock']()")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)
    var requests = _py_idx(started, 2)

    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        var exp = OtlpExporter(endpoint=endpoint, service_name="nova")
        var result = exp.export()
        assert_true(_contains(result, "200:"), "export reports HTTP 200, got: " + result)

        # Store cleared after a successful export.
        var remaining = trace_export_ndjson()
        assert_true(remaining == "", "store cleared after 2xx export")

        # The collector received one OTLP request.
        assert_true(_py_len(requests) == 1, "collector received one POST")
        var req0 = _py_idx(requests, 0)
        var path = String(_py_get(req0, "path"))
        assert_true(path == "/v1/traces", "posted to /v1/traces, got: " + path)
        var ct = String(_py_get(req0, "content_type"))
        assert_true(ct == "application/json", "Content-Type is application/json")

        var body = String(_py_get(req0, "body"))
        var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
            PythonObject(body)
        )
        var spans = _py_idx(_py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0)
        var lst = _py_get(spans, "spans")
        assert_true(_py_len(lst) == 1, "mock collector got 1 span")
        var s0 = _py_idx(lst, 0)
        var name = String(_py_get(s0, "name"))
        assert_true(name == "http-handler", "span name preserved on the wire")
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_export_conn_failure_keeps_store() raises:
    trace_reset()
    var sid = trace_span_start("retryable")
    trace_span_end(sid)

    # 127.0.0.1:1 is not listening -> connection refused (status 0).
    var exp = OtlpExporter(endpoint="http://127.0.0.1:1/v1/traces", timeout_s=1.0)
    var result = exp.export()
    assert_true(_contains(result, "0:"), "connection failure reports status 0, got: " + result)

    var ndjson = trace_export_ndjson()
    assert_true(_contains(ndjson, '"name":"retryable"'),
        "spans kept after failed export (retryable)")


def test_export_async() raises:
    trace_reset()
    var sid = trace_span_start("background")
    trace_span_end(sid)

    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock']()")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)
    var requests = _py_idx(started, 2)

    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        var exp = OtlpExporter(endpoint=endpoint, service_name="nova")
        exp.export_async()
        var tm = Python.import_module("time")
        tm.sleep(1.0)

        assert_true(_py_len(requests) == 1, "background thread delivered the POST")
        var req0 = _py_idx(requests, 0)
        var body = String(_py_get(req0, "body"))
        assert_true(_contains(body, '"name":"background"'),
            "background payload contains the span")
        var remaining = trace_export_ndjson()
        assert_true(remaining == "", "store cleared by background export")
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_export_empty_no_send() raises:
    trace_reset()
    var exp = OtlpExporter()
    var result = exp.export()
    assert_equal(result, "(no spans)", "empty store -> (no spans)")


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def main() raises:
    var tests = List[String]()
    tests.append("test_payload_structure")
    tests.append("test_payload_error_status")
    tests.append("test_payload_empty")
    tests.append("test_payload_parent_omitted")
    tests.append("test_export_mock_200")
    tests.append("test_export_conn_failure_keeps_store")
    tests.append("test_export_async")
    tests.append("test_export_empty_no_send")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_payload_structure":
                test_payload_structure()
            elif name == "test_payload_error_status":
                test_payload_error_status()
            elif name == "test_payload_empty":
                test_payload_empty()
            elif name == "test_payload_parent_omitted":
                test_payload_parent_omitted()
            elif name == "test_export_mock_200":
                test_export_mock_200()
            elif name == "test_export_conn_failure_keeps_store":
                test_export_conn_failure_keeps_store()
            elif name == "test_export_async":
                test_export_async()
            elif name == "test_export_empty_no_send":
                test_export_empty_no_send()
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
