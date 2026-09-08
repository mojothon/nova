"""Unit tests for MCP server→client SSE long-lived stream (P0 #4).

Validates:
- mcp_handler_get — GET /mcp SSE long-lived connection
  - missing ``MCP-Session-Id`` header → 400 JSON-RPC error
  - valid header → 200 + ``text/event-stream`` + ``no-cache``
  - registers a subscriber in the live pool with session id
  - pushes the connected hello frame into the subscriber queue
- McpEventSource — the ChunkSource draining subscriber frames
  - FIFO frame order (hello → notifications → heartbeat)
  - idle (empty queue, not closed) → ``: keep-alive`` heartbeat
  - closed + drained → ``None`` (EOS)
  - cancelled client → subscriber marked ``closed``
- mcp_notify — server→client broadcast
  - every live subscriber receives the framed notification
  - closed subscribers are pruned lazily on broadcast
- end-to-end: subscribe → drain hello → notify → drain frame → idle
"""

from std.collections import List, Optional, Dict
from std.python import Python, PythonObject
from json import loads
from json.prelude import dumps

from nova.http import HeaderMap
from nova.http.cancel import Cancel, CancelCell, CancelReason
from nova.http.request import Request
from flare.net import SocketAddr, IpAddr

from nova.core.request import NovaRequest
from nova.http.responses import Response

from nova.mcp.server import (
    mcp_handler_get,
    mcp_notify,
    mcp_request_sampling,
    mcp_poll_sampling_result,
    McpEventSource,
    _mcp_subscribers,
    _try_handle_response_frame,
)
from nova.mcp.types import McpServerCapabilities

# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _make_req(url: String, var headers: HeaderMap = HeaderMap()) raises -> NovaRequest:
    """Build a ``NovaRequest`` for a GET (path + query + headers)."""
    var req = Request(
        method=String("GET"),
        url=url,
        body=List[UInt8](),
        version=String("HTTP/1.1"),
        peer=SocketAddr(IpAddr("127.0.0.1", False), UInt16(0)),
        expose_errors=True,
    )
    req.headers = headers^
    return NovaRequest(req, Dict[String, String]())


def _bytes_to_str(bytes: List[UInt8]) raises -> String:
    """Convert raw bytes to a ``String`` (byte-exact UTF-8, no re-encoding)."""
    return String(unsafe_from_utf8=Span[UInt8, _](bytes))


def _clear_pool() raises:
    """Empty the live SSE subscriber pool (shared sys._nova_mcp state)."""
    var subs = _mcp_subscribers()
    Python.evaluate("lambda l: l.clear()")(subs)


def _pool_len() raises -> Int:
    var subs = _mcp_subscribers()
    return Int(py=Python.evaluate("lambda l: int(len(l))")(subs))


def _open_sub(sid: String) raises -> PythonObject:
    """Open an SSE subscriber via ``mcp_handler_get`` and return its sub dict."""
    var h = HeaderMap()
    h.set("MCP-Session-Id", sid)
    var req = _make_req("/mcp", h^)
    var resp = mcp_handler_get(req)
    assert_true(resp.status == 200, "GET /mcp with session should be 200")
    var subs = _mcp_subscribers()
    return Python.evaluate("lambda l: l[-1]")(subs)


def _qlen(sub: PythonObject) raises -> Int:
    var q = Python.evaluate("lambda s: s.get('queue', [])")(sub)
    return Int(py=Python.evaluate("lambda l: int(len(l))")(q))


def _frame(sub: PythonObject, i: Int) raises -> String:
    """Peek the i-th queued frame without popping."""
    var q = Python.evaluate("lambda s: s.get('queue', [])")(sub)
    return String(Python.evaluate("lambda l, i: l[i]")(q, PythonObject(i)))


def _is_closed(sub: PythonObject) raises -> Bool:
    return Int(
        py=Python.evaluate("lambda s: int(s.get('closed', False))")(sub)
    ) != 0


def _sub_session(sub: PythonObject) raises -> String:
    return String(Python.evaluate("lambda s: s.get('session', '')")(sub))


# ══════════════════════════════════════════════════════════════════════════════
# Test 1: GET /mcp — missing session id
# ══════════════════════════════════════════════════════════════════════════════


def test_get_missing_session_400() raises:
    """GET /mcp without MCP-Session-Id → 400 JSON-RPC error, no subscriber."""
    _clear_pool()
    var req = _make_req("/mcp")
    var resp = mcp_handler_get(req)
    assert_true(resp.status == 400, "missing session should be 400, got " + String(resp.status))
    var body = _bytes_to_str(resp.body)
    assert_true(body.find("Missing MCP-Session-Id header") >= 0, "error should mention missing header")
    # The hand-built JSON-RPC error frame must parse as valid JSON-RPC.
    var frame = loads(body)
    assert_true(
        frame["jsonrpc"].string_value() == "2.0", "frame carries jsonrpc 2.0"
    )
    assert_true(
        Int(frame["error"]["code"].int_value()) == -32000,
        "frame carries the -32000 server error code",
    )
    assert_true(
        frame["error"]["message"].string_value().find("MCP-Session-Id") >= 0,
        "frame message names the missing header",
    )
    assert_true(_pool_len() == 0, "no subscriber should be registered")


# ══════════════════════════════════════════════════════════════════════════════
# Test 2: GET /mcp — response headers
# ══════════════════════════════════════════════════════════════════════════════


def test_get_ok_headers() raises:
    """GET /mcp with MCP-Session-Id → 200 + SSE response headers."""
    _clear_pool()
    var h = HeaderMap()
    h.set("MCP-Session-Id", "sess-ok")
    var req = _make_req("/mcp", h^)
    var resp = mcp_handler_get(req)
    assert_true(resp.status == 200, "should be 200, got " + String(resp.status))
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "Content-Type should be SSE, got: " + ct)
    var cc = String(resp.headers.get("Cache-Control"))
    assert_true("no-cache" in cc, "should be no-cache")


# ══════════════════════════════════════════════════════════════════════════════
# Test 3: GET /mcp — subscriber registration + hello frame
# ══════════════════════════════════════════════════════════════════════════════


def test_get_registers_subscriber() raises:
    """Connecting registers a subscriber with session id and a hello frame."""
    _clear_pool()
    var h = HeaderMap()
    h.set("MCP-Session-Id", "sess-1")
    var req = _make_req("/mcp", h^)
    var resp = mcp_handler_get(req)
    assert_true(resp.status == 200, "should be 200")
    assert_true(_pool_len() == 1, "pool should hold exactly one subscriber")
    var sub = Python.evaluate("lambda l: l[0]")(_mcp_subscribers())
    assert_true(_sub_session(sub) == "sess-1", "session id should be recorded")
    assert_true(not _is_closed(sub), "fresh subscriber should be open")
    assert_true(_qlen(sub) == 1, "hello frame should be queued")
    var hello = _frame(sub, 0)
    assert_true(hello.find("SSE stream connected") >= 0, "hello frame should announce connection")
    assert_true(hello.startswith("data: "), "hello frame should be an SSE data event")
    assert_true(hello.endswith("\n\n"), "hello frame should end with blank line")


# ══════════════════════════════════════════════════════════════════════════════
# Test 4: McpEventSource — FIFO drain + heartbeat
# ══════════════════════════════════════════════════════════════════════════════


def test_event_source_drains_frames_in_order() raises:
    """Frames drain FIFO, then a heartbeat keeps the idle stream alive."""
    _clear_pool()
    var sub = _open_sub("sess-fifo")  # queue: [hello]
    var src = McpEventSource(sub.copy())
    var cancel = Cancel.never()

    var maybe1 = src.next(cancel)
    if not maybe1:
        raise Error("first next should return the hello frame")
    var first = _bytes_to_str(maybe1.value().copy())
    assert_true(first.find("SSE stream connected") >= 0, "frame 1 should be hello")

    # Nothing else queued and not closed → heartbeat keeps the stream alive.
    var maybe2 = src.next(cancel)
    if not maybe2:
        raise Error("idle source should still emit a heartbeat")
    var hb = _bytes_to_str(maybe2.value().copy())
    assert_true(hb == ": keep-alive\n\n", "idle frame should be a heartbeat, got: " + hb)


def test_event_source_heartbeat_when_idle() raises:
    """Empty open queue → heartbeat frame (never EOS while open)."""
    var sub = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('queue', [])")(sub)
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    var src = McpEventSource(sub.copy())
    var maybe = src.next(Cancel.never())
    if not maybe:
        raise Error("open idle source should emit heartbeat")
    var text = _bytes_to_str(maybe.value().copy())
    assert_true(text == ": keep-alive\n\n", "should be heartbeat, got: " + text)


# ══════════════════════════════════════════════════════════════════════════════
# Test 5: McpEventSource — EOS + cancel
# ══════════════════════════════════════════════════════════════════════════════


def test_event_source_eos_when_closed_drained() raises:
    """Closed subscriber with an empty queue → None (end of stream)."""
    var sub = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('queue', [])")(sub)
    Python.evaluate("lambda s: s.__setitem__('closed', True)")(sub)
    var src = McpEventSource(sub.copy())
    var chunk = src.next(Cancel.never())
    if chunk:
        raise Error("closed + drained source should return None (EOS)")
    print("  (EOS verified)")


def test_event_source_cancel_marks_closed() raises:
    """A cancelled client marks its subscriber closed so the pool prunes it."""
    _clear_pool()
    var sub = _open_sub("sess-cancel")
    assert_true(not _is_closed(sub), "subscriber should start open")
    var src = McpEventSource(sub.copy())

    # Hold the cell in a container: CancelCell.__deinit__ frees the backing
    # Int, and a bare local cell can be destroyed by the optimiser right
    # after handle()/flip() (cancel would then read freed memory).
    var cells = List[CancelCell]()
    cells.append(CancelCell())
    var cancel = cells[0].handle()
    cells[0].flip(CancelReason.PEER_CLOSED)
    var chunk = src.next(cancel)
    if chunk:
        raise Error("cancelled source should return None")
    assert_true(_is_closed(sub), "cancelled subscriber should be marked closed")


# ══════════════════════════════════════════════════════════════════════════════
# Test 6: mcp_notify — broadcast
# ══════════════════════════════════════════════════════════════════════════════


def test_notify_broadcasts_to_all() raises:
    """Every live subscriber receives the framed notification."""
    _clear_pool()
    var sub_a = _open_sub("sess-a")
    var sub_b = _open_sub("sess-b")
    assert_true(_pool_len() == 2, "two subscribers should be registered")

    mcp_notify("notifications/message", '{"level":"info","data":"tool finished"}')
    var expected = (
        'data: {"jsonrpc":"2.0","method":"notifications/message",'
        '"params":{"level":"info","data":"tool finished"}}\n\n'
    )
    for i in range(2):
        var sub = sub_a if i == 0 else sub_b
        assert_true(_qlen(sub) == 2, "each subscriber keeps hello + notification")
        assert_true(_frame(sub, 1) == expected, "notification frame should match, got: " + _frame(sub, 1))
    assert_true(_pool_len() == 2, "no pruning while both subscribers are alive")


def test_notify_prunes_closed() raises:
    """Closed subscribers are pruned lazily on the next broadcast."""
    _clear_pool()
    var sub_a = _open_sub("sess-a")
    _ = _open_sub("sess-b")
    # Mark sess-a's subscriber closed (e.g. its client disconnected).
    Python.evaluate("lambda s: s.__setitem__('closed', True)")(sub_a)
    assert_true(_pool_len() == 2, "pool still holds both before broadcast")

    mcp_notify("notifications/message", '{"level":"info","data":"x"}')
    assert_true(_pool_len() == 1, "closed subscriber should be pruned")
    var survivor = Python.evaluate("lambda l: l[0]")(_mcp_subscribers())
    assert_true(_sub_session(survivor) == "sess-b", "survivor should be the open subscriber")
    assert_true(_qlen(survivor) == 2, "survivor keeps hello + notification")


# ══════════════════════════════════════════════════════════════════════════════
# Test 7: end-to-end subscribe → notify flow
# ══════════════════════════════════════════════════════════════════════════════


def test_full_subscribe_notify_flow() raises:
    """Subscriber drains hello, receives a broadcast, then goes idle."""
    _clear_pool()
    var sub = _open_sub("sess-flow")
    var src = McpEventSource(sub.copy())
    var cancel = Cancel.never()

    # 1) hello
    var maybe1 = src.next(cancel)
    if not maybe1:
        raise Error("hello frame expected")
    var hello = _bytes_to_str(maybe1.value().copy())
    assert_true(hello.find("SSE stream connected") >= 0, "hello frame")

    # 2) broadcast
    mcp_notify("notifications/message", '{"level":"info","data":"job done"}')
    var maybe2 = src.next(cancel)
    if not maybe2:
        raise Error("notification frame expected")
    var nf = _bytes_to_str(maybe2.value().copy())
    assert_true(nf.find("job done") >= 0, "notification carries payload")

    # 3) idle → heartbeat
    var maybe3 = src.next(cancel)
    if not maybe3:
        raise Error("idle heartbeat expected")
    var hb = _bytes_to_str(maybe3.value().copy())
    assert_true(hb == ": keep-alive\n\n", "heartbeat frame")

    # 4) close → EOS
    Python.evaluate("lambda s: s.__setitem__('closed', True)")(sub)
    var c4 = src.next(cancel)
    if c4:
        raise Error("closed + drained → EOS")


# ══════════════════════════════════════════════════════════════════════════════
# Test 8: MCP Sampling — server-initiated createMessage
# ══════════════════════════════════════════════════════════════════════════════


def test_sampling_broadcasts_request_frame() raises:
    """mcp_request_sampling queues a JSON-RPC request frame on every subscriber.

    The frame carries an id (so the client can answer it) and the
    ``sampling/createMessage`` method with the messages + maxTokens params.
    """
    _clear_pool()
    var sub = _open_sub("sess-sampling")
    var rid = mcp_request_sampling(
        '[{"role":"user","content":[{"type":"text","text":"hi"}]}]',
        64,
    )
    assert_true(rid == 1, "first sampling request id should be 1, got " + String(rid))
    assert_true(_qlen(sub) == 2, "subscriber keeps hello + sampling request")
    var frame = _frame(sub, 1)
    assert_true(frame.startswith("data: "), "sampling frame is an SSE data event")
    assert_true(frame.endswith("\n\n"), "sampling frame ends with blank line")
    assert_true(frame.find('"method":"sampling/createMessage"') >= 0, "method present")
    assert_true(frame.find('"id":1') >= 0, "request id present")
    assert_true(frame.find('"maxTokens":64') >= 0, "maxTokens present")
    assert_true(frame.find('"role":"user"') >= 0, "messages passed through")
    # A second request increments the id.
    var rid2 = mcp_request_sampling('[]', 16)
    assert_true(rid2 == 2, "second sampling request id should be 2, got " + String(rid2))


def test_sampling_poll_via_response_frame() raises:
    """A client's JSON-RPC response frame surfaces via mcp_poll_sampling_result.

    The response frame carries the request's id (no method); the server
    deposits the result and the caller polls it out.  Error responses are
    preserved too.
    """
    var rid = mcp_request_sampling(
        '[{"role":"user","content":[{"type":"text","text":"hi"}]}]',
        64,
    )
    # Nothing answered yet.
    var pending = mcp_poll_sampling_result(rid)
    assert_true(not pending, "no result before the client answers")

    # Client answers: POST-style response frame with the same id.
    var ok = _try_handle_response_frame(
        '{"jsonrpc":"2.0","id":' + String(rid)
        + ',"result":{"role":"assistant","content":[{"type":"text","text":"pong"}]}}'
    )
    assert_true(ok, "response frame should be recognised")
    var result = mcp_poll_sampling_result(rid)
    if not result:
        raise Error("sampling result should be available after the answer")
    assert_true(result.value().find("pong") >= 0, "result carries the content")
    assert_true(result.value().find('"role":"assistant"') >= 0, "result role")
    # Consumed once.
    var gone = mcp_poll_sampling_result(rid)
    assert_true(not gone, "result is consumed by the first poll")

    # Error responses are preserved under an "error" key.
    var rid2 = mcp_request_sampling('[]', 8)
    var ok2 = _try_handle_response_frame(
        '{"jsonrpc":"2.0","id":' + String(rid2)
        + ',"error":{"code":-1,"message":"llm down"}}'
    )
    assert_true(ok2, "error response frame recognised")
    var err = mcp_poll_sampling_result(rid2)
    if not err:
        raise Error("error result should be pollable")
    assert_true(err.value().find("llm down") >= 0, "error message preserved")


def test_sampling_ignores_requests_and_bad_frames() raises:
    """Response-frame routing only claims id-bearing frames without a method."""
    var as_req = _try_handle_response_frame(
        '{"jsonrpc":"2.0","id":5,"method":"sampling/createMessage","params":{}}'
    )
    assert_true(not as_req, "a request frame is not a response")
    var as_notif = _try_handle_response_frame(
        '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    )
    assert_true(not as_notif, "a notification is not a response")
    var as_garbage = _try_handle_response_frame("not json")
    assert_true(not as_garbage, "non-JSON body is not a response")


def test_sampling_caps_serialize() raises:
    """McpServerCapabilities advertises sampling only when enabled."""
    var on = McpServerCapabilities(tools=True, sampling=True).to_value()
    var on_json = dumps(on)
    assert_true(on_json.find('"sampling"') >= 0, "sampling capability declared")
    var off = McpServerCapabilities(tools=True).to_value()
    var off_json = dumps(off)
    assert_true(off_json.find('"sampling"') == -1, "sampling capability omitted")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_get_missing_session_400")
    tests.append("test_get_ok_headers")
    tests.append("test_get_registers_subscriber")
    tests.append("test_event_source_drains_frames_in_order")
    tests.append("test_event_source_heartbeat_when_idle")
    tests.append("test_event_source_eos_when_closed_drained")
    tests.append("test_event_source_cancel_marks_closed")
    tests.append("test_notify_broadcasts_to_all")
    tests.append("test_notify_prunes_closed")
    tests.append("test_full_subscribe_notify_flow")
    tests.append("test_sampling_broadcasts_request_frame")
    tests.append("test_sampling_poll_via_response_frame")
    tests.append("test_sampling_ignores_requests_and_bad_frames")
    tests.append("test_sampling_caps_serialize")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_get_missing_session_400":
                test_get_missing_session_400()
            elif name == "test_get_ok_headers":
                test_get_ok_headers()
            elif name == "test_get_registers_subscriber":
                test_get_registers_subscriber()
            elif name == "test_event_source_drains_frames_in_order":
                test_event_source_drains_frames_in_order()
            elif name == "test_event_source_heartbeat_when_idle":
                test_event_source_heartbeat_when_idle()
            elif name == "test_event_source_eos_when_closed_drained":
                test_event_source_eos_when_closed_drained()
            elif name == "test_event_source_cancel_marks_closed":
                test_event_source_cancel_marks_closed()
            elif name == "test_notify_broadcasts_to_all":
                test_notify_broadcasts_to_all()
            elif name == "test_notify_prunes_closed":
                test_notify_prunes_closed()
            elif name == "test_full_subscribe_notify_flow":
                test_full_subscribe_notify_flow()
            elif name == "test_sampling_broadcasts_request_frame":
                test_sampling_broadcasts_request_frame()
            elif name == "test_sampling_poll_via_response_frame":
                test_sampling_poll_via_response_frame()
            elif name == "test_sampling_ignores_requests_and_bad_frames":
                test_sampling_ignores_requests_and_bad_frames()
            elif name == "test_sampling_caps_serialize":
                test_sampling_caps_serialize()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
