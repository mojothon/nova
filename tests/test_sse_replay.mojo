"""Tests for ``nova.http.sse`` Last-Event-ID resumption helpers."""

from std.collections import List, Dict
from std.python import Python, PythonObject

from nova.http import Request
from nova.http.cancel import Cancel
from nova.http.headers import HeaderMap
from nova.http.sse import SseEvent, SseChannel, format_sse_event

from nova.core.request import NovaRequest
from nova.http.sse import (
    SseReplayBuffer,
    sse_event_with_id,
    sse_resume_id,
)


# ── Helpers ───────────────────────────────────────────────────────────────


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def assert_contains(haystack: String, needle: String, msg: String) raises:
    if haystack.find(needle) == -1:
        raise Error("FAIL: " + msg + " (missing '" + needle + "' in '" + haystack + "')")


def _bytes_to_str(bytes: List[UInt8]) raises -> String:
    var s = String(capacity_bytes=len(bytes) + 1)
    var p = bytes.unsafe_ptr()
    for i in range(len(bytes)):
        s += chr(Int(p[unsafe_offset=i]))
    return s


def _make_request(url: String, last_event_id: String = "") raises -> NovaRequest:
    var req = Request(method="GET", url=url)
    if last_event_id != "":
        var headers = HeaderMap()
        headers.set("Last-Event-ID", last_event_id)
        req.headers = headers^
    return NovaRequest(req, Dict[String, String]())


# ── Tests ─────────────────────────────────────────────────────────────────


def test_sse_event_with_id_formats_id_line() raises:
    """`sse_event_with_id` produces an event whose wire form carries id:."""
    var ev = sse_event_with_id("42", "payload")
    var wire = _bytes_to_str(format_sse_event(ev))
    assert_contains(wire, "id: 42", "wire should carry id: 42")
    assert_contains(wire, "data: payload", "wire should carry data: payload")


def test_sse_resume_id_from_header() raises:
    """`sse_resume_id` reads the Last-Event-ID header."""
    var nova_req = _make_request("/events", last_event_id="7")
    var resume = sse_resume_id(nova_req)
    assert_true(resume == "7", "should read header resume id, got '" + resume + "'")


def test_sse_resume_id_fallback_query() raises:
    """`sse_resume_id` falls back to the lastEventId query param."""
    var nova_req = _make_request("/events?lastEventId=99")
    var resume = sse_resume_id(nova_req)
    assert_true(resume == "99", "should read query resume id, got '" + resume + "'")


def test_sse_resume_id_empty_when_absent() raises:
    """`sse_resume_id` is empty on a fresh connection."""
    var nova_req = _make_request("/events")
    var resume = sse_resume_id(nova_req)
    assert_true(resume == "", "fresh connection should have empty resume id")


def test_replay_buffer_basic() raises:
    """`replay_after(id)` replays events after that id, in order."""
    var buf = SseReplayBuffer(capacity=10)
    buf.push(sse_event_with_id("1", "a"))
    buf.push(sse_event_with_id("2", "b"))
    buf.push(sse_event_with_id("3", "c"))
    assert_true(buf.size() == 3, "buffer should hold 3 events")

    var ch = SseChannel()
    buf.replay_after("1", ch)
    var e1 = ch.next(Cancel.never())
    var e2 = ch.next(Cancel.never())
    assert_true(e1 is not None, "first replayed event should exist")
    assert_true(e2 is not None, "second replayed event should exist")
    assert_contains(
        _bytes_to_str(e1.value()), "data: b", "first replay should be 'b'"
    )
    assert_contains(
        _bytes_to_str(e2.value()), "data: c", "second replay should be 'c'"
    )
    ch.close()
    var e3 = ch.next(Cancel.never())
    assert_true(e3 is None, "no events should remain after replay")


def test_replay_buffer_full_catchup_on_unknown_id() raises:
    """An unknown/expired resume id triggers best-effort full catch-up."""
    var buf = SseReplayBuffer(capacity=10)
    buf.push(sse_event_with_id("1", "a"))
    buf.push(sse_event_with_id("2", "b"))
    var ch = SseChannel()
    buf.replay_after("9999", ch)
    var e1 = ch.next(Cancel.never())
    var e2 = ch.next(Cancel.never())
    assert_true(e1 is not None, "catch-up should replay first buffered event")
    assert_true(e2 is not None, "catch-up should replay second buffered event")
    assert_contains(
        _bytes_to_str(e1.value()), "data: a", "full catch-up starts at oldest"
    )


def test_replay_buffer_empty_resume_replays_nothing() raises:
    """A fresh connection (empty resume id) replays nothing."""
    var buf = SseReplayBuffer(capacity=10)
    buf.push(sse_event_with_id("1", "a"))
    var ch = SseChannel()
    buf.replay_after("", ch)
    var e1 = ch.next(Cancel.never())
    assert_true(e1 is not None, "fresh connection should not receive replay")
    assert_contains(
        _bytes_to_str(e1.value()), "keep-alive",
        "empty replay yields only a heartbeat comment",
    )


def test_replay_buffer_ignores_idless_events() raises:
    """Events without an id are never buffered."""
    var buf = SseReplayBuffer(capacity=10)
    buf.push(SseEvent.message("no-id-event"))
    assert_true(buf.size() == 0, "id-less events should be skipped")
    buf.push(sse_event_with_id("1", "a"))
    assert_true(buf.size() == 1, "id-carrying events should be buffered")


def test_replay_buffer_capacity_drops_oldest() raises:
    """Over capacity, the oldest events fall off first."""
    var buf = SseReplayBuffer(capacity=2)
    buf.push(sse_event_with_id("1", "a"))
    buf.push(sse_event_with_id("2", "b"))
    buf.push(sse_event_with_id("3", "c"))
    assert_true(buf.size() == 2, "buffer should be capped at capacity")
    # "1" already fell off → replay_after("1") does full catch-up of 2,3
    var ch = SseChannel()
    buf.replay_after("1", ch)
    var e1 = ch.next(Cancel.never())
    assert_contains(
        _bytes_to_str(e1.value()), "data: b", "oldest ('a') should have fallen off"
    )


# ── Test runner ───────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_sse_event_with_id_formats_id_line")
    tests.append("test_sse_resume_id_from_header")
    tests.append("test_sse_resume_id_fallback_query")
    tests.append("test_sse_resume_id_empty_when_absent")
    tests.append("test_replay_buffer_basic")
    tests.append("test_replay_buffer_full_catchup_on_unknown_id")
    tests.append("test_replay_buffer_empty_resume_replays_nothing")
    tests.append("test_replay_buffer_ignores_idless_events")
    tests.append("test_replay_buffer_capacity_drops_oldest")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_sse_event_with_id_formats_id_line":
                test_sse_event_with_id_formats_id_line()
            if name == "test_sse_resume_id_from_header":
                test_sse_resume_id_from_header()
            if name == "test_sse_resume_id_fallback_query":
                test_sse_resume_id_fallback_query()
            if name == "test_sse_resume_id_empty_when_absent":
                test_sse_resume_id_empty_when_absent()
            if name == "test_replay_buffer_basic":
                test_replay_buffer_basic()
            if name == "test_replay_buffer_full_catchup_on_unknown_id":
                test_replay_buffer_full_catchup_on_unknown_id()
            if name == "test_replay_buffer_empty_resume_replays_nothing":
                test_replay_buffer_empty_resume_replays_nothing()
            if name == "test_replay_buffer_ignores_idless_events":
                test_replay_buffer_ignores_idless_events()
            if name == "test_replay_buffer_capacity_drops_oldest":
                test_replay_buffer_capacity_drops_oldest()
            passed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))

    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
