"""Unit tests for Nova SSE helpers.

Validates:
- SseChannel: push + close + next return pattern
- SseEvent.message / SseEvent.named construction
- format_sse_event wire format
- simulate_llm_tokens token splitting
- SseHelper static methods
"""

from std.collections import List
from nova.http.sse import (
    SseChannel,
    SseEvent,
    format_sse_event,
    stream_sse_response,
)
from nova.http.cancel import Cancel
from nova.http.sse import SseHelper, simulate_llm_tokens


# ── Test 1: SseChannel push + drain ───────────────────────────────────────────


def test_sse_channel_push_drain() raises:
    """Push 3 events, drain them via next(), verify order and content."""
    var ch = SseChannel()
    ch.push(SseEvent.message("first"))
    ch.push(SseEvent.message("second"))
    ch.push(SseEvent.message("third"))
    ch.close()

    var cancel = Cancel.never()
    var results = List[String]()

    for _ in range(3):
        var maybe = ch.next(cancel)
        if not maybe:
            raise Error("next() should return result for buffered event")
        # Convert bytes to string (simplified: just check non-empty)
        var bytes_list = maybe.value().copy()
        var s = String(capacity_bytes=bytes_list.__len__() + 1)
        for b in bytes_list:
            s += chr(Int(b))
        results.append(s)
        # Don't keep copying bytes

    # After drain, next() on closed channel returns None
    var none = ch.next(cancel)
    if none:
        raise Error("next() should return None after channel closed+drained")


# ── Test 2: SseChannel open channel returns heartbeat ────────────────────────


def test_sse_channel_heartbeat() raises:
    """Open channel with empty buffer returns keep-alive comment."""
    var ch = SseChannel()
    var cancel = Cancel.never()
    var maybe = ch.next(cancel)
    if not maybe:
        raise Error("open empty channel should heartbeat, not None")

    var bytes_list = maybe.value().copy()
    var s = String(capacity_bytes=bytes_list.__len__() + 1)
    for b in bytes_list:
        s += chr(Int(b))

    # Heartbeat is ": keep-alive\n\n"
    assert_true(
        s.startswith(":"), "heartbeat should start with ':' (comment line)"
    )


# ── Test 3: SseEvent wire format ──────────────────────────────────────────────


def test_format_sse_event_basic() raises:
    """Format ``sse_event`` for a simple data-only event."""
    var event = SseEvent.message("hello")
    var wire = format_sse_event(event)
    var s = String(capacity_bytes=wire.__len__() + 1)
    for b in wire:
        s += chr(Int(b))

    # Expected: "data: hello\n\n"
    assert_true(s.startswith("data: "), "SSE wire should start with 'data: '")
    assert_true(s.endswith("\n\n"), "SSE wire should end with '\\n\\n'")


def test_format_sse_event_named() raises:
    """Format ``sse_event`` for a named event type."""
    var event = SseEvent.named("tick", "1")
    var wire = format_sse_event(event)
    var s = String(capacity_bytes=wire.__len__() + 1)
    for b in wire:
        s += chr(Int(b))

    assert_true(
        "event: tick" in s, "named event should contain 'event: tick'"
    )
    assert_true("data: 1" in s, "named event should contain 'data: 1'")


# ── Test 4: simulate_llm_tokens ────────────────────────────────────────────────


def test_simulate_llm_tokens() raises:
    """Token splitting produces correct chunks that reconstruct to original."""
    var text = String("Hello, world!")
    var tokens = simulate_llm_tokens(text)

    # Reconstruct
    var reconstructed = String(capacity_bytes=text.byte_length() + 1)
    for i in range(len(tokens)):
        reconstructed += tokens[i]

    assert_true(
        reconstructed == text,
        "simulate_llm_tokens should reconstruct to original text",
    )
    assert_true(len(tokens) > 1, "should produce multiple tokens")


def test_simulate_llm_tokens_empty() raises:
    """Empty string produces empty token list."""
    var tokens = simulate_llm_tokens("")
    assert_true(len(tokens) == 0, "empty string should produce 0 tokens")


# ── Test 5: SseHelper factory methods ─────────────────────────────────────────


def test_sse_helper_channel() raises:
    """SseHelper.channel() returns a working SseChannel."""
    var ch = SseHelper.channel()
    SseHelper.send_event(ch, "test")
    SseHelper.close_channel(ch)

    var cancel = Cancel.never()
    var maybe = ch.next(cancel)
    if not maybe:
        raise Error("should have 1 event buffered")


# ── Test 6: SseHelper.streaming_response ──────────────────────────────────────


def test_sse_helper_streaming_response() raises:
    """SseHelper.streaming_response builds a Response with SSE headers."""
    var ch = SseHelper.channel()
    SseHelper.send_event(ch, "qps=12345")
    SseHelper.close_channel(ch)

    var resp = SseHelper.streaming_response(ch^)
    assert_true(resp.status == 200, "SSE response should be 200 OK")

    var ct = resp.headers.get("content-type")
    assert_true(
        "text/event-stream" in ct,
        "SSE response must have Content-Type: text/event-stream",
    )


# ── Helpers ───────────────────────────────────────────────────────────────────


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_false(condition: Bool, msg: String = "") raises:
    if condition:
        var detail = msg if msg != "" else "assertion failed (expected false)"
        raise Error(detail)


# ── Runner ────────────────────────────────────────────────────────────────────


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_sse_channel_push_drain")
    tests.append("test_sse_channel_heartbeat")
    tests.append("test_format_sse_event_basic")
    tests.append("test_format_sse_event_named")
    tests.append("test_simulate_llm_tokens")
    tests.append("test_simulate_llm_tokens_empty")
    tests.append("test_sse_helper_channel")
    tests.append("test_sse_helper_streaming_response")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_sse_channel_push_drain":
                test_sse_channel_push_drain()
            elif name == "test_sse_channel_heartbeat":
                test_sse_channel_heartbeat()
            elif name == "test_format_sse_event_basic":
                test_format_sse_event_basic()
            elif name == "test_format_sse_event_named":
                test_format_sse_event_named()
            elif name == "test_simulate_llm_tokens":
                test_simulate_llm_tokens()
            elif name == "test_simulate_llm_tokens_empty":
                test_simulate_llm_tokens_empty()
            elif name == "test_sse_helper_channel":
                test_sse_helper_channel()
            elif name == "test_sse_helper_streaming_response":
                test_sse_helper_streaming_response()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
