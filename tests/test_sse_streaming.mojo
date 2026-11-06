"""Tests for Nova SSE streaming enhancements.

NOTE (2026-08-18): the compositor closures (``sync_sse_stream`` /
``StreamingResponse.from_producer`` / ``nova_sse_stream``) take
``def(...) raises thin -> ...`` parameters, so module-level functions now
convert directly and are unit tested here.
NOTE (2026-09-04): ``background_sse_stream`` was renamed
``sync_sse_stream`` (1.0.0) — it never ran a background thread.

Remaining limitation:
- ``nova_sse_stream`` needs a ``NovaRequest``, which requires a
  ``flare.http.Request`` — it cannot be constructed standalone, so that
  entry point stays integration-tested via TestClient HTTP conversations.

Validates (unit):
- StreamingResponse.from_iterable
- simulate_llm_tokens
- sync_sse_stream / StreamingResponse.from_producer with direct
  module-level producers
"""

from std.collections import List
from std.python import PythonObject

from nova.http.sse import (
    SSE_SUBSCRIBER_QUEUE_MAX,
    SseChannel, SseEvent,
    new_subscriber_queue,
    sync_sse_stream,
    StreamingResponse, simulate_llm_tokens,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Test 1: StreamingResponse.from_iterable
# ══════════════════════════════════════════════════════════════════════════════


def test_from_iterable_basic() raises:
    """From_iterable creates a response with custom content-type."""
    var chunks = List[String]()
    chunks.append("line1")
    chunks.append("line2")
    chunks.append("line3")

    var resp = StreamingResponse.from_iterable(chunks, content_type="text/csv")
    assert_true(resp.status == 200, "Streaming response should return 200")
    var ct = resp.headers.get("content-type")
    assert_true("text/csv" in ct, "Content-Type should be text/csv")


def test_from_iterable_empty() raises:
    """From_iterable with empty list produces empty response."""
    var chunks = List[String]()
    var resp = StreamingResponse.from_iterable(chunks, content_type="text/plain")
    assert_true(resp.status == 200, "Empty streaming response should return 200")


def test_from_iterable_sse_default() raises:
    """From_iterable defaults to text/plain content type."""
    var chunks = List[String]()
    chunks.append("data: hello")
    var resp = StreamingResponse.from_iterable(chunks)
    var ct = resp.headers.get("content-type")
    assert_true("text/plain" in ct, "Default should be text/plain")


def test_from_iterable_large() raises:
    """From_iterable handles many chunks."""
    var chunks = List[String]()
    for i in range(100):
        var s = "chunk " + String(i)
        chunks.append(s)
    var resp = StreamingResponse.from_iterable(chunks, content_type="text/plain")
    assert_true(resp.status == 200, "Large streaming response should return 200")


# ══════════════════════════════════════════════════════════════════════════════
# Test 2: simulate_llm_tokens
# ══════════════════════════════════════════════════════════════════════════════


def test_simulate_llm_tokens_basic() raises:
    """Simulate_llm_tokens splits text into chunks and reconstructs."""
    var tokens = simulate_llm_tokens("Hello")
    assert_true(len(tokens) > 1, "Should produce multiple tokens")
    # Verify concatenation restores original
    var full: String = ""
    for i in range(len(tokens)):
        full += tokens[i]
    assert_true(full == "Hello", "Tokens should concatenate to original")


def test_simulate_llm_tokens_empty() raises:
    """Empty string returns empty token list."""
    var tokens = simulate_llm_tokens("")
    assert_true(len(tokens) == 0, "Empty input gives empty tokens")


def test_simulate_llm_tokens_single_char() raises:
    """Single character produces one token."""
    var tokens = simulate_llm_tokens("a")
    assert_true(len(tokens) == 1, "Single char should produce 1 token")
    assert_true(tokens[0] == "a", "Token should be the char itself")


def test_simulate_llm_tokens_ascii_long() raises:
    """Longer ASCII text splits and reconstructs correctly."""
    var text = "The quick brown fox jumps over the lazy dog"
    var tokens = simulate_llm_tokens(text)
    assert_true(len(tokens) > 1, "Should produce multiple tokens")
    var full: String = ""
    for i in range(len(tokens)):
        full += tokens[i]
    assert_true(full == text, "Tokens should reconstruct to original")


# ══════════════════════════════════════════════════════════════════════════════
# Test 3: Constructor smoke tests (no function-ref conversion needed)
# ══════════════════════════════════════════════════════════════════════════════


def test_sse_channel_streaming_integration() raises:
    """Verify SseChannel + Response composition works for streaming."""
    var ch = SseChannel()
    ch.push(SseEvent.message("event1"))
    ch.push(SseEvent.message("event2"))
    ch.close()

    from nova.http.sse import stream_sse_response
    var resp = stream_sse_response(ch^)
    assert_true(resp.status == 200, "stream_sse_response should return 200")
    var ct = resp.headers.get("content-type")
    assert_true("text/event-stream" in ct, "Should have SSE content-type")
    var cc = resp.headers.get("cache-control")
    assert_true("no-cache" in cc, "Should have no-cache")


# ══════════════════════════════════════════════════════════════════════════════
# Test 4: Direct producers into sync_sse_stream / from_producer
# ══════════════════════════════════════════════════════════════════════════════
# Module-level functions convert to the `def(...) raises thin -> ...` closure
# parameters (unlocked 2026-08-18 by the raises-thin signature fix).


def producer_two_events(mut ch: SseChannel) raises:
    """Push two events then close."""
    ch.push(SseEvent.message("alpha"))
    ch.push(SseEvent.message("beta"))
    ch.close()


def producer_empty(mut ch: SseChannel) raises:
    """Close immediately (bounded empty stream)."""
    ch.close()


def test_sync_sse_stream_direct() raises:
    """A module-level fn passes directly to sync_sse_stream."""
    var resp = sync_sse_stream(producer_two_events)
    assert_true(resp.status == 200, "should be 200")
    var ct = resp.headers.get("content-type")
    assert_true("text/event-stream" in ct, "Should be SSE content type: " + ct)
    var cc = resp.headers.get("cache-control")
    assert_true("no-cache" in cc, "Should have no-cache")


def test_sync_sse_stream_custom_ct() raises:
    """Content-type override is honored with a direct producer."""
    var resp = sync_sse_stream(
        producer_empty, content_type="application/octet-stream"
    )
    assert_true(resp.status == 200, "should be 200")
    var ct = resp.headers.get("content-type")
    assert_true("application/octet-stream" in ct, "Custom content type: " + ct)


def test_from_producer_direct() raises:
    """A module-level fn passes directly to StreamingResponse.from_producer."""
    var resp = StreamingResponse.from_producer(
        producer_two_events, content_type="text/event-stream"
    )
    assert_true(resp.status == 200, "should be 200")
    var ct = resp.headers.get("content-type")
    assert_true("text/event-stream" in ct, "Should be SSE content type: " + ct)


def test_subscriber_queue_is_bounded() raises:
    """A stalled subscriber drops the OLDEST frame; the queue never grows.

    The agent (``agent/http_events.mojo``) and MCP session
    (``mcp/session.mojo``) sources used unbounded ``list()`` queues, so
    one wedged client could hold every frame forever — the graphql channel
    already used a bounded ``queue.Queue``.  Drop-oldest keeps the newest
    frames, which is the honest trade: a gap in a live feed beats an OOM.
    """
    var q = new_subscriber_queue()
    var total = SSE_SUBSCRIBER_QUEUE_MAX + 10
    for i in range(total):
        _ = q.append(PythonObject("frame-" + String(i)))
    assert_true(
        Int(py=q.__len__()) == SSE_SUBSCRIBER_QUEUE_MAX,
        "queue exceeded its bound: " + String(Int(py=q.__len__())),
    )
    assert_true(
        String(q.__getitem__(PythonObject(0))) == "frame-10",
        "oldest frames were not dropped",
    )
    assert_true(
        String(q.__getitem__(PythonObject(SSE_SUBSCRIBER_QUEUE_MAX - 1)))
        == "frame-" + String(total - 1),
        "newest frame was not kept",
    )


def test_subscriber_queue_pops_in_order() raises:
    """``popleft`` drains FIFO — the call both drain loops now make.

    They used ``list.pop(0)``; on a ``deque`` that raises TypeError, so
    the drain path is pinned here rather than only through an HTTP
    integration test that might not touch a non-empty queue.
    """
    var q = new_subscriber_queue()
    for i in range(3):
        _ = q.append(PythonObject("f" + String(i)))
    assert_true(String(q.popleft()) == "f0", "first frame out of order")
    assert_true(String(q.popleft()) == "f1", "second frame out of order")
    assert_true(Int(py=q.__len__()) == 1, "popleft did not shrink the queue")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_from_iterable_basic")
    tests.append("test_from_iterable_empty")
    tests.append("test_from_iterable_sse_default")
    tests.append("test_from_iterable_large")
    tests.append("test_simulate_llm_tokens_basic")
    tests.append("test_simulate_llm_tokens_empty")
    tests.append("test_simulate_llm_tokens_single_char")
    tests.append("test_simulate_llm_tokens_ascii_long")
    tests.append("test_sse_channel_streaming_integration")
    tests.append("test_sync_sse_stream_direct")
    tests.append("test_sync_sse_stream_custom_ct")
    tests.append("test_from_producer_direct")
    tests.append("test_subscriber_queue_is_bounded")
    tests.append("test_subscriber_queue_pops_in_order")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_from_iterable_basic":
                test_from_iterable_basic()
            if name == "test_from_iterable_empty":
                test_from_iterable_empty()
            if name == "test_from_iterable_sse_default":
                test_from_iterable_sse_default()
            if name == "test_from_iterable_large":
                test_from_iterable_large()
            if name == "test_simulate_llm_tokens_basic":
                test_simulate_llm_tokens_basic()
            if name == "test_simulate_llm_tokens_empty":
                test_simulate_llm_tokens_empty()
            if name == "test_simulate_llm_tokens_single_char":
                test_simulate_llm_tokens_single_char()
            if name == "test_simulate_llm_tokens_ascii_long":
                test_simulate_llm_tokens_ascii_long()
            if name == "test_sse_channel_streaming_integration":
                test_sse_channel_streaming_integration()
            if name == "test_sync_sse_stream_direct":
                test_sync_sse_stream_direct()
            if name == "test_sync_sse_stream_custom_ct":
                test_sync_sse_stream_custom_ct()
            if name == "test_from_producer_direct":
                test_from_producer_direct()
            if name == "test_subscriber_queue_is_bounded":
                test_subscriber_queue_is_bounded()
            if name == "test_subscriber_queue_pops_in_order":
                test_subscriber_queue_pops_in_order()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
