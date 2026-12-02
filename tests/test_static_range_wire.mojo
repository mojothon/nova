"""Range, revalidation and HEAD answers — asserted on the socket, not in memory.

Every other static-file case in this suite runs against ``TestClient``, whose
seam sits *inside* the handler: it sees the ``Response`` the framework built,
not the bytes a client would actually receive. That hides exactly the class of
bug we shipped twice already — a status that is right while the framing around
it is wrong.

So this file drives a forked server over a real socket and reads replies back
off the wire. It locks four things the in-process view could not:

* a 206/304/416 carries the payload RFC 9110 says it carries — a slice, nothing,
  nothing — with a ``Content-Length`` that agrees with what travelled;
* every reply weighs exactly its header block plus the payload it declared:
  bytes written past that boundary are invisible to a client that stops where
  the headers told it to, and on a keep-alive connection they become the front
  of the next reply;
* HEAD answers with GET's headers and **no** payload (§9.3.2);
* compression never touches a response whose ``Content-Range`` describes the
  *uncompressed* representation — gzip would leave that header pointing at
  bytes that are no longer there.

The fourth bullet — every reply weighs exactly what it declared — is what the
``_check_reply_is_exactly_its_declared_bytes`` cases exist for, and it is worth
being precise about why the client-level cases cannot carry it: the client
reads exactly the bytes a reply declared, so "declared 5, sent 10" and
"declared 5, sent 5" are the same parsed response. Only the socket can tell
them apart.

Today, nothing reachable from a handler produces that difference, which the
mutations for these cases established by accident: the reactor re-frames
``Content-Length`` from the payload it is handed, so making the 206 send the
whole file (while declaring the slice's length) gets you a reply that
*announces* ten bytes — caught by the client-level case first. It only honours
a handler's declared length when there is no payload at all, which is why HEAD
could leak bytes six commits ago and why nothing else here can.

These cases therefore stand against the two ways that stops being true:

* the client learning RFC 9110 §6.1's rule that ``204``/``304``/``1xx`` end at
  their header block — a correct and desirable optimisation that would turn
  every ``len(body) == 0`` above into an assertion about nothing, all at once;
* flare changing its length policy. It changed it once already (build 3), in
  the direction of trusting what the handler declared.

The compression cases use a hand-written 206 route rather than a mounted file:
the middleware's job is to leave a partial response alone whoever built it, and
a route states that with no ``StaticFiles`` in the picture. (Static mounts do
travel the chain now — ``case_head_through_the_middleware_chain_...`` below
exercises that side.)

The HEAD cases are hand-rolled sockets on purpose. ``TransportClient`` stops
reading at the header block for a HEAD reply, which is what a HEAD reply is —
so from up there a server that went on to write the file's bytes looks exactly
like one that did not. Only a socket can be asked what actually arrived.
"""

from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject

from flare.tcp import TcpStream

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.static import StaticFiles
from nova.middlewares import CompressionMiddleware
from nova.testing.check import check
from nova.testing.transport import TransportClient


comptime FIXTURE_DIR = "/tmp/nova_static_wire_test"
comptime FIXTURE_BODY = "0123456789"
comptime PART_BYTES = 200
comptime BIG_BYTES = 4096


# ── Cases ────────────────────────────────────────────────────────


def case_wire_206_carries_only_the_slice() raises:
    """A partial answer is the slice, labelled, with a length to match."""
    var client = _static_client()
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=0-4"))
    check(r.status == 206, "a satisfiable range is 206, got " + String(r.status))
    check(String(r.header("Content-Range")) == "bytes 0-4/10", "Content-Range names the slice")
    check(String(r.header("Content-Length")) == "5", "Content-Length agrees with the payload")
    check(String(r.text()) == "01234", "the slice and nothing else came back")
    client.close()


def case_wire_416_carries_no_payload() raises:
    """Past EOF is an empty body plus a range that says how much there is."""
    var client = _static_client()
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=50-60"))
    check(r.status == 416, "past EOF is 416, got " + String(r.status))
    check(String(r.header("Content-Range")) == "bytes */10", "Content-Range is */size")
    check(len(r.body) == 0, "no bytes travel with a 416")
    client.close()


def case_wire_304_travels_empty() raises:
    """A revalidation hit saves bandwidth — which means it really is empty."""
    var client = _static_client()
    var etag = String(client.request("GET", "/static/blob.txt").header("ETag"))
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("If-None-Match", etag))
    check(r.status == 304, "a matching validator is 304, got " + String(r.status))
    check(len(r.body) == 0, "no bytes travel with a 304")
    check(String(r.header("ETag")) == etag, "the validator comes back")
    client.close()


def case_wire_206_sends_exactly_its_declared_bytes() raises:
    """Declaring five and sending ten breaks the next reply on the connection.

    The client-level case above reads the slice and stops there:
    ``TransportClient`` takes exactly the bytes ``Content-Length`` promised and
    never looks past them, so it reports the same thing whether five bytes or
    the whole file followed the header block. This counts them off the socket.
    """
    var client = _static_client()
    try:
        var head = _check_reply_is_exactly_its_declared_bytes(
            client.port,
            "GET",
            "/static/blob.txt",
            "Range: bytes=0-4\r\n",
            206,
            "01234",
            "206 on the wire",
        )
        check(
            head.lower().find("content-range: bytes 0-4/10") >= 0,
            "and it still names the slice it is, got: " + head,
        )
    finally:
        client.close()


def case_wire_416_sends_nothing_after_its_headers() raises:
    """``Content-Length: 0`` is a claim about the wire, not a promise to trust.

    The assertion in the case above — ``len(body) == 0`` — cannot fail while
    the reply declares zero: the client stops the moment the header block is
    complete and truncates whatever else arrived down to nought. Stray bytes
    after a 416 are invisible up there, exactly as they were after a HEAD.
    """
    var client = _static_client()
    try:
        var head = _check_reply_is_exactly_its_declared_bytes(
            client.port,
            "GET",
            "/static/blob.txt",
            "Range: bytes=50-60\r\n",
            416,
            "",
            "416 on the wire",
        )
        check(
            head.lower().find("content-range: bytes */10") >= 0,
            "and it still reports how much there is, got: " + head,
        )
    finally:
        client.close()


def case_wire_304_sends_nothing_after_its_headers() raises:
    """A revalidation hit is empty on the wire, not just in the parsed body.

    This one is honest up at the client level today, but only by accident: a
    304 carries no ``Content-Length``, so the client reads to EOF instead of
    stopping at a declared boundary, and stray bytes would surface. Stated
    against the socket the claim survives either accident reversing — someone
    adding a length to the 304 (legal, when it matches the 200's), or the
    client switching to keep-alive.
    """
    var client = _static_client()
    try:
        var etag = String(client.request("GET", "/static/blob.txt").header("ETag"))
        var head = _check_reply_is_exactly_its_declared_bytes(
            client.port,
            "GET",
            "/static/blob.txt",
            "If-None-Match: " + etag + "\r\n",
            304,
            "",
            "304 on the wire",
        )
        check(
            head.lower().find("etag:") >= 0,
            "and the validator still comes back, got: " + head,
        )
    finally:
        client.close()


def case_head_answers_with_headers_only() raises:
    """RFC 9110 §9.3.2: same headers as GET, never a payload."""
    var client = _static_client()
    var head = client.request("HEAD", "/static/blob.txt")
    check(head.status == 200, "HEAD is answered like the GET")
    check(String(head.header("ETag")).byte_length() > 0, "with the same validator")
    check(String(head.header("Accept-Ranges")) == "bytes", "and the same range offer")
    check(len(head.body) == 0, "but carries no payload body")

    # The GET's length, not zero. `StaticFiles` drops the payload and then
    # re-declares Content-Length, and the write path honours a declared
    # length when nothing is being sent (flare >= 0.2.0 build 3). A reactor
    # that re-derived the length from the (empty) body would answer 0 here —
    # which is exactly what it used to do.
    check(
        String(head.header("Content-Length")) == "10",
        "and still advertises the length the GET would have sent",
    )
    client.close()


def case_head_answers_range_headers_without_the_slice() raises:
    """HEAD is allowed to combine with Range; the reply still has no payload."""
    var client = _static_client()
    var head = client.request("HEAD", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=0-4"))
    check(head.status == 206, "a ranged HEAD is still partial content")
    check(String(head.header("Content-Range")) == "bytes 0-4/10", "and says which slice")
    check(len(head.body) == 0, "while carrying no payload body")
    check(
        String(head.header("Content-Length")) == "5",
        "and the length is the slice's, not the whole file's",
    )
    client.close()


def case_head_reply_ends_at_its_header_block() raises:
    """§9.3.2 read literally, with nothing in between to hide a leak.

    ``case_head_answers_with_headers_only`` above already asserts ``len(body)
    == 0`` — but that body is empty by construction: the client stops at the
    header block for a HEAD. The assertion would hold just as well if ten
    stray bytes were sitting on the socket. Here the socket itself is asked,
    twice over: nothing in the same segment behind the headers, and nothing
    arriving afterwards either.
    """
    var client = _static_client()
    try:
        _ = _check_head_ends_at_its_header_block(client.port, "plain mount")
    finally:
        client.close()


def case_head_then_get_pipelined_stays_aligned() raises:
    """Two replies, one socket — where a leaked HEAD body would actually show.

    A leaked payload does not damage the reply it belongs to; it damages the
    *next* one. HTTP/1.1 carries no per-reply delimiter, so stray bytes are not
    skipped — they become the front of the following status line, and every
    field behind them is read one place out of step. So both requests go out
    back-to-back on one connection, and the replies are located by byte offset
    rather than by a parser: not one byte may sit between them.
    """
    var client = _static_client()
    try:
        var s = TcpStream.connect("127.0.0.1", UInt16(client.port))
        s.set_recv_timeout(5_000)
        var pipeline = _request_bytes("HEAD", client.port, "/static/blob.txt")
        for b in _request_bytes("GET", client.port, "/static/blob.txt"):
            pipeline.append(b)
        s.write_all(Span[UInt8, _](pipeline))

        # Both header blocks, read raw off the socket. ``TransportClient`` is
        # no use here: its HEAD path stops at the first block by design, which
        # would swallow precisely the bytes under test.
        var raw = _read_header_blocks(s, 2)
        var first_end = _block_end(raw, 0)
        var second_end = _block_end(raw, 1)
        check(
            first_end > 0 and second_end > 0,
            "both replies arrive on one connection, got: "
            + _slice_text(raw, 0, len(raw)),
        )
        var first_head = _slice_text(raw, 0, first_end).lower()
        check(
            first_head.find("http/1.1 200") >= 0
            and first_head.find("content-length: 10") >= 0,
            "the HEAD reply keeps the headers a GET would send, got: " + first_head,
        )
        check(
            _slice_text(raw, first_end, first_end + 12) == "HTTP/1.1 200",
            "the second reply begins where the first ended; a leaked body "
            + "would stand in front of it, got: "
            + _slice_text(raw, first_end, second_end),
        )

        raw = _read_bytes_until(s, second_end + FIXTURE_BODY.byte_length(), raw^)
        check(
            len(raw) == second_end + FIXTURE_BODY.byte_length(),
            "the second reply is exactly its headers plus its own body, "
            + String(len(raw) - second_end - FIXTURE_BODY.byte_length())
            + " byte(s) left over",
        )
        check(
            _slice_text(raw, second_end, len(raw)) == FIXTURE_BODY,
            "and that body is the file's, not a shifted one, got: "
            + _slice_text(raw, second_end, len(raw)),
        )
        s.close()
    finally:
        client.close()


def case_head_through_the_middleware_chain_carries_no_payload() raises:
    """HEAD on a mount that travels the middleware onion.

    Static responses became the core of the chain, so the method now reaches
    ``StaticFiles`` through ``NovaRequest`` (``Pipeline.next``) instead of the
    raw ``flare`` request. A method dropped on that hop would put the file
    back on the wire behind a HEAD — and the in-process suite could not see
    it, for the same reason as above.
    """
    var client = _static_mw_client()
    try:
        var head = _check_head_ends_at_its_header_block(
            client.port, "static via middleware"
        )
        check(
            head.lower().find("x-static-mw: yes") >= 0,
            "the middleware saw this very reply, got: " + head,
        )
    finally:
        client.close()


def case_compression_leaves_content_range_alone() raises:
    """``Content-Range`` describes uncompressed bytes; gzip would break that."""
    var client = _gzip_client()
    var h = HeaderMap()
    h.set("Accept-Encoding", "gzip")
    h.set("Range", "bytes=0-99")
    var r = client.request("GET", "/part", List[UInt8](), h^)
    check(r.status == 206, "the route answers 206, got " + String(r.status))
    check(
        String(r.header("Content-Encoding")) == "",
        "no Content-Encoding is applied to a partial reply",
    )
    check(
        String(r.header("Content-Range")) == "bytes 0-199/" + String(PART_BYTES),
        "Content-Range still describes what it did before",
    )
    check(len(r.body) == PART_BYTES, "and the body is still the uncompressed representation")
    client.close()


def case_compression_still_compresses_a_plain_body() raises:
    """The guard above must not become 'compression stopped working'."""
    var client = _gzip_client()
    var r = client.request("GET", "/big", List[UInt8](), _h("Accept-Encoding", "gzip"))
    check(r.status == 200, "a plain GET is 200")
    check(String(r.header("Content-Encoding")) == "gzip", "and is compressed")
    check(len(r.body) < BIG_BYTES, "the payload really shrank")
    client.close()


# ── Routes under compression ─────────────────────────────────────


def _repeat(n: Int) raises -> Response:
    """A repeating ASCII body ``n`` bytes long."""
    var resp = Response(status=200, reason="OK")
    var body = List[UInt8]()
    for i in range(n):
        body.append(UInt8(97 + (i % 26)))
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    resp.body = body^
    return resp^


def _partial_route(req: NovaRequest) raises -> Response:
    """A hand-written 206 whose ``Content-Range`` means what it says."""
    var resp = _repeat(PART_BYTES)
    resp.status = 206
    resp.reason = String("Partial Content")
    resp.headers.set("Accept-Ranges", "bytes")
    resp.headers.set("Content-Range", "bytes 0-199/" + String(PART_BYTES))
    return resp^


def _big_route(req: NovaRequest) raises -> Response:
    """A 200 whose body is comfortably over the compression floor."""
    return _repeat(BIG_BYTES)


# ── Small helpers ────────────────────────────────────────────────


def _write_fixture() raises:
    """Ten bytes on disk; nothing here depends on their meaning."""
    var mkdir = Python.evaluate(
        "lambda p: __import__('os').makedirs(p, exist_ok=True)"
    )
    _ = mkdir(PythonObject(FIXTURE_DIR))
    var write = Python.evaluate("lambda p, c: open(p, 'w').write(c)")
    _ = write(PythonObject(FIXTURE_DIR + "/blob.txt"), PythonObject(FIXTURE_BODY))


def _static_client() raises -> TransportClient:
    """A forked server whose only feature is one static mount."""
    _write_fixture()
    var app = Nova()
    app.mount_static("/static", StaticFiles(FIXTURE_DIR))
    return TransportClient.from_app(app)


def _static_mw_client() raises -> TransportClient:
    """The same mount, with one middleware in front of it.

    The response still has to come back out through the chain, so a HEAD that
    loses its method on the way in is observable here and not on the plain
    client above.
    """
    _write_fixture()
    var app = Nova()
    app.mount_static("/static", StaticFiles(FIXTURE_DIR))
    app.add_middleware(MiddlewareHandler(_tag_mw))
    return TransportClient.from_app(app)


def _tag_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Stamps the reply on its way back out, proving the chain ran."""
    var resp = pipeline.next(req^)
    resp.headers.set("X-Static-Mw", "yes")
    return resp^


# ── Hand-rolled socket probes ────────────────────────────────────


def _check_reply_is_exactly_its_declared_bytes(
    port: Int,
    method: String,
    target: String,
    headers: String,
    expect_status: Int,
    expect_body: String,
    label: String,
) raises -> String:
    """Send one request and weigh the reply against what its headers claimed.

    The claim under test: a reply is its header block plus exactly the payload
    it declared — and for a status that cannot carry one, an empty payload no
    matter what a ``Content-Length`` says. ``TransportClient`` cannot carry
    this claim: it stops reading at the declared boundary, so bytes written
    past it are never seen and never reported.

    Returns the header block as text, so a caller can assert on the headers
    themselves (the payload's *content* is the neighbouring cases' business).
    """
    var s = TcpStream.connect("127.0.0.1", UInt16(port))
    s.set_recv_timeout(5_000)
    s.write_all(Span[UInt8, _](_request_bytes(method, port, target, headers)))
    var raw = _read_header_blocks(s, 1)
    var end = _block_end(raw, 0)
    check(
        end > 0,
        label + ": a reply arrives, got: " + _slice_text(raw, 0, len(raw)),
    )
    var head = _slice_text(raw, 0, end)
    var status = _status_of(head)
    check(
        status == expect_status,
        label + ": answered " + String(status) + " instead of "
        + String(expect_status) + ": " + head,
    )

    var declared = _content_length_of(head)
    # -1 means "no length declared"; a reply allowed to carry a payload has to
    # declare one, or this probe has nothing to weigh it against.
    var expected = declared if _may_carry_a_body(expect_status) else 0
    check(
        expected >= 0,
        label + ": the reply declares a payload length, got: " + head,
    )

    raw = _read_bytes_until(s, end + expected, raw^)
    check(
        len(raw) == end + expected,
        label + ": the reply is its headers plus the " + String(expected)
        + " byte(s) it promised, and " + String(len(raw) - end - expected)
        + " more: " + _slice_text(raw, end, len(raw)),
    )
    check(
        _slice_text(raw, end, len(raw)) == expect_body,
        label + ": the payload is what it says it is, got: "
        + _slice_text(raw, end, len(raw)),
    )

    # A payload written a moment after the headers lands in a later segment,
    # by which point the count above has already stopped looking.
    s.set_recv_timeout(300)
    var late = _pending_bytes(s)
    check(
        late.byte_length() == 0,
        label + ": nothing followed the payload, got: " + late,
    )
    s.close()
    return head^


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


def _content_length_of(head: String) raises -> Int:
    """``Content-Length`` in a header block, or -1 when it declares none."""
    for line in head.split("\r\n"):
        var text = String(line)
        var colon = text.find(":")
        if colon <= 0:
            continue
        if String(text[byte=0:colon]).strip().lower() != "content-length":
            continue
        var value = String(text[byte=colon + 1:]).strip()
        if value.byte_length() == 0:
            return -1
        for b in value.as_bytes():
            if b < 48 or b > 57:
                return -1
        return Int(value)
    return -1


def _may_carry_a_body(status: Int) -> Bool:
    """RFC 9110 §6.1 — replies that end at their header block, ever."""
    return not (status == 204 or status == 304 or (status >= 100 and status < 200))


def _request_bytes(
    method: String, port: Int, target: String, headers: String = ""
) raises -> List[UInt8]:
    """One HTTP/1.1 request, without ``Connection: close``.

    Keep-alive has to be the default here: the whole point is that the
    connection outlives the first reply.
    """
    var text = (
        method
        + " "
        + target
        + " HTTP/1.1\r\nHost: 127.0.0.1:"
        + String(port)
        + "\r\nAccept: */*\r\n"
        + headers
        + "\r\n"
    )
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _block_end(raw: List[UInt8], ordinal: Int) -> Int:
    """Index just past the ``ordinal``-th (0-based) header-block terminator, or -1.

    The terminator is the only CRLF CRLF on the wire — a reply's header block
    holds no blank lines — so counting them locates reply boundaries without
    parsing anything.
    """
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


def _block_count(raw: List[UInt8]) -> Int:
    """How many header blocks have fully arrived."""
    var count = 0
    while _block_end(raw, count) > 0:
        count += 1
    return count


def _slice_text(raw: List[UInt8], lo: Int, hi: Int) -> String:
    """Bytes ``[lo, hi)`` as text, bounds clamped, so a message can print them."""
    var out = List[UInt8]()
    var start = lo if lo > 0 else 0
    var stop = hi if hi < len(raw) else len(raw)
    for i in range(start, stop):
        out.append(raw[i])
    return String(unsafe_from_utf8=Span[UInt8, _](out))


def _read_or_zero(mut s: TcpStream, buf: Pointer[UInt8, MutUntrackedOrigin]) raises -> Int:
    """One read's worth of bytes; 0 when nothing arrived in time or the peer closed.

    A timeout is folded into the same answer as a close. Down here, silence is
    silence: the caller's assertion is what turns either one into a failure that
    prints the bytes that did arrive, where a bare ``Timeout`` traceback would
    say nothing about what the server had actually sent.
    """
    try:
        var n = s.read(buf, 1024)
        return n if n > 0 else 0
    except:
        return 0


def _drain_once(mut s: TcpStream, mut buf: List[UInt8]) raises -> Int:
    """Append one read's worth of bytes to *buf*, returning how many."""
    var chunk = unsafe_alloc[UInt8](1024)
    var n = _read_or_zero(s, chunk)
    for i in range(n):
        buf.append(chunk.unsafe_offset(i)[])
    chunk.unsafe_free()
    return n


def _read_header_blocks(mut s: TcpStream, count: Int) raises -> List[UInt8]:
    """Read until ``count`` header blocks have arrived, or the peer stops."""
    var out = List[UInt8]()
    while _block_count(out) < count:
        if _drain_once(s, out) == 0:
            break
    return out^


def _read_bytes_until(
    mut s: TcpStream, want: Int, var out: List[UInt8]
) raises -> List[UInt8]:
    """Keep reading into *out* until it holds ``want`` bytes, or the peer stops."""
    while len(out) < want:
        if _drain_once(s, out) == 0:
            break
    return out^


def _pending_bytes(mut s: TcpStream) raises -> String:
    """Bytes sitting on the socket right now; empty when none arrive in time.

    The timeout *is* the signal here: a read that expires with nothing to show
    means the server stopped at the header block, which is the claim under
    test.
    """
    var out = List[UInt8]()
    _ = _drain_once(s, out)
    return _slice_text(out, 0, len(out))


def _check_head_ends_at_its_header_block(port: Int, label: String) raises -> String:
    """Send HEAD by hand and assert the reply stops at its header block.

    Returns the header block as text so a caller can also assert on what the
    middleware chain stamped into it.
    """
    var s = TcpStream.connect("127.0.0.1", UInt16(port))
    s.set_recv_timeout(5_000)
    s.write_all(Span[UInt8, _](_request_bytes("HEAD", port, "/static/blob.txt")))
    var raw = _read_header_blocks(s, 1)
    var end = _block_end(raw, 0)
    check(
        end > 0,
        label + ": the HEAD reply arrives, got: " + _slice_text(raw, 0, len(raw)),
    )
    var head = _slice_text(raw, 0, end)
    var lowered = head.lower()
    check(lowered.find("http/1.1 200") >= 0, label + ": the reply is 200, got: " + head)
    check(
        lowered.find("content-length: 10") >= 0,
        label + ": it advertises the length a GET would send, got: " + head,
    )

    # Same segment: whatever came back alongside the headers is counted, not
    # assumed away. This is the deterministic half of the probe.
    check(
        len(raw) == end,
        label + ": " + String(len(raw) - end)
        + " payload byte(s) arrived behind the header block",
    )

    # Later segments: a payload written just after the headers would slip past
    # the check above, so ask again with a short budget.
    s.set_recv_timeout(300)
    var late = _pending_bytes(s)
    check(
        late.byte_length() == 0,
        label + ": " + String(late.byte_length())
        + " byte(s) followed the header block: " + late,
    )
    s.close()
    return head^


def _gzip_client() raises -> TransportClient:
    """A forked server that compresses everything it can reach.

    The floor is 32 bytes so the cases stay readable; brotli is off so the
    expected ``Content-Encoding`` is unambiguous.
    """
    var app = Nova()
    app.get("/part", _partial_route)
    app.get("/big", _big_route)
    var comp = CompressionMiddleware(32, 6, 5, False, True)
    app.add_middleware(comp.install())
    return TransportClient.from_app(app)


def _h(name: String, value: String) raises -> HeaderMap:
    """A one-header request map."""
    var h = HeaderMap()
    h.set(name, value)
    return h^


# ── Runner ───────────────────────────────────────────────────────


def main() raises:
    case_wire_206_carries_only_the_slice()
    case_wire_416_carries_no_payload()
    case_wire_304_travels_empty()
    case_wire_206_sends_exactly_its_declared_bytes()
    case_wire_416_sends_nothing_after_its_headers()
    case_wire_304_sends_nothing_after_its_headers()
    case_head_answers_with_headers_only()
    case_head_answers_range_headers_without_the_slice()
    case_head_reply_ends_at_its_header_block()
    case_head_then_get_pipelined_stays_aligned()
    case_head_through_the_middleware_chain_carries_no_payload()
    case_compression_leaves_content_range_alone()
    case_compression_still_compresses_a_plain_body()
    print("=== static range + HEAD on the wire: 13 cases passed ===")
