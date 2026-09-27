"""Connection-level behaviour, asserted on bytes that travelled.

``TestClient`` composes a request struct and calls the handler, so it sees
the ``Response`` the framework built — never the bytes a client receives,
and never the connection those bytes travelled on. That leaves three whole
areas with no coverage worth the name:

* **keep-alive** — whether a connection survives its first reply, whether
  the next request on it is answered, and whether two requests sent before
  any reply comes back are answered as two replies;
* **framing** — a reply ending exactly where its headers said it would, so
  the next reply on the connection starts at a predictable offset, and a
  streamed reply arriving as chunks rather than as a length;
* **the request side of the socket** — what the reactor does with a body it
  was promised and did not get, with a body framed as chunks, and with bytes
  that are not a request at all.

This file drives a forked server and reads raw bytes off a ``TcpStream``.
Nothing here is reachable from a handler, and every case below was written
against observed behaviour rather than against what HTTP says should happen.
Two have since flipped rather than merely been recorded: it used to say that
chunked request bodies were *not* decoded, and that a short body got silence
rather than a 4xx. Both were true when written and both stopped being true
upstream. They are kept as pins aimed at what we now want, so a flare bump
that takes either away arrives here as a red test instead of as silence.

Each case forks its own server on its own port so a leftover child cannot
turn a later case red.
"""

from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python

from flare.tcp import TcpStream

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.streaming import StreamingResponse
from nova.testing.check import check
from nova.testing.transport import TransportClient


# ── App under test ──────────────────────────────────────────────────────────


def _hello(req: NovaRequest) raises -> Response:
    return text("hello")


def _echo(req: NovaRequest) raises -> Response:
    return text("[" + req.body_text() + "]")


def _chunked(req: NovaRequest) raises -> Response:
    var chunks = List[String]()
    chunks.append("chunk-1\n")
    chunks.append("chunk-2\n")
    chunks.append("chunk-3\n")
    return StreamingResponse.from_iterable(chunks, content_type="text/plain")


def _app() raises -> Nova:
    var app = Nova()
    app.get("/", _hello)
    app.post("/echo", _echo)
    app.get("/chunk", _chunked)
    return app^


# ── Raw-socket plumbing ─────────────────────────────────────────────────────


def _bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    for b in s.as_bytes():
        out.append(b)
    return out^


def _text(raw: List[UInt8], lo: Int = 0, hi: Int = -1) -> String:
    """Bytes ``[lo, hi)`` as text, with CRLF made visible for messages."""
    var stop = hi if hi >= 0 else len(raw)
    var out = List[UInt8]()
    for i in range(lo, stop):
        var b = raw[i]
        if b == 13:
            out.append(92)
            out.append(114)
        elif b == 10:
            out.append(92)
            out.append(110)
        elif b >= 32 and b < 127:
            out.append(b)
        else:
            out.append(63)
    return String(unsafe_from_utf8=Span[UInt8, _](out))


def _read_or_zero(mut s: TcpStream, chunk: Pointer[UInt8, MutUntrackedOrigin]) raises -> Int:
    """One read's worth of bytes; 0 on close *or* on silence.

    Folding the timeout into "nothing arrived" is what makes a missing reply
    an assertion failure that prints what did arrive, instead of a traceback
    that says nothing about the server.
    """
    try:
        var n = s.read(chunk, 1024)
        return n if n > 0 else 0
    except:
        return 0


def _drain(mut s: TcpStream, mut buf: List[UInt8]) raises -> Int:
    var chunk = unsafe_alloc[UInt8](1024)
    var n = _read_or_zero(s, chunk)
    for i in range(n):
        buf.append(chunk.unsafe_offset(i)[])
    chunk.unsafe_free()
    return n


def _block_end(raw: List[UInt8], ordinal: Int) -> Int:
    """Index just past the ``ordinal``-th header block, or -1."""
    var seen = 0
    var i = 0
    while i + 3 < len(raw):
        if raw[i] == 13 and raw[i + 1] == 10 and raw[i + 2] == 13 and raw[i + 3] == 10:
            if seen == ordinal:
                return i + 4
            seen += 1
            i += 4
        else:
            i += 1
    return -1


def _blocks(raw: List[UInt8]) -> Int:
    var count = 0
    while _block_end(raw, count) > 0:
        count += 1
    return count


def _vis_str(s: String) -> String:
    """A already-decoded string with CRLF made visible — for failure messages."""
    var raw = List[UInt8]()
    for b in s.as_bytes():
        raw.append(b)
    return _text(raw)


def _raw_text(raw: List[UInt8], lo: Int = 0, hi: Int = -1) -> String:
    """Bytes ``[lo, hi)`` exactly as they travelled — for parsing, not printing."""
    var stop = hi if hi >= 0 else len(raw)
    var out = List[UInt8]()
    for i in range(lo, stop):
        out.append(raw[i])
    return String(unsafe_from_utf8=Span[UInt8, _](out))


def _head(raw: List[UInt8], ordinal: Int = 0) -> String:
    var end = _block_end(raw, ordinal)
    if end < 0:
        return String("")
    var lo = 0
    if ordinal > 0:
        lo = _block_end(raw, ordinal - 1)
    return _raw_text(raw, lo, end)


def _header_value(head: String, name: String) raises -> String:
    """One header's value, lower-cased, or ``""`` — no parser, no exceptions."""
    for line in head.split("\r\n"):
        var text = String(line)
        var colon = text.find(":")
        if colon <= 0:
            continue
        if String(text[byte=0:colon]).strip().lower() != name.lower():
            continue
        return String(text[byte=colon + 1:]).strip().lower()
    return String("")


def _status_of(head: String) raises -> Int:
    """Status code in a header block's first line, or 0 when unreadable."""
    var parts = head.split(" ")
    if len(parts) < 2:
        return 0
    var code = String(parts[1])
    if code.byte_length() == 0:
        return 0
    for b in code.as_bytes():
        if b < 48 or b > 57:
            return 0
    return Int(code)


def _int_or(s: String, fallback: Int = 0) raises -> Int:
    """A header value as a number, or *fallback* when it is not all digits."""
    if s.byte_length() == 0:
        return fallback
    for b in s.as_bytes():
        if b < 48 or b > 57:
            return fallback
    return Int(s)


def _body_of_first_reply(raw: List[UInt8]) raises -> String:
    """The first reply's payload — what its own ``Content-Length`` delimits.

    Escaped (CRLF visible) so callers can assert on framing itself. When the
    reply declares no length — a chunked stream — everything that followed the
    header block is the payload.
    """
    var end = _block_end(raw, 0)
    if end < 0:
        return String("")
    var declared = _int_or(_header_value(_head(raw), "Content-Length"), -1)
    var stop = len(raw)
    if declared >= 0:
        stop = end + declared
    else:
        var next_end = _block_end(raw, 1)
        if next_end > 0:
            stop = next_end
    if stop > len(raw):
        stop = len(raw)
    return _text(raw, end, stop)


def _exchange(
    port: Int,
    request: String,
    want_blocks: Int = 1,
    quiet_ms: Int = 1200,
) raises -> List[UInt8]:
    """Write *request* and read until *want_blocks* replies have gone quiet."""
    var s = TcpStream.connect("127.0.0.1", UInt16(port))
    s.set_recv_timeout(quiet_ms)
    var raw = List[UInt8]()
    s.write_all(Span[UInt8, _](_bytes(request)))
    while True:
        if _blocks(raw) >= want_blocks:
            if _drain(s, raw) == 0:
                break
            continue
        if _drain(s, raw) == 0:
            break
    return raw^


def _second_request_after_the_first(port: Int, request: String) raises -> List[UInt8]:
    """Two requests, one socket, the second written only after the first reply."""
    var s = TcpStream.connect("127.0.0.1", UInt16(port))
    s.set_recv_timeout(1200)
    var raw = List[UInt8]()
    s.write_all(Span[UInt8, _](_bytes(request)))
    while _blocks(raw) < 1:
        if _drain(s, raw) == 0:
            break
    try:
        s.write_all(Span[UInt8, _](_bytes(request)))
    except:
        return raw^
    while _blocks(raw) < 2:
        if _drain(s, raw) == 0:
            break
    return raw^


def _nap_ms(ms: Int) raises:
    """Wall-clock pause, deliberately not one of the reactor's own clocks.

    Used only to let a deadline expire. Nothing here is timing-sensitive
    below tens of milliseconds, and using Python's sleep keeps this away
    from whichever timers the case is trying to outlast.
    """
    _ = Python.evaluate("lambda s: __import__('time').sleep(s)")(
        Float64(ms) / 1000.0
    )


def _req(port: Int, method: String, target: String, headers: String = "") raises -> String:
    var out = (
        method
        + " "
        + target
        + " HTTP/1.1\r\nHost: 127.0.0.1:"
        + String(port)
        + "\r\n"
        + headers
        + "\r\n"
    )
    return out^


# ── Servers ─────────────────────────────────────────────────────────────────


def _server(base_port: Int) raises -> TransportClient:
    var app = _app()
    return TransportClient.from_app(app, base_port=base_port)


def _impatient_server(base_port: Int) raises -> TransportClient:
    """Short idle *and* short body deadlines, for the stalled-body case.

    Both shortened for the same reason: either wait runs for minutes in
    production, and a case that wanted to observe it end would mostly be
    asleep.
    """
    var app = _app()
    return TransportClient.from_app(
        app,
        base_port=base_port,
        idle_timeout_ms=400,
        read_body_timeout_ms=400,
    )


# ── Cases: keep-alive ───────────────────────────────────────────────────────


def case_http11_holds_the_connection_open() raises:
    """A reply to an HTTP/1.1 request offers to keep the connection."""
    var client = _server(9500)
    try:
        var raw = _exchange(client.port, _req(client.port, "GET", "/"))
        var head = _head(raw)
        check(_status_of(head) == 200, "the request is answered: " + _vis_str(head))
        check(
            _header_value(head, "Connection") == "keep-alive",
            "an HTTP/1.1 reply offers keep-alive, got: " + _vis_str(head),
        )
    finally:
        client.close()


def case_a_second_request_reuses_the_connection() raises:
    """The offer is honoured: the next request on the socket is answered too.

    ``TestClient`` opens a connection per exchange, so it can only ever see
    the first half of this.
    """
    var client = _server(9510)
    try:
        var raw = _second_request_after_the_first(client.port, _req(client.port, "GET", "/"))
        check(_blocks(raw) == 2, "two replies arrive on one socket, got " + _text(raw))
        check(
            _status_of(_head(raw, 1)) == 200,
            "and the second is its own answer: " + _text(raw),
        )
    finally:
        client.close()


def case_http10_closes_after_the_reply() raises:
    """HTTP/1.0 gets ``Connection: close`` and no second reply.

    The second half is the part that matters: a header is a promise, the
    socket is the performance.
    """
    var client = _server(9520)
    try:
        var port = client.port
        var raw = _second_request_after_the_first(
            port, "GET / HTTP/1.0\r\nHost: 127.0.0.1:" + String(port) + "\r\n\r\n"
        )
        check(
            _header_value(_head(raw), "Connection") == "close",
            "an HTTP/1.0 reply says close, got: " + _vis_str(_head(raw)),
        )
        check(
            _blocks(raw) == 1,
            "and no second reply follows, got " + _text(raw),
        )
    finally:
        client.close()


def case_connection_close_is_honoured() raises:
    """Asking for close gets close, even on HTTP/1.1."""
    var client = _server(9530)
    try:
        var raw = _exchange(
            client.port,
            _req(client.port, "GET", "/", "Connection: close\r\n"),
        )
        check(
            _header_value(_head(raw), "Connection") == "close",
            "a close request is answered with close, got: " + _vis_str(_head(raw)),
        )
    finally:
        client.close()


# ── Cases: framing ──────────────────────────────────────────────────────────


def case_pipelined_requests_are_answered_in_order() raises:
    """Two requests in one write get two replies, back to back and aligned.

    The alignment is the claim: the second reply starts at exactly the byte
    where the first one's ``Content-Length`` said it would end. A reply that
    wrote a payload it did not declare would push the second reply out of
    position, and no client that trusts the declared length would notice —
    which is precisely why this belongs on the socket.
    """
    var client = _server(9540)
    try:
        var port = client.port
        var first = _req(port, "GET", "/")
        var second = _req(port, "GET", "/")
        var raw = _exchange(port, first + second, want_blocks=2)
        check(_blocks(raw) == 2, "pipelining yields two replies, got " + _text(raw))

        var first_end = _block_end(raw, 0)
        var declared = _int_or(_header_value(_head(raw), "Content-Length"))
        check(declared == 5, "the first reply declares its length, got: " + _vis_str(_head(raw)))
        var second_at = _text(raw, first_end + declared, first_end + declared + 15)
        check(
            second_at.find("HTTP/1.1 200") == 0,
            "the second reply starts where the first one ended, got: " + second_at,
        )
    finally:
        client.close()


def case_a_streamed_reply_arrives_as_chunks() raises:
    """A stream is framed chunked, and the framing is the whole payload.

    Up at the handler this is "three lines of text"; on the wire it is three
    length-prefixed chunks and a terminating empty one. A reactor that forgot
    the terminator, or sized a chunk by characters instead of bytes, would
    still look correct from inside the process.
    """
    var client = _server(9550)
    try:
        var raw = _exchange(client.port, _req(client.port, "GET", "/chunk"))
        var head = _head(raw)
        check(_status_of(head) == 200, "the stream is answered: " + _vis_str(head))
        check(
            _header_value(head, "Transfer-Encoding") == "chunked",
            "a stream is framed chunked, got: " + _vis_str(head),
        )
        var body = _body_of_first_reply(raw)
        check(
            body.find("8\\r\\nchunk-1\\n\\r\\n") == 0,
            "the first chunk is length-prefixed, got: " + body,
        )
        check(
            body.find("0\\r\\n\\r\\n") == body.byte_length() - 9,
            "and the stream ends with an empty chunk, got: " + body,
        )
    finally:
        client.close()


# ── Cases: what the request side of the socket does ─────────────────────────


def case_a_chunked_request_body_is_decoded() raises:
    """``Transfer-Encoding: chunked`` is understood on the way in.

    Until 2026-09-20 it was not: the handler was called with an empty body,
    and the bytes that made up the chunked framing were then parsed as a
    *second* request on the same connection — answered 400, connection
    closed. Flare's request parser now walks the framing instead, so an
    upload with no ``Content-Length`` reaches the handler whole and leaves
    nothing behind on the socket.

    None of that lives in nova: ``nova.http.server`` re-exports flare's
    ``HttpServer``, so this case is an upstream pin — a flare bump that
    dropped chunked decoding, or one that framed by byte count instead of
    by the chunks, would otherwise be silent here. The request side has to
    agree with the connection about where a body ends; disagreement there
    is what request smuggling is made of.
    """
    var client = _server(9560)
    try:
        var port = client.port
        var raw = _exchange(
            port,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1:"
            + String(port)
            + "\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
            want_blocks=1,
        )
        check(
            _status_of(_head(raw)) == 200,
            "a chunked upload is answered 200: " + _vis_str(_head(raw)),
        )
        check(
            _body_of_first_reply(raw) == "[hello]",
            "…and the handler sees the bytes that were sent, got: "
            + _body_of_first_reply(raw),
        )
        check(
            _blocks(raw) == 1,
            "…with nothing left over to be read as a second request: "
            + _text(raw),
        )
    finally:
        client.close()


def case_a_stalled_body_is_answered_408() raises:
    """A body that never finishes is answered — 408, then the connection closes.

    ``Content-Length`` promises five bytes and three arrive. Until flare
    0.3.1 nothing came back: the wait armed the *idle* timer, so the client
    that stopped sending got to hold a connection for nova's whole idle
    window (120 s) and then learned about it only from a FIN, with no status
    code either way. A scanner does not need to send much — only to stop.

    The wait now ends in ``408 Request Timeout`` with ``Connection: close``.
    What keeps it narrow is what it still refuses to answer: a peer stalling
    inside its header block, or merely parked on keep-alive, gets silence as
    before — a request it never made cannot have timed out.

    Like the chunked case this behaviour lives in flare, so this is nova's
    pin on an upstream promise; ``pixi.toml`` holds the version that keeps
    it.
    """
    var client = _impatient_server(9570)
    try:
        var port = client.port
        var raw = _exchange(
            port,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1:"
            + String(port)
            + "\r\nContent-Length: 5\r\n\r\nhel",
            want_blocks=1,
            quiet_ms=2000,
        )
        check(
            _status_of(_head(raw)) == 408,
            "a stalled upload is answered 408, got: " + _vis_str(_head(raw)),
        )
        check(
            _header_value(_head(raw), "Connection") == "close",
            "…and the connection is closed rather than left to be reused: "
            + _vis_str(_head(raw)),
        )
    finally:
        client.close()


def case_a_kept_promise_is_served_not_refused() raises:
    """The deadline must not shorten a body that actually arrives.

    The counterpart every timeout needs: without it, tuning the wait down is
    indistinguishable from breaking uploads for clients that are merely
    slow. Same route, same shape, body complete — answered normally.
    """
    var client = _impatient_server(9571)
    try:
        var port = client.port
        var raw = _exchange(
            port,
            "POST /echo HTTP/1.1\r\nHost: 127.0.0.1:"
            + String(port)
            + "\r\nContent-Length: 5\r\n\r\nhello",
            want_blocks=1,
            quiet_ms=2000,
        )
        check(
            _status_of(_head(raw)) == 200,
            "a complete body is served, got: " + _vis_str(_head(raw)),
        )
        check(
            _body_of_first_reply(raw) == "[hello]",
            "…with the bytes that were sent: " + _body_of_first_reply(raw),
        )
    finally:
        client.close()


def case_a_parked_keepalive_is_not_answered() raises:
    """A client that merely sits there is reaped in silence, not answered.

    nova's own idle window is 120 s, and every keep-alive client in the
    world parks inside it. This peer promised nothing — answering would
    mean inventing a request in order to refuse it, and it would land on
    most real traffic rather than on scanners.

    Parked deliberately **past** the idle deadline. A probe that never lets
    a timer fire cannot tell "chose to stay quiet" from "never had occasion
    to speak"; the same case upstream survived two mutants unchanged while
    it was written that way. Once a deadline fires this server closes
    without a word, and that quiet FIN is what this asserts.

    This is nova's own guard rather than a duplicated faith in flare: the
    line that keeps most clients safe is the one that says nothing.
    """
    var app = _app()
    var client = TransportClient.from_app(
        app,
        base_port=9572,
        idle_timeout_ms=400,
        read_body_timeout_ms=400,
        keep_alive=True,
    )
    try:
        var port = client.port
        var s = TcpStream.connect("127.0.0.1", UInt16(port))
        s.set_recv_timeout(1200)
        var raw = List[UInt8]()
        s.write_all(Span[UInt8, _](_bytes(_req(port, "GET", "/"))))
        while _blocks(raw) < 1:
            if _drain(s, raw) == 0:
                break
        check(
            _status_of(_head(raw)) == 200,
            "the setup request should be served: " + _vis_str(_head(raw)),
        )
        # Nothing further is written. The idle deadline expires on its own.
        _nap_ms(1200)
        var after = List[UInt8]()
        _ = _drain(s, after)
        check(
            len(after) == 0,
            "parking on keep-alive earned an answer: " + _text(after),
        )
    finally:
        client.close()


def case_an_h2c_upgrade_is_answered_101() raises:
    """`Upgrade: h2c` is accepted on the plaintext port — both doors work.

    The gap list used to say HTTP/2 had "one and a half" entrances: prior
    knowledge worked, the upgrade handshake did not, so a client that only
    knows how to upgrade (curl without ``--http2-prior-knowledge``) stayed
    on HTTP/1.1 against a plaintext port. It now answers 101 and goes on
    speaking HTTP/2 on the same socket.

    Pinned because none of this lives here: the plaintext server is flare's
    ``HttpServer`` re-exported, so a flare bump that dropped the upgrade
    would be silent in this repo.
    """
    var client = _server(9590)
    try:
        var port = client.port
        var raw = _exchange(
            port,
            _req(
                port,
                "GET",
                "/",
                "Connection: Upgrade, HTTP2-Settings\r\nUpgrade: h2c\r\n"
                + "HTTP2-Settings: AAMAAABkAAQAAP__\r\n",
            ),
            want_blocks=1,
        )
        var head = _head(raw)
        check(
            _status_of(head) == 101,
            "an Upgrade: h2c request is answered 101, got: " + _vis_str(head),
        )
        check(
            _header_value(head, "Upgrade") == "h2c",
            "…and the reply names the protocol it switched to, got: "
            + _vis_str(head),
        )
        # What follows the blank line is already HTTP/2: frame type 0x04
        # (SETTINGS) sits at byte 3 of the 9-byte frame header.
        var body_start = _block_end(raw, 0)
        check(
            len(raw) >= body_start + 4 and raw[body_start + 3] == UInt8(4),
            "…and the bytes right after it are an HTTP/2 SETTINGS frame, got: "
            + _text(raw, body_start, body_start + 9),
        )
    finally:
        client.close()


def case_bytes_that_are_not_a_request_are_rejected() raises:
    """Garbage is a 400 and closes the connection — it is not routed."""
    var client = _server(9580)
    try:
        var raw = _exchange(client.port, "\r\n\r\n", want_blocks=1)
        check(
            _status_of(_head(raw)) == 400,
            "a request that is not one is 400, got: " + _vis_str(_head(raw)),
        )
        check(
            _header_value(_head(raw), "Connection") == "close",
            "and the connection does not survive it, got: " + _vis_str(_head(raw)),
        )
    finally:
        client.close()


def main() raises:
    case_http11_holds_the_connection_open()
    case_a_second_request_reuses_the_connection()
    case_http10_closes_after_the_reply()
    case_connection_close_is_honoured()

    case_pipelined_requests_are_answered_in_order()
    case_a_streamed_reply_arrives_as_chunks()

    case_a_chunked_request_body_is_decoded()
    case_a_stalled_body_is_answered_408()
    case_a_kept_promise_is_served_not_refused()
    case_a_parked_keepalive_is_not_answered()
    case_an_h2c_upgrade_is_answered_101()
    case_bytes_that_are_not_a_request_are_rejected()

    print("[PASS] wire protocol (12 cases)")
