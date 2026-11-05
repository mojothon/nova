"""Tests for streaming responses — background producers, NDJSON, chunked.

Covers the additions in ``nova.http.streaming`` (PLAN #21 / strategy
A3 — Streaming Response 增强):

- ``ndjson_response`` — one-shot ``application/x-ndjson`` responses:
  one JSON document per line, correct Content-Type.
- ``BackgroundStreamSource`` — chunk source drained from a Python
  queue: producer-thread frames arrive in order, empty-queue +
  live-thread yields a keep-alive frame, end-of-stream when the
  producer finishes, cancellation ends immediately.
- ``background_stream_response`` — real background streaming (handler
  returns immediately; daemon thread fills the queue).
- ``StreamingResponse`` — builder unifying iterable / ndjson /
  background producers.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http.cancel import Cancel, CancelCell, CancelReason

from nova.http.streaming import (
    BackgroundStreamSource,
    background_stream_response,
    ndjson_response,
    StreamingResponse,
)


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def _bytes_to_str(bytes: List[UInt8]) raises -> String:
    """Convert raw bytes to a String (byte-exact; ASCII-safe)."""
    var s = String(capacity_bytes=len(bytes) + 1)
    var p = bytes.unsafe_ptr()
    for i in range(len(bytes)):
        s += chr(Int(p.unsafe_offset(i)[]))
    return s^


def _new_queue(maxsize: Int) raises -> PythonObject:
    """Create a Python ``queue.Queue``."""
    var q = Python.import_module("queue")
    return q.Queue(maxsize=Python.int(maxsize))


def _sleep(seconds: Float64) raises:
    """Block the test thread for *seconds* (wall clock)."""
    var tm = Python.import_module("time")
    _ = Python.evaluate("lambda t, s: t.sleep(s)")(tm, PythonObject(seconds))


def _start_thread(target: PythonObject) raises -> PythonObject:
    """Start a daemon thread with the given target and return it."""
    var threading = Python.import_module("threading")
    var t = threading.Thread(target=target, daemon=True)
    _ = Python.evaluate("lambda th: th.start()")(t)
    return t


# ══════════════════════════════════════════════════════════════════════════════
# NDJSON — ndjson_response
# ══════════════════════════════════════════════════════════════════════════════


def test_ndjson_two_lines() raises:
    """Two JSON documents → one per line, trailing newline, ndjson type."""
    var items = List[String]()
    items.append('{"seq":1,"ok":true}')
    items.append('{"seq":2,"ok":false}')
    var resp = ndjson_response(items)
    assert_true(resp.status == 200, "should be 200")
    var text = _bytes_to_str(resp.body)
    assert_true(
        text == '{"seq":1,"ok":true}\n{"seq":2,"ok":false}\n',
        "each item on its own line with trailing newline",
    )
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("application/x-ndjson" in ct, "ndjson content type")
    var cc = String(resp.headers.get("Cache-Control"))
    assert_true("no-cache" in cc, "streaming feeds should be no-cache")


def test_ndjson_single_line() raises:
    """Single document still gets a trailing newline."""
    var items = List[String]()
    items.append('{"a":1}')
    var resp = ndjson_response(items)
    var text = _bytes_to_str(resp.body)
    assert_true(text == '{"a":1}\n', "single line ends with newline")


def test_ndjson_empty() raises:
    """Empty input → empty body but correct content type."""
    var items = List[String]()
    var resp = ndjson_response(items)
    assert_true(len(resp.body) == 0, "no items → empty body")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("application/x-ndjson" in ct, "content type still set")


# ══════════════════════════════════════════════════════════════════════════════
# BackgroundStreamSource — queue draining semantics
# ══════════════════════════════════════════════════════════════════════════════


def test_source_thread_frames_in_order() raises:
    """Producer-thread frames arrive in order, then end-of-stream."""
    var producer = Python.evaluate("lambda put: (put(b'one'), put(b'two'), put(b'three'))")
    var q = _new_queue(8)
    var target = Python.evaluate("lambda p, qq: (lambda: p(qq.put))")(producer, q)
    var t = _start_thread(target)
    var src = BackgroundStreamSource(q, t, "\n")
    var cancel = Cancel.never()

    var got = List[String]()
    var guard = 0
    while guard < 200:
        var f = src.next(cancel)
        if not f:
            break
        got.append(_bytes_to_str(f.value().copy()))
        guard += 1
    assert_true(len(got) >= 3, "all producer frames must arrive")
    assert_true(got[0] == "one" and got[1] == "two" and got[2] == "three",
                "frames in wire order")


def test_source_keepalive_while_producer_busy() raises:
    """Empty queue + live thread → keep-alive frame, not EOS."""
    var producer = Python.evaluate(
        "lambda put: (__import__('time').sleep(0.3), put(b'late'))"
    )
    var q = _new_queue(8)
    var target = Python.evaluate("lambda p, qq: (lambda: p(qq.put))")(producer, q)
    var t = _start_thread(target)
    var src = BackgroundStreamSource(q, t, "\n")
    var cancel = Cancel.never()

    var f1 = src.next(cancel)
    if not f1:
        raise Error("empty queue + live producer should yield keep-alive")
    assert_true(_bytes_to_str(f1.value().copy()) == "\n", "keep-alive frame")

    # Let the producer finish (its 0.3s sleep) before draining the queue.
    _sleep(0.5)

    var got = List[String]()
    var guard = 0
    while guard < 400:
        var f = src.next(cancel)
        if not f:
            break
        got.append(_bytes_to_str(f.value().copy()))
        guard += 1
    var has_late = False
    for i in range(len(got)):
        if got[i] == "late":
            has_late = True
    assert_true(has_late, "producer data must arrive after keep-alive")


def test_source_eos_no_thread() raises:
    """Eagerly queued iterable (no thread): empty queue ⇒ end-of-stream."""
    var q = _new_queue(-1)
    var _put = Python.evaluate("lambda qq, v: qq.put(v)")
    var x_bytes = Python.evaluate("lambda: b'x'")()
    _ = _put(q, x_bytes)
    var no_thread = Python.evaluate("lambda: None")()
    var src = BackgroundStreamSource(q, no_thread, "\n")
    var cancel = Cancel.never()

    var f1 = src.next(cancel)
    if not f1:
        raise Error("queued frame should be yielded")
    assert_true(_bytes_to_str(f1.value().copy()) == "x", "queued frame content")
    var f2 = src.next(cancel)
    assert_true(not f2, "empty queue without thread → EOS")


def test_source_cancel() raises:
    """A cancelled stream ends immediately."""
    var cell = CancelCell()
    var q = _new_queue(4)
    var no_thread = Python.evaluate("lambda: None")()
    var src = BackgroundStreamSource(q, no_thread, "\n")
    var cancel = cell.handle()
    cell.flip(CancelReason.PEER_CLOSED)
    var f = src.next(cancel)
    assert_true(not f, "cancelled stream should end")


def test_source_str_chunk_utf8() raises:
    """A ``str`` chunk is read as UTF-8 rather than rejected.

    ``_py_bytes_to_list`` asks for the ``bytes`` buffer first and falls
    back to ``PyUnicode_AsUTF8AndSize``.  The fallback is what lets
    non-ASCII text through byte-exact — the old per-byte ``x[i]`` loop
    could only ever yield single-byte content.
    """
    var q = _new_queue(-1)
    _ = q.put(PythonObject("中文 abc"))
    var no_thread = Python.evaluate("lambda: None")()
    var src = BackgroundStreamSource(q, no_thread, "\n")
    var f = src.next(Cancel.never())
    if not f:
        raise Error("a str chunk should still be yielded")
    var raw = f.value().copy()
    assert_true(len(raw) == 10, "中文 abc is 10 UTF-8 bytes, not 6 characters")
    # 中 文 <space> a b c — the exact UTF-8 encoding, byte for byte.
    var want = List[UInt8](capacity=10)
    want.append(0xE4)
    want.append(0xB8)
    want.append(0xAD)
    want.append(0xE6)
    want.append(0x96)
    want.append(0x87)
    want.append(0x20)
    want.append(0x61)
    want.append(0x62)
    want.append(0x63)
    var same = True
    for i in range(len(want)):
        if raw[i] != want[i]:
            same = False
    assert_true(same, "multibyte text survives as raw UTF-8, not recoded")


# ══════════════════════════════════════════════════════════════════════════════
# background_stream_response — response-level
# ══════════════════════════════════════════════════════════════════════════════


def test_background_stream_headers() raises:
    """Background stream carries SSE-style headers."""
    var producer = Python.evaluate("lambda put: (put(b'x'), put(b'y'))")
    var resp = background_stream_response(producer)
    assert_true(resp.status == 200, "should be 200")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "default SSE content type")
    var cc = String(resp.headers.get("Cache-Control"))
    assert_true("no-cache" in cc, "should be no-cache")
    var conn = String(resp.headers.get("Connection"))
    assert_true("keep-alive" in conn, "should keep the connection alive")


def test_background_stream_ndjson_type() raises:
    """Background stream honours an explicit content type (NDJSON)."""
    var producer = Python.evaluate("lambda put: (put(b'{}'),)")
    var resp = background_stream_response(
        producer, content_type="application/x-ndjson",
    )
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("application/x-ndjson" in ct, "ndjson content type passthrough")


def test_background_stream_bounded_queue() raises:
    """A bounded queue accepts all frames (slow drain stalls producer)."""
    var producer = Python.evaluate(
        "lambda put: [put(__import__('os').urandom(4)) for _ in range(50)]"
    )
    var q = _new_queue(2)  # tiny buffer — exercises backpressure path
    var target = Python.evaluate("lambda p, qq: (lambda: p(qq.put))")(producer, q)
    var t = _start_thread(target)
    var src = BackgroundStreamSource(q, t, "\n")
    var cancel = Cancel.never()

    var count = 0
    var guard = 0
    while guard < 2000:
        var f = src.next(cancel)
        if not f:
            break
        count += 1
        guard += 1
    assert_true(count >= 50, "all 50 frames must drain through a tiny queue")


def _put_two_producer(log: PythonObject, th: PythonObject) raises -> PythonObject:
    """A producer that records how far it got: ``['one', 'two']``.

    It also hands back its own thread, which is what separates the two
    failure modes on a saturated queue.  A producer that *gave up* is
    dead; one that is still *blocking* on ``put`` is alive.  Counting
    markers alone cannot tell them apart — both stop at ``'one'`` — so
    without the thread this pin would pass even if ``put_timeout_s``
    were ignored entirely.
    """
    return Python.evaluate(
        "lambda log, th: (lambda put: ("
        "th.append(__import__('threading').current_thread()),"
        " put(b'a'), log.append('one'),"
        " put(b'b'), log.append('two')))"
    )(log, th)


def test_background_stream_put_timeout_completes() raises:
    """``put_timeout_s`` does not disturb the happy path.

    The producer's ``put`` is a ``functools.partial`` now instead of a
    compiled Python lambda — this pins that the bound timeout still
    delivers everything when the queue has room.
    """
    var log = Python.evaluate("lambda: []")()
    var th = Python.evaluate("lambda: []")()
    var resp = background_stream_response(
        _put_two_producer(log, th), buffer_size=4, put_timeout_s=0.5,
    )
    assert_true(resp.status == 200, "should be 200")
    _sleep(0.4)
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(log)))
    assert_true(n == 2, "roomy queue with a timeout: both puts land")


def test_background_stream_put_timeout_bounds_block() raises:
    """A saturated queue raises ``Full`` instead of blocking forever.

    The point of ``put_timeout_s``: a long-lived producer gets to notice
    a consumer that stopped reading and exit, rather than wedging a
    thread on ``put`` for the life of the process.
    """
    var log = Python.evaluate("lambda: []")()
    var th = Python.evaluate("lambda: []")()
    _ = background_stream_response(
        _put_two_producer(log, th), buffer_size=1, put_timeout_s=0.05,
    )
    _sleep(0.6)
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(log)))
    assert_true(
        n == 1,
        "saturated queue with a timeout: the second put raises Full, so "
        "'two' is never logged",
    )
    var alive = Python.evaluate("lambda l: int(l[0].is_alive())")(th)
    assert_true(
        Int(py=Python.int(alive)) == 0,
        "and the producer thread is gone — it gave up instead of blocking "
        "forever on a consumer that stopped reading",
    )


# ══════════════════════════════════════════════════════════════════════════════
# StreamingResponse builder
# ══════════════════════════════════════════════════════════════════════════════


def test_streaming_from_ndjson() raises:
    """StreamingResponse.from_ndjson mirrors ndjson_response."""
    var items = List[String]()
    items.append('{"k":1}')
    var resp = StreamingResponse.from_ndjson(items)
    assert_true(resp.status == 200, "should be 200")
    var text = _bytes_to_str(resp.body)
    assert_true(text == '{"k":1}\n', "ndjson body")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("application/x-ndjson" in ct, "ndjson content type")


def test_streaming_from_iterable_headers() raises:
    """StreamingResponse.from_iterable sets the requested content type."""
    var chunks = List[String]()
    chunks.append("chunk-one")
    chunks.append("chunk-two")
    var resp = StreamingResponse.from_iterable(chunks, content_type="text/plain")
    assert_true(resp.status == 200, "should be 200")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/plain" in ct, "iterable content type")


def test_streaming_from_background_headers() raises:
    """StreamingResponse.from_background delegates to the background path."""
    var producer = Python.evaluate("lambda put: (put(b'a'),)")
    var resp = StreamingResponse.from_background(producer)
    assert_true(resp.status == 200, "should be 200")
    var ct = String(resp.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "default SSE content type")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_ndjson_two_lines")
    tests.append("test_ndjson_single_line")
    tests.append("test_ndjson_empty")
    tests.append("test_source_thread_frames_in_order")
    tests.append("test_source_keepalive_while_producer_busy")
    tests.append("test_source_eos_no_thread")
    tests.append("test_source_cancel")
    tests.append("test_source_str_chunk_utf8")
    tests.append("test_background_stream_headers")
    tests.append("test_background_stream_ndjson_type")
    tests.append("test_background_stream_bounded_queue")
    tests.append("test_background_stream_put_timeout_completes")
    tests.append("test_background_stream_put_timeout_bounds_block")
    tests.append("test_streaming_from_ndjson")
    tests.append("test_streaming_from_iterable_headers")
    tests.append("test_streaming_from_background_headers")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_ndjson_two_lines":
                test_ndjson_two_lines()
            if name == "test_ndjson_single_line":
                test_ndjson_single_line()
            if name == "test_ndjson_empty":
                test_ndjson_empty()
            if name == "test_source_thread_frames_in_order":
                test_source_thread_frames_in_order()
            if name == "test_source_keepalive_while_producer_busy":
                test_source_keepalive_while_producer_busy()
            if name == "test_source_eos_no_thread":
                test_source_eos_no_thread()
            if name == "test_source_cancel":
                test_source_cancel()
            if name == "test_source_str_chunk_utf8":
                test_source_str_chunk_utf8()
            if name == "test_background_stream_headers":
                test_background_stream_headers()
            if name == "test_background_stream_ndjson_type":
                test_background_stream_ndjson_type()
            if name == "test_background_stream_bounded_queue":
                test_background_stream_bounded_queue()
            if name == "test_background_stream_put_timeout_completes":
                test_background_stream_put_timeout_completes()
            if name == "test_background_stream_put_timeout_bounds_block":
                test_background_stream_put_timeout_bounds_block()
            if name == "test_streaming_from_ndjson":
                test_streaming_from_ndjson()
            if name == "test_streaming_from_iterable_headers":
                test_streaming_from_iterable_headers()
            if name == "test_streaming_from_background_headers":
                test_streaming_from_background_headers()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
