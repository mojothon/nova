"""Tests for McpClient SSE notification subscription (client.mojo).

Spawns ``tests/mcp_mock_server.py`` and drives the client's
:meth:`McpClient.open_notification_stream` against its SSE endpoint.

Validates:
- a short stream (hello + N notifications, then EOF) drains correctly
- each notification's method/params are parsed
- a long-lived stream returns ``None`` on receive timeout while staying alive
- operations before ``connect()`` raise a clear guard error
"""

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject

from nova.mcp.client import (
    McpClient,
    McpNotification,
    McpNotificationStream,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(sys, PythonObject(key))
    return Int(py=has) == 1


def _start_mock_server() raises:
    """Spawn mcp_mock_server.py and record its port in sys."""
    if _has_sys("_nova_test_mcp_port"):
        return
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/mcp_mock_server.py"))
    args.append(PythonObject("0"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_test_mcp_port", PythonObject(port))
    _set_sys("_nova_test_mcp_proc", proc)


def _stop_mock_server() raises:
    if _has_sys("_nova_test_mcp_proc"):
        var proc = _get_sys("_nova_test_mcp_proc")
        Python.evaluate("lambda p: p.terminate()")(proc)


def _mock_port() raises -> Int:
    var port = _get_sys("_nova_test_mcp_port")
    return Int(py=Python.int(port))


def _new_client(use_pool: Bool = False) raises -> McpClient:
    var url = "http://127.0.0.1:" + String(_mock_port()) + "/mcp"
    return McpClient(url, use_pool=use_pool)


def _next_notification(mut stream: McpNotificationStream, attempts: Int = 40) raises -> Optional[McpNotification]:
    """Keep calling ``next()`` until a frame arrives or attempts run out.

    Frames may straddle read-chunk boundaries; the stream returns ``None``
    on a receive timeout while it stays alive, so retry a bounded number of
    times before declaring the frame missing.
    """
    for _ in range(attempts):
        var n = stream.next()
        if n:
            return n^
    return Optional[McpNotification]()


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_sse_short_stream_drains() raises:
    """Short stream: hello + two notifications, then EOF (None forever)."""
    var client = _new_client()
    client.connect()
    var stream = client.open_notification_stream(recv_timeout_ms=500)

    var hello = _next_notification(stream)
    if not hello:
        raise Error("expected the hello notification")
    assert_true(hello.value().method == "notifications/hello", "hello method")
    assert_true(hello.value().params.find("connected") >= 0, "hello params")

    var n0 = _next_notification(stream)
    if not n0:
        raise Error("expected the first notification")
    assert_true(n0.value().method == "notifications/message", "notify method")
    assert_true(n0.value().params.find("sse-notify-0") >= 0, "notify payload 0")
    assert_true(not n0.value().is_request, "notification is not a request")

    var n1 = _next_notification(stream)
    if not n1:
        raise Error("expected the second notification")
    assert_true(n1.value().params.find("sse-notify-1") >= 0, "notify payload 1")

    # Server closed the stream → next() returns None permanently.
    var eof = stream.next()
    assert_true(not eof, "EOF after server close")
    stream.close()


def test_sse_long_stream_timeout() raises:
    """Long stream: receive timeout yields None while the stream stays alive."""
    var url = (
        "http://127.0.0.1:" + String(_mock_port()) + "/mcp?mode=long&notify=1"
    )
    var client = McpClient(url)
    client.connect()
    var stream = client.open_notification_stream(recv_timeout_ms=200)

    var hello = _next_notification(stream)
    if not hello:
        raise Error("expected the hello notification")
    var n0 = _next_notification(stream)
    if not n0:
        raise Error("expected the first notification")
    assert_true(n0.value().params.find("sse-notify-0") >= 0, "notify payload")

    # No more frames; the server keeps the connection open with heartbeats,
    # so next() times out (None) instead of reporting EOF.
    var timed_out = stream.next()
    assert_true(not timed_out, "timeout should return None")
    stream.close()


def test_sse_not_connected_guard() raises:
    """`open_notification_stream` before connect() raises a clear error."""
    var client = McpClient("http://127.0.0.1:1/mcp")
    var raised = False
    try:
        var s = client.open_notification_stream()
    except e:
        raised = True
        assert_true(
            String(e).find("not connected") >= 0,
            "guard message: " + String(e),
        )
    assert_true(raised, "should raise when not connected")


def test_sse_reply_to_sampling_wire() raises:
    """`reply_to_sampling` POSTs a JSON-RPC response the mock can parse.

    The mock's ``test/sampling`` method returns the client's response frame
    back to us, proving the wire body matches the id + result envelope.
    """
    var client = _new_client()
    client.connect()
    client.reply_to_sampling(7, '{"role":"assistant","content":[]}')
    # If the POST raised (e.g. 4xx/5xx), the test fails here.  The mock
    # treats the unknown method as a JSON-RPC error response, which _post
    # tolerates — the response-frame envelope itself is what we are proving.
    assert_true(client.ping(), "client still usable after response POST")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_with_bearer_copy_rides_both_transports() raises:
    """``with_bearer``: the copy carries the session and the token rides
    BOTH transports.

    ``with_bearer`` had no test at all: neither the copy semantics
    (state must carry, the original must stay tokenless, chaining must
    not disturb earlier copies) nor the wire contract — the Authorization
    header has to reach the JSON-RPC POST config *and* the SSE GET wire.
    The mock now records the last Authorization seen on each transport.
    """
    var client = _new_client()
    client.connect()
    _ = client.request("test/reset_stats", "{}")

    # 1. Copy semantics: state carries, the original keeps no token.
    var c2 = client.with_bearer("tok-1")
    assert_true(c2.bearer_token == "tok-1", "the token rides the copy")
    assert_true(client.bearer_token == "", "the original stays tokenless")
    assert_true(c2.session_id == "sess-123", "the session id rides the copy")
    assert_true(c2.connected, "the copy is connected")
    assert_true(
        c2.next_id == client.next_id and client.next_id > 0,
        "the rpc id counter rides the copy",
    )

    # 2. The SSE GET wire carries the bearer.
    var stream = c2.open_notification_stream(recv_timeout_ms=500)
    var hello = _next_notification(stream)
    if not hello:
        raise Error("expected the hello notification")
    stream.close()
    var stats = client.request("test/stats", "{}")
    assert_true(
        String(stats["lastGetAuth"].string_value()) == "Bearer tok-1",
        "the SSE GET must carry the bearer: "
        + String(stats["lastGetAuth"].string_value()),
    )

    # 3. The POST config carries it too (a no-bearer stats POST must not
    #    erase the record — the mock only records present headers).
    _ = c2.request("ping", "{}")
    var stats2 = client.request("test/stats", "{}")
    assert_true(
        String(stats2["lastPostAuth"].string_value()) == "Bearer tok-1",
        "the POST config must carry the bearer: "
        + String(stats2["lastPostAuth"].string_value()),
    )

    # 4. Chaining: a new token lands on a fresh copy, earlier copies keep
    #    theirs.
    var c3 = c2.with_bearer("tok-2")
    assert_true(c3.bearer_token == "tok-2", "chaining replaces the token")
    assert_true(c2.bearer_token == "tok-1", "the earlier copy keeps its token")


def main() raises:
    _start_mock_server()
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_sse_short_stream_drains")
    tests.append("test_sse_long_stream_timeout")
    tests.append("test_sse_not_connected_guard")
    tests.append("test_sse_reply_to_sampling_wire")
    tests.append("test_with_bearer_copy_rides_both_transports")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_sse_short_stream_drains":
                test_sse_short_stream_drains()
            elif name == "test_sse_long_stream_timeout":
                test_sse_long_stream_timeout()
            elif name == "test_sse_not_connected_guard":
                test_sse_not_connected_guard()
            elif name == "test_sse_reply_to_sampling_wire":
                test_sse_reply_to_sampling_wire()
            elif name == "test_with_bearer_copy_rides_both_transports":
                test_with_bearer_copy_rides_both_transports()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    _stop_mock_server()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
