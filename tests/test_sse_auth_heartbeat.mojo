"""Tests for SSE auth (Bearer token guard) + configurable heartbeat.

Covers the framework-level additions in ``nova.http.sse``:

- ``sse_bearer_ok`` — constant-time Bearer check via ``Authorization``
  header or ``?token=`` query param (the browser ``EventSource``-safe
  channel); ``""`` token leaves the endpoint open (additive auth).
- ``sse_unauthorized`` — 401 JSON response with ``WWW-Authenticate``.
- ``SseHeartbeatConfig`` / ``HeartbeatSseChannel`` — interval-based
  heartbeat: a named ``event: <name>`` frame at most every
  ``interval_ms`` while the stream is idle, invisible ``: keep-alive``
  comments in between, real events pass through, and the source ends
  only when the inner channel is closed AND drained (never returns an
  empty chunk, which the reactor would spin on).
- ``heartbeat_sse_response`` — streaming SSE response with the
  configured heartbeat source.

And the agent integration:

- ``agent_init(agent, sse_token=...)`` protects ``GET /agent/events``:
  missing / wrong token → 401; header or query token → 200; unset
  token keeps the endpoint open (backward compatible).
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http import Request, HeaderMap
from nova.http.cancel import Cancel, CancelCell, CancelReason
from flare.net import SocketAddr, IpAddr

from nova.core.request import NovaRequest
from nova.http.sse import (
    sse_bearer_ok,
    sse_resume_id,
    sse_event_with_id,
    SseReplayBuffer,
    new_subscriber_queue,
    subscriber_queue_full,
    SSE_SUBSCRIBER_QUEUE_MAX,
    sse_unauthorized,
    SseHeartbeatConfig,
    HeartbeatSseChannel,
    heartbeat_sse_response,
    SseChannel,
    SseEvent,
    sync_sse_stream,
)
from nova.app import Nova
from nova.agent import Agent, agent_init, register_agent
from nova.testing.client import TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def _make_req(
    url: String, var headers: HeaderMap = HeaderMap()
) raises -> NovaRequest:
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
    """Convert raw bytes to a String (byte-exact; ASCII-safe)."""
    var s = String(capacity_bytes=len(bytes) + 1)
    var p = bytes.unsafe_ptr()
    for i in range(len(bytes)):
        s += chr(Int(p.unsafe_offset(i)[]))
    return s^


def _sleep(seconds: Float64) raises:
    """Block the test thread for *seconds* (wall clock)."""
    var tm = Python.import_module("time")
    _ = Python.evaluate("lambda t, s: t.sleep(s)")(tm, PythonObject(seconds))


def _agent_app(sse_token: String = "") raises -> TestClient:
    """A Nova app with the agent routes mounted and the given SSE token."""
    var agent = Agent(llm_url="http://127.0.0.1:9000/v1")
    var app = Nova()
    agent_init(agent, require_approval=False, sse_token=sse_token)
    register_agent(app)
    return TestClient.from_app(app)


# ══════════════════════════════════════════════════════════════════════════════
# Auth — unit (sse_bearer_ok)
# ══════════════════════════════════════════════════════════════════════════════


def test_bearer_ok_header() raises:
    """Authorization: Bearer <token> header satisfies the guard."""
    var h = HeaderMap()
    h.set("Authorization", "Bearer secret123")
    var req = _make_req("/events", h^)
    assert_true(
        sse_bearer_ok(req, "secret123"), "correct header token should pass"
    )
    assert_true(
        not sse_bearer_ok(req, "wrong"), "wrong header token should fail"
    )


def test_bearer_ok_query() raises:
    """?token=<token> query param satisfies the guard (EventSource)."""
    var req = _make_req("/events?token=secret123")
    assert_true(
        sse_bearer_ok(req, "secret123"), "correct query token should pass"
    )
    assert_true(
        not sse_bearer_ok(req, "wrong"), "wrong query token should fail"
    )


def test_bearer_ok_no_auth() raises:
    """Configured token but no credentials anywhere → fail."""
    var req = _make_req("/events")
    assert_true(
        not sse_bearer_ok(req, "secret123"), "missing token should fail"
    )


def test_bearer_ok_unconfigured() raises:
    """Empty configured token leaves the endpoint open (additive)."""
    var req = _make_req("/events")
    assert_true(sse_bearer_ok(req, ""), "empty config should always pass")


def test_sse_unauthorized_response() raises:
    """Sse_unauthorized returns 401 + JSON + WWW-Authenticate."""
    var resp = sse_unauthorized()
    assert_true(resp.status == 401, "should be 401")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("application/json" in ct, "should be JSON")
    var wa = String(resp.headers.get("WWW-Authenticate"))
    assert_true(wa == "Bearer", "should advertise Bearer auth")


# ══════════════════════════════════════════════════════════════════════════════
# Auth — integration (agent /agent/events endpoint)
# ══════════════════════════════════════════════════════════════════════════════


def test_agent_events_unauthorized_401() raises:
    """Configured sse_token, no credentials → 401."""
    var client = _agent_app("tok123")
    var resp = client.get("/agent/events")
    assert_true(resp.status == 401, "missing token should be 401")
    var body = body_text(resp)
    assert_true(body.find("unauthorized") >= 0, "body should explain 401")


def test_agent_events_header_ok() raises:
    """Bearer header token → 200 SSE stream."""
    var client = _agent_app("tok123")
    var h = HeaderMap()
    h.set("Authorization", "Bearer tok123")
    var resp = client.get("/agent/events", h^)
    assert_true(resp.status == 200, "header token should pass")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "should stream SSE")


def test_agent_events_query_ok() raises:
    """Query token → 200 SSE stream (EventSource-friendly)."""
    var client = _agent_app("tok123")
    var resp = client.get("/agent/events?token=tok123")
    assert_true(resp.status == 200, "query token should pass")


def test_agent_events_wrong_token_401() raises:
    """Wrong credentials → 401."""
    var client = _agent_app("tok123")
    var h = HeaderMap()
    h.set("Authorization", "Bearer nope")
    var resp = client.get("/agent/events", h^)
    assert_true(resp.status == 401, "wrong token should be 401")


def test_agent_events_open_when_unconfigured() raises:
    """No sse_token configured → endpoint stays open (backward compat)."""
    var client = _agent_app("")
    var resp = client.get("/agent/events")
    assert_true(resp.status == 200, "unconfigured events should stay open")
    var cc = String(resp.headers.get("Cache-Control"))
    assert_true("no-cache" in cc, "should carry SSE headers")


# ══════════════════════════════════════════════════════════════════════════════
# Heartbeat — unit (HeartbeatSseChannel)
# ══════════════════════════════════════════════════════════════════════════════


def test_heartbeat_named_event_interval() raises:
    """Named heartbeat event fires only when the interval elapses."""
    var cancel = Cancel.never()
    var ch = SseChannel()  # open, empty
    var cfg = SseHeartbeatConfig(interval_ms=80, event_name="ping")
    var src = HeartbeatSseChannel(ch, cfg)

    # First pull on an empty open channel → immediate heartbeat (no prior beat).
    var f1 = src.next(cancel)
    if not f1:
        raise Error("empty open channel should yield a heartbeat frame")
    assert_true(
        _bytes_to_str(f1.value().copy()).find("event: ping") >= 0,
        "first frame should be the named heartbeat event",
    )

    # Immediately after → interval not elapsed → invisible comment only.
    var f2 = src.next(cancel)
    if not f2:
        raise Error("stream must stay alive between heartbeats")
    var t2 = _bytes_to_str(f2.value().copy())
    assert_true(
        t2.find("event: ping") < 0, "no heartbeat event before interval"
    )
    assert_true(t2.find(": keep-alive") >= 0, "comment keep-alive in between")

    # After the interval elapses → named heartbeat again.
    _sleep(0.12)
    var f3 = src.next(cancel)
    if not f3:
        raise Error("heartbeat should resume after interval")
    assert_true(
        _bytes_to_str(f3.value().copy()).find("event: ping") >= 0,
        "interval elapsed → named heartbeat event",
    )


def test_heartbeat_comment_mode() raises:
    """Empty event_name → always invisible keep-alive comments."""
    var cancel = Cancel.never()
    var ch = SseChannel()
    var cfg = SseHeartbeatConfig(interval_ms=30, event_name="")
    var src = HeartbeatSseChannel(ch, cfg)
    var f = src.next(cancel)
    if not f:
        raise Error("should yield a frame")
    var txt = _bytes_to_str(f.value().copy())
    assert_true(txt.find(": keep-alive") >= 0, "comment frame expected")
    assert_true(txt.find("event: ") < 0, "no named event in comment mode")


def test_heartbeat_events_flow() raises:
    """Real events pass through in order before heartbeats resume."""
    var cancel = Cancel.never()
    var ch = SseChannel()
    ch.push(SseEvent.message("alpha"))
    ch.push(SseEvent.named("progress", "42"))
    var cfg = SseHeartbeatConfig(interval_ms=60, event_name="ping")
    var src = HeartbeatSseChannel(ch, cfg)

    var e1 = src.next(cancel)
    if not e1:
        raise Error("first event should be yielded")
    var t1 = _bytes_to_str(e1.value().copy())
    assert_true(t1.find("alpha") >= 0 and t1.find("data: ") >= 0, "event alpha")
    var e2 = src.next(cancel)
    if not e2:
        raise Error("second event should be yielded")
    var t2 = _bytes_to_str(e2.value().copy())
    assert_true(
        t2.find("progress") >= 0 and t2.find("42") >= 0, "event progress"
    )
    # Queue drained → interval elapsed (events reset the clock; last beat
    # was set on the first event pull) → heartbeat event follows.
    var e3 = src.next(cancel)
    if not e3:
        raise Error("heartbeat follows drained queue")


def test_heartbeat_eos_after_close() raises:
    """Closed + drained → None (end of stream)."""
    var cancel = Cancel.never()
    var ch = SseChannel()
    ch.push(SseEvent.message("only"))
    ch.close()
    var cfg = SseHeartbeatConfig(interval_ms=60, event_name="ping")
    var src = HeartbeatSseChannel(ch, cfg)
    var e1 = src.next(cancel)
    if not e1:
        raise Error("buffered event must flush before EOS")
    var e2 = src.next(cancel)
    assert_true(not e2, "closed + drained → end of stream")


def test_heartbeat_cancel() raises:
    """A cancelled stream ends immediately."""
    var cell = CancelCell()
    var ch = SseChannel()
    var cfg = SseHeartbeatConfig(interval_ms=60, event_name="ping")
    var src = HeartbeatSseChannel(ch, cfg)
    var cancel = cell.handle()
    cell.flip(CancelReason.PEER_CLOSED)
    var f = src.next(cancel)
    assert_true(not f, "cancelled stream should end")


def test_heartbeat_response_headers() raises:
    """Heartbeat_sse_response carries the SSE headers."""
    var ch = SseChannel()
    var cfg = SseHeartbeatConfig(interval_ms=15000, event_name="ping")
    var resp = heartbeat_sse_response(ch, cfg)
    assert_true(resp.status == 200, "should be 200")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "should stream SSE")
    var cc = String(resp.headers.get("Cache-Control"))
    assert_true("no-cache" in cc, "should be no-cache")
    var conn = String(resp.headers.get("Connection"))
    assert_true("keep-alive" in conn, "should keep the connection alive")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_sync_sse_stream_custom_content_type() raises:
    """A non-default content_type overrides the SSE default; the
    default stays untouched (the != guard only fires for custom
    values — flipping it to == would also stamp the SSE default,
    which is already there, and would DROP a custom type).
    """

    def _produce(mut ch: SseChannel) raises:
        ch.push(SseEvent.message("hi"))

    var custom = sync_sse_stream(_produce, "application/x-ndjson")
    assert_true(
        custom.headers.get("Content-Type") == "application/x-ndjson",
        "a custom content type is stamped verbatim, got "
        + custom.headers.get("Content-Type"),
    )


def test_sse_resume_id_header_priority() raises:
    """``Last-Event-ID`` header wins over the ``lastEventId`` query.

    WHATWG § 9.2.6: a reconnecting EventSource sends the header;
    the query param is the fallback for clients/proxies that strip it.
    """
    var h = HeaderMap()
    h.set("Last-Event-ID", "from-header")
    var both = _make_req("/events?lastEventId=from-query", h^)
    assert_true(
        sse_resume_id(both) == "from-header",
        "header outranks query, got " + sse_resume_id(both),
    )
    var qonly = _make_req("/events?lastEventId=from-query")
    assert_true(
        sse_resume_id(qonly) == "from-query",
        "query fallback works, got " + sse_resume_id(qonly),
    )
    var fresh = _make_req("/events")
    assert_true(sse_resume_id(fresh) == "", "fresh connection is blank")


def test_sse_replay_buffer_capacity() raises:
    """Replay buffer: nonsense capacity clamps to 1, and the FIFO
    drops the oldest event past the bound (size never exceeds it)."""
    var clamped = SseReplayBuffer(capacity=0)
    assert_true(clamped.capacity() == 1, "capacity=0 clamps to 1")
    var buf = SseReplayBuffer(capacity=2)
    for i in range(3):
        buf.push(sse_event_with_id("e" + String(i), "payload"))
    assert_true(buf.size() == 2, "size capped at capacity")


def test_subscriber_queue_bounded() raises:
    """Subscriber queue honours the documented bound; the fullness
    check fires exactly at the cap, not before."""
    var sub = Python.dict()
    _ = sub.__setitem__("queue", value=new_subscriber_queue())
    var q = sub.get(PythonObject("queue"))
    var maxlen = Python.import_module("builtins").getattr(q, "maxlen")
    assert_true(
        Int(py=maxlen) == SSE_SUBSCRIBER_QUEUE_MAX,
        "deque maxlen is the documented bound",
    )
    assert_true(
        not subscriber_queue_full(sub),
        "an empty queue is not full",
    )
    for i in range(SSE_SUBSCRIBER_QUEUE_MAX):
        _ = q.append(PythonObject(i))
    assert_true(
        subscriber_queue_full(sub),
        "the fullness check fires at the cap",
    )

def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_bearer_ok_header")
    tests.append("test_bearer_ok_query")
    tests.append("test_bearer_ok_no_auth")
    tests.append("test_bearer_ok_unconfigured")
    tests.append("test_sse_unauthorized_response")
    tests.append("test_agent_events_unauthorized_401")
    tests.append("test_agent_events_header_ok")
    tests.append("test_agent_events_query_ok")
    tests.append("test_agent_events_wrong_token_401")
    tests.append("test_agent_events_open_when_unconfigured")
    tests.append("test_heartbeat_named_event_interval")
    tests.append("test_heartbeat_comment_mode")
    tests.append("test_heartbeat_events_flow")
    tests.append("test_heartbeat_eos_after_close")
    tests.append("test_heartbeat_cancel")
    tests.append("test_heartbeat_response_headers")
    tests.append("test_sse_resume_id_header_priority")
    tests.append("test_sse_replay_buffer_capacity")
    tests.append("test_subscriber_queue_bounded")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_bearer_ok_header":
                test_bearer_ok_header()
            if name == "test_bearer_ok_query":
                test_bearer_ok_query()
            if name == "test_bearer_ok_no_auth":
                test_bearer_ok_no_auth()
            if name == "test_bearer_ok_unconfigured":
                test_bearer_ok_unconfigured()
            if name == "test_sse_unauthorized_response":
                test_sse_unauthorized_response()
            if name == "test_agent_events_unauthorized_401":
                test_agent_events_unauthorized_401()
            if name == "test_agent_events_header_ok":
                test_agent_events_header_ok()
            if name == "test_agent_events_query_ok":
                test_agent_events_query_ok()
            if name == "test_agent_events_wrong_token_401":
                test_agent_events_wrong_token_401()
            if name == "test_agent_events_open_when_unconfigured":
                test_agent_events_open_when_unconfigured()
            if name == "test_heartbeat_named_event_interval":
                test_heartbeat_named_event_interval()
            if name == "test_heartbeat_comment_mode":
                test_heartbeat_comment_mode()
                test_sync_sse_stream_custom_content_type()
            if name == "test_heartbeat_events_flow":
                test_heartbeat_events_flow()
            if name == "test_heartbeat_eos_after_close":
                test_heartbeat_eos_after_close()
            if name == "test_heartbeat_cancel":
                test_heartbeat_cancel()
            if name == "test_heartbeat_response_headers":
                test_heartbeat_response_headers()
            if name == "test_sse_resume_id_header_priority":
                test_sse_resume_id_header_priority()
            if name == "test_sse_replay_buffer_capacity":
                test_sse_replay_buffer_capacity()
            if name == "test_subscriber_queue_bounded":
                test_subscriber_queue_bounded()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
