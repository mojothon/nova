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
from nova.observability.otlp import _env_or, _sdk_version, otlp_export_now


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
import time

_REQUESTS = []
# [status]: configurable so tests can pin the 2xx success window's upper
# boundary (299 must drain the store exactly like 200 does).
_STATUS = [200]
# [first request, every request after it]: a collector that has to work
# through two overlapping exports may answer them in any order, and the
# interesting one is "the export that started earlier finishes later".
# Holding the first request longer than the second forces exactly that,
# deterministically.  Both are 0.0 for every other test.
_DELAYS = [0.0, 0.0]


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
        time.sleep(_DELAYS[0] if len(_REQUESTS) == 1 else _DELAYS[1])
        self.send_response(_STATUS[0])
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(b'{"partialSuccess":{}}')

    def log_message(self, *args):
        pass


def start_mock(first_delay=0.0, rest_delay=0.0, status=200):
    # ThreadingHTTPServer, not HTTPServer: two overlapping exports must
    # be able to sit in the collector at the same time — with a serial
    # server the second export only starts once the first has been
    # answered, which is exactly the interleaving the drain test needs
    # to rule out.
    _DELAYS[0] = first_delay
    _DELAYS[1] = rest_delay
    _STATUS[0] = status
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    srv.daemon_threads = True
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv.server_address[1], srv, _REQUESTS


def start_mock_held_first():
    return start_mock(1.2, 0.2)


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


def _is_none(obj: PythonObject) raises -> Bool:
    return (
        Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(obj)))
        == 1
    )


def _pending_ids(pending: PythonObject) raises -> PythonObject:
    """The drain markers in *pending*, whether it holds one id or a list."""
    return Python.evaluate("lambda o: o if isinstance(o, list) else [o]")(
        pending
    )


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
        Python.evaluate(
            "lambda a: __import__('json').dumps(a, separators=(',', ':'))"
        )(res_attrs)
    )
    assert_true(
        _contains(res_json, '"key":"service.name"'), "service.name attr present"
    )
    assert_true(
        _contains(res_json, '"stringValue":"payments"'),
        "service.name = payments",
    )
    assert_true(
        _contains(res_json, '"key":"telemetry.sdk.language"'),
        "sdk language attr",
    )
    assert_true(
        _contains(res_json, '"key":"telemetry.sdk.version"'), "sdk version attr"
    )
    assert_true(
        _contains(res_json, '"stringValue":"' + _sdk_version() + '"'),
        "sdk version reads VERSION file",
    )

    var spans = _py_get(
        _py_idx(_py_get(_py_idx(rs, 0), "scopeSpans"), 0), "spans"
    )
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
    assert_true(
        _contains(payload, '"name":"root"'), "root span name in payload"
    )

    # Attributes: child's attrs are empty (root has k=v in this store).
    var attr_json = String(
        Python.evaluate(
            "lambda a: __import__('json').dumps(a, separators=(',', ':'))"
        )(_py_get(s0, "attributes"))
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
    var spans = _py_idx(
        _py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0
    )
    var s0 = _py_idx(_py_get(spans, "spans"), 0)
    var code = Int(py=Python.int(_py_get(_py_get(s0, "status"), "code")))
    assert_true(code == 2, "error span status.code = 2")


def test_payload_empty() raises:
    trace_reset()
    var exp = OtlpExporter()
    var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
        PythonObject(exp.build_payload())
    )
    var spans = _py_idx(
        _py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0
    )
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
    var spans = _py_idx(
        _py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"), 0
    )
    var s0 = _py_idx(_py_get(spans, "spans"), 0)
    var has_parent = Python.evaluate("lambda s: int('parentSpanId' in s)")(s0)
    assert_true(
        Int(py=Python.int(has_parent)) == 0, "root span omits parentSpanId"
    )


# ═══════════════════════════════════════════════════════════════════
#  export against a mock collector
# ═══════════════════════════════════════════════════════════════════


def test_env_config_layer() raises:
    """_env_or fallback, the VERSION mirror, and otlp_export_now's wiring.

    ``_env_or`` is the module's only env reader and nothing called it.
    ``_sdk_version`` was only ever compared against ITSELF (the payload
    test asserted ``_sdk_version()`` appears in a body built from
    ``_sdk_version()``), so a hard-coded fallback — or a version with
    the VERSION file's trailing newline still attached — stayed
    invisible.  ``otlp_export_now``, the documented one-liner, had no
    test at all: nothing proved the env endpoint is the one POSTed to.
    """
    var set_env = Python.evaluate(
        "lambda k, v: __import__('os').environ.__setitem__(k, v)"
    )
    var del_env = Python.evaluate(
        "lambda k: __import__('os').environ.pop(k, None)"
    )
    var py_version = Python.evaluate("lambda p: open(p).read().strip()")

    # 1. _sdk_version mirrors the VERSION file, stripped.
    var want_version = String(py_version(PythonObject("VERSION")))
    assert_equal(_sdk_version(), want_version, "_sdk_version mirrors VERSION")

    # 2. _env_or: unset -> default, set -> value, set-but-empty -> default.
    var key = "NOVA_TEST_OTLP_PROBE"
    _ = del_env(PythonObject(key))
    assert_equal(_env_or(key, "fallback"), "fallback", "unset -> default")
    _ = set_env(PythonObject(key), PythonObject("payments"))
    assert_equal(_env_or(key, "fallback"), "payments", "set -> the value")
    _ = set_env(PythonObject(key), PythonObject(""))
    assert_equal(_env_or(key, "fallback"), "fallback", "empty -> default")
    _ = del_env(PythonObject(key))

    # 3. otlp_export_now with an empty store never touches the network.
    trace_reset()
    assert_equal(otlp_export_now(), "(no spans)", "empty store -> no POST")

    # 4. otlp_export_now honours NOVA_OTLP_ENDPOINT / _SERVICE_NAME /
    #    _TIMEOUT_S: the POST lands on the env host and the service
    #    name from the env reaches the payload.
    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock']()")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)
    var requests = _py_idx(started, 2)
    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        _ = set_env(PythonObject("NOVA_OTLP_ENDPOINT"), PythonObject(endpoint))
        _ = set_env(
            PythonObject("NOVA_OTLP_SERVICE_NAME"), PythonObject("env-svc")
        )
        _ = set_env(PythonObject("NOVA_OTLP_TIMEOUT_S"), PythonObject("3"))
        var sid = trace_span_start("env-span")
        trace_span_end(sid)
        var result = otlp_export_now()
        assert_true(
            _contains(result, "200:"),
            "otlp_export_now must POST to NOVA_OTLP_ENDPOINT, got: " + result,
        )
        assert_true(_py_len(requests) == 1, "collector received the env export")
        var body = String(_py_get(_py_idx(requests, 0), "body"))
        assert_true(
            _contains(body, '"stringValue":"env-svc"'),
            "service.name must come from NOVA_OTLP_SERVICE_NAME",
        )
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)
        _ = del_env(PythonObject("NOVA_OTLP_ENDPOINT"))
        _ = del_env(PythonObject("NOVA_OTLP_SERVICE_NAME"))
        _ = del_env(PythonObject("NOVA_OTLP_TIMEOUT_S"))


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
        assert_true(
            _contains(result, "200:"), "export reports HTTP 200, got: " + result
        )

        # Store cleared after a successful export.
        var remaining = trace_export_ndjson()
        assert_true(remaining == "", "store cleared after 2xx export")

        # The collector received one OTLP request.
        assert_true(_py_len(requests) == 1, "collector received one POST")
        var req0 = _py_idx(requests, 0)
        var path = String(_py_get(req0, "path"))
        assert_true(path == "/v1/traces", "posted to /v1/traces, got: " + path)
        var ct = String(_py_get(req0, "content_type"))
        assert_true(
            ct == "application/json", "Content-Type is application/json"
        )

        var body = String(_py_get(req0, "body"))
        var parsed = Python.evaluate("lambda b: __import__('json').loads(b)")(
            PythonObject(body)
        )
        var spans = _py_idx(
            _py_get(_py_idx(_py_get(parsed, "resourceSpans"), 0), "scopeSpans"),
            0,
        )
        var lst = _py_get(spans, "spans")
        assert_true(_py_len(lst) == 1, "mock collector got 1 span")
        var s0 = _py_idx(lst, 0)
        var name = String(_py_get(s0, "name"))
        assert_true(name == "http-handler", "span name preserved on the wire")
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_export_mock_299() raises:
    """HTTP 299 is still 2xx: the export drains the store.

    The success window is `200 <= status < 300`; a boundary flip on its
    upper end (`< 300` -> `< 299`) answers 299 as a failure — the export
    then reports the status but leaves the spans in the store, so the
    next export re-sends them.  A collector answering 299 must behave
    exactly like one answering 200.
    """
    trace_reset()
    var sid = trace_span_start("http-handler")
    trace_span_end(sid)

    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock'](status=299)")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)

    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        var exp = OtlpExporter(endpoint=endpoint, service_name="nova")
        var result = exp.export()
        assert_true(
            _contains(result, "299:"),
            "export reports the 299 status verbatim, got: " + result,
        )
        var remaining = trace_export_ndjson()
        assert_true(
            remaining == "",
            "a 299 collector is still 2xx: the store drains, got: " + remaining,
        )
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_sdk_version_empty_file() raises:
    """An empty VERSION file falls back to the "1.0.0" constant.

    The `byte_length() > 0` guard rejects a whitespace-only VERSION —
    flipping it to `>= 0` (always true) would ship an empty
    telemetry.sdk.version attribute instead of the fallback.
    """
    var os_mod = Python.import_module("os")
    var tempfile = Python.import_module("tempfile")
    var orig = os_mod.getcwd()
    var tmp = tempfile.mkdtemp()
    try:
        _ = os_mod.chdir(tmp)
        _ = Python.evaluate("lambda d: open(d + '/VERSION', 'w').write('\\n')")(
            tmp
        )
        assert_equal(
            _sdk_version(),
            "1.0.0",
            "an empty VERSION file falls back to 1.0.0",
        )
    finally:
        _ = os_mod.chdir(orig)
        _ = Python.evaluate("lambda d, f: __import__('shutil').rmtree(d)")(
            tmp, PythonObject(None)
        )


def test_export_conn_failure_keeps_store() raises:
    trace_reset()
    var sid = trace_span_start("retryable")
    trace_span_end(sid)

    # 127.0.0.1:1 is not listening -> connection refused (status 0).
    var exp = OtlpExporter(
        endpoint="http://127.0.0.1:1/v1/traces", timeout_s=1.0
    )
    var result = exp.export()
    assert_true(
        _contains(result, "0:"),
        "connection failure reports status 0, got: " + result,
    )

    var ndjson = trace_export_ndjson()
    assert_true(
        _contains(ndjson, '"name":"retryable"'),
        "spans kept after failed export (retryable)",
    )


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

        assert_true(
            _py_len(requests) == 1, "background thread delivered the POST"
        )
        var req0 = _py_idx(requests, 0)
        var body = String(_py_get(req0, "body"))
        assert_true(
            _contains(body, '"name":"background"'),
            "background payload contains the span",
        )
        var remaining = trace_export_ndjson()
        assert_true(remaining == "", "store cleared by background export")
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_export_empty_no_send() raises:
    trace_reset()
    var exp = OtlpExporter()
    var result = exp.export()
    assert_equal(result, "(no spans)", "empty store -> (no spans)")


def test_export_async_empty_no_send() raises:
    """An empty store must not send anything in the background either.

    ``export_async()`` is the fire-and-forget path an app calls on every
    request; with tracing off it was still spawning a thread that POSTed
    an empty (but well-formed) ExportTraceServiceRequest.
    """
    trace_reset()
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
        assert_true(
            _py_len(requests) == 0,
            "empty store -> no background POST, got "
            + String(_py_len(requests)),
        )
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_async_exports_do_not_move_the_drain_backwards() raises:
    """Two overlapping exports must drain to the further of the two.

    Each background export leaves the id of the last span *it* shipped
    for the next store read to drain.  Written into a single slot, the
    last writer wins — and the export that started earlier (with the
    shorter snapshot) can finish later, moving the drain point back and
    leaving spans that were already shipped in the store, so the next
    export ships them again: duplicate spans in the backend.
    """
    trace_reset()
    var s1 = trace_span_start("first")
    trace_span_end(s1)

    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock_held_first']()")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)
    var requests = _py_idx(started, 2)

    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        var exp = OtlpExporter(endpoint=endpoint, service_name="nova")

        # Export #1 sees only `first`.
        exp.export_async()
        var tm = Python.import_module("time")
        tm.sleep(0.2)
        # Export #2 sees both, and — because the collector holds the
        # first request longer — answers first.
        var s2 = trace_span_start("second")
        trace_span_end(s2)
        exp.export_async()
        tm.sleep(2.5)

        assert_true(_py_len(requests) == 2, "both background exports delivered")
        var remaining = trace_export_ndjson()
        assert_true(
            remaining == "",
            "the drain point did not move backwards: '" + remaining + "'",
        )
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


def test_export_drains_up_to_what_it_shipped() raises:
    """A sync export drains its own snapshot; it does not clear the store.

    Draining to the last shipped id instead of clearing is what keeps a
    span recorded *while the POST was in flight* — it is not in the
    snapshot, so clearing would drop it without it ever being exported.
    The background path already works this way; the sync path cleared.
    """
    trace_reset()
    var a = trace_span_start("shipped")
    trace_span_end(a)
    var b = trace_span_start("also-shipped")
    trace_span_end(b)

    # The id of the last span in the store before the export: that is the
    # id the export has to leave behind as its drain point.
    var before = trace_export_ndjson()
    var lines = Python.evaluate("lambda s: s.strip().split(chr(10))")(
        PythonObject(before)
    )
    var last = _py_idx(lines, _py_len(lines) - 1)
    var last_id = String(
        Python.evaluate("lambda s: __import__('json').loads(s)['spanId']")(last)
    )

    var ns = _mock_ns()
    var started = Python.evaluate("lambda n: n['start_mock']()")(ns)
    var port = Int(py=Python.int(_py_idx(started, 0)))
    var srv = _py_idx(started, 1)

    try:
        var endpoint = "http://127.0.0.1:" + String(port) + "/v1/traces"
        var exp = OtlpExporter(endpoint=endpoint, service_name="nova")
        var result = exp.export()
        assert_true(_contains(result, "200:"), "export succeeded: " + result)

        var pending = Python.evaluate(
            "lambda:"
            " __import__('sys').__dict__.get('_nova_trace_pending_drain')"
        )()
        assert_true(
            not _is_none(pending),
            (
                "a successful export leaves a drain point, it does not clear"
                " the store"
            ),
        )
        var ids = _pending_ids(pending)
        assert_true(
            _py_len(ids) >= 1, "the drain point is a marker, not nothing"
        )
        var found = False
        for i in range(_py_len(ids)):
            if String(_py_idx(ids, i)) == last_id:
                found = True
        assert_true(
            found,
            "the drain point is the last span it shipped: " + last_id,
        )
    finally:
        _ = Python.evaluate("lambda n, s: n['stop_mock'](s)")(ns, srv)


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
    tests.append("test_env_config_layer")
    tests.append("test_export_conn_failure_keeps_store")
    tests.append("test_export_async")
    tests.append("test_export_empty_no_send")
    tests.append("test_export_async_empty_no_send")
    tests.append("test_async_exports_do_not_move_the_drain_backwards")
    tests.append("test_export_drains_up_to_what_it_shipped")
    tests.append("test_export_mock_299")
    tests.append("test_sdk_version_empty_file")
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
            elif name == "test_env_config_layer":
                test_env_config_layer()
            elif name == "test_export_mock_299":
                test_export_mock_299()
            elif name == "test_sdk_version_empty_file":
                test_sdk_version_empty_file()
            elif name == "test_export_conn_failure_keeps_store":
                test_export_conn_failure_keeps_store()
            elif name == "test_export_async":
                test_export_async()
            elif name == "test_export_empty_no_send":
                test_export_empty_no_send()
            elif name == "test_export_async_empty_no_send":
                test_export_async_empty_no_send()
            elif name == "test_async_exports_do_not_move_the_drain_backwards":
                test_async_exports_do_not_move_the_drain_backwards()
            elif name == "test_export_drains_up_to_what_it_shipped":
                test_export_drains_up_to_what_it_shipped()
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
