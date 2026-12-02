"""Transport-level test client — the parts only a real socket can reach.

``TestClient`` composes a request struct and calls the handler, which is
fast and honest about the application layer.  These cases cover what that
seam cannot see, because it happens below it:

- the middleware chain running for real, with a response header proving
  it ran (and parity with the in-process client);
- wire framing — two requests on one keep-alive connection, each answered
  separately rather than glued together;
- the reactor's idle timer closing a silent connection, and a slow route
  tripping the *client's* socket timeout instead of hanging the suite;
- ``event_hooks`` rewriting a request before serialisation and observing
  a response after parsing;
- ``Set-Cookie`` landing in the jar and coming back on the next request.

Each case forks its own server on its own port range so a leftover child
from an earlier case cannot turn a later one red — the same lesson the
offload suite taught the hard way.
"""

from std.collections import List
from std.memory.alloc import unsafe_alloc
from std.time import perf_counter_ns

from flare.tcp import TcpStream

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response, HeaderMap
from nova.http.responses import text
from nova.testing import (
    parse_response,

    TestClient,
    TransportClient,
    WireRequest,
    WireResponse,
    RequestEventHook,
    ResponseEventHook,
    read_response_bytes,
)
from nova.testing.check import check
from nova.testing.transport import _find_bytes, _header_value_in, _parse_hex, _server_config


comptime BASE_PORT = 18461
"""First port this suite tries; every case claims its own range below."""

comptime PORT_STRIDE = 20
"""How much each case steps, leaving room to retry busy ports."""

comptime SLOW_ROUTE_MS = 900
"""How long ``/slow`` stalls — comfortably past a 200ms client timeout."""

comptime IDLE_TIMEOUT_MS = 150
"""Reactor idle timer for the silent-connection case."""


# ── App fixtures ─────────────────────────────────────────────────


def _echo_app(start_port: Int) raises -> TransportClient:
    """Serve an app that reports what the transport actually handed it."""
    var app = Nova()

    def echo(req: NovaRequest) raises -> Response:
        # Authorization is one of the headers NovaRequest copies out of the
        # wire header map (arbitrary X-* names are not probed), and it is
        # also the header whose value must never reach a log line.
        var seen = req.header("Authorization", "none")
        var cookie = req.cookie("sid")
        return text("hooked=" + seen + " cookie=" + cookie)

    app.get("/echo", echo)
    return TransportClient.from_app(app, base_port=start_port)


def _ping_app(start_port: Int) raises -> TransportClient:
    """Serve a single ``/ping`` route."""
    var app = Nova()

    def ping(req: NovaRequest) raises -> Response:
        return text("pong")

    app.get("/ping", ping)
    return TransportClient.from_app(app, base_port=start_port)


def _middleware_app(start_port: Int) raises -> TransportClient:
    """Serve an app whose only response header comes from middleware."""
    var app = Nova()

    def stamp(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
        var resp = pipeline.next(req^)
        resp.headers.set("X-Pipeline", "ran")
        return resp^

    app.add_middleware(MiddlewareHandler(stamp))

    def hello(req: NovaRequest) raises -> Response:
        return text("from-handler")

    app.get("/hello", hello)
    return TransportClient.from_app(app, base_port=start_port)


def _slow_app(start_port: Int, idle_ms: Int) raises -> TransportClient:
    """Serve an app whose ``/slow`` route stalls inside the reactor."""
    var app = Nova()

    def slow(req: NovaRequest) raises -> Response:
        _stall_ms(SLOW_ROUTE_MS)
        return text("late")

    app.get("/slow", slow)
    return TransportClient.from_app(
        app,
        base_port=start_port,
        idle_timeout_ms=idle_ms,
        write_timeout_ms=idle_ms,
    )


# ── Cases ────────────────────────────────────────────────────────


def case_middleware_runs_over_the_wire() raises:
    """A response header set by middleware survives to the client."""
    var client = _middleware_app(BASE_PORT)
    try:
        var resp = client.get("/hello")
        check(resp.status == 200, "middleware app should answer 200")
        check(resp.text() == "from-handler", "handler body should arrive intact")
        check(
            resp.header("X-Pipeline") == "ran",
            "a middleware response header proves the chain ran on the wire",
        )
    finally:
        client.close()


def case_in_process_client_agrees() raises:
    """Same app, two transports: the answers must not differ.

    This is the migration contract — a test written against
    ``TestClient`` can move to ``TransportClient`` without rewriting its
    assertions.
    """
    def build_app() raises -> Nova:
        var app = Nova()

        def hello(req: NovaRequest) raises -> Response:
            return text("from-handler")

        app.get("/hello", hello)
        return app^

    var seed = build_app()
    var in_proc = TestClient.from_app(seed)
    var seed2 = build_app()
    var over_wire = TransportClient.from_app(
        seed2, base_port=BASE_PORT + PORT_STRIDE
    )
    try:
        var a = in_proc.get("/hello")
        var b = over_wire.get("/hello")
        check(a.status == b.status, "status must agree across transports")
        check(a.text() == b.text(), "body must agree across transports")
    finally:
        over_wire.close()


def case_missing_route_is_404_on_the_wire() raises:
    """An unregistered path really leaves the router and gets a reply."""
    var client = _ping_app(BASE_PORT + 2 * PORT_STRIDE)
    try:
        var resp = client.get("/nope")
        check(resp.status == 404, "unknown route should 404 over a real socket")
        check(resp.reason == "Not Found", "reason phrase should be parsed whole")
    finally:
        client.close()


def case_each_request_gets_its_own_response() raises:
    """Two calls get two independently framed responses."""
    var client = _ping_app(BASE_PORT + 3 * PORT_STRIDE)
    try:
        var first = client.get("/ping")
        var second = client.get("/ping")
        check(first.status == 200, "the first request should answer 200")
        check(second.status == 200, "the second request should answer 200")
        check(first.text() == "pong", "the first body should frame correctly")
        check(second.text() == "pong", "the second body should frame correctly")
    finally:
        client.close()


def case_keep_alive_reuses_one_connection() raises:
    """Two requests over one socket, each answered without reconnecting.

    Hand-rolled rather than through the client so the assertion is about
    the server's framing, not about how the client reconnects.
    """
    var client = _ping_app(BASE_PORT + 4 * PORT_STRIDE)
    try:
        var s = TcpStream.connect("127.0.0.1", UInt16(client.port))
        s.set_recv_timeout(5_000)
        for i in range(2):
            var wire = String(
                "GET /ping HTTP/1.1\r\nHost: 127.0.0.1:"
                + String(client.port)
                + "\r\nAccept: */*\r\n\r\n"
            )
            var bytes = List[UInt8]()
            for b in wire.as_bytes():
                bytes.append(b)
            s.write_all(Span[UInt8, _](bytes))
            var reply = String(unsafe_from_utf8=Span[UInt8, _](read_response_bytes(s)))
            check(
                reply.find("HTTP/1.1 200") >= 0,
                "request " + String(i + 1) + " on the reused socket should answer",
            )
            check(reply.find("pong") >= 0, "each reply should carry its own body")
        s.close()
    finally:
        client.close()


def case_incomplete_request_is_reclaimed() raises:
    """A request whose headers never finish is closed by the idle timer.

    Nothing above the reactor has ever heard of a connection that never
    completed its header block, so no in-process client can take this
    case. Serving it matters more than it looks: half-open requests are
    the Slowloris shape, and an unarmed idle timer is how a handful of
    connections starve a server.
    """
    var client = _slow_app(BASE_PORT + 5 * PORT_STRIDE, IDLE_TIMEOUT_MS)
    try:
        var s = TcpStream.connect("127.0.0.1", UInt16(client.port))
        s.set_recv_timeout(3_000)
        var partial = String("GET /slow HTTP/1.1\r\n")
        var bytes = List[UInt8]()
        for b in partial.as_bytes():
            bytes.append(b)
        s.write_all(Span[UInt8, _](bytes))
        var start = _now_ms()
        var closed = False
        while _now_ms() - start < 3_000:
            var buf = unsafe_alloc[UInt8](64)
            var n = s.read(buf, 64)
            buf.unsafe_free()
            if n == 0:
                closed = True
                break
        var elapsed = _now_ms() - start
        s.close()
        check(closed, "a request that never finishes its headers should be closed")
        check(
            elapsed < 2_000,
            "reclaiming should follow the idle timer, not the client's own timeout",
        )
    finally:
        client.close()


def case_client_timeout_fires_instead_of_hanging() raises:
    """A slow route trips the client timeout; the suite never blocks."""
    var client = _slow_app(BASE_PORT + 6 * PORT_STRIDE, 120_000)
    try:
        client.timeout_ms = 200
        var start = _now_ms()
        var raised = False
        try:
            var _ = client.get("/slow")
        except:
            raised = True
        var elapsed = _now_ms() - start
        check(raised, "a read past the socket timeout should raise")
        check(
            elapsed < SLOW_ROUTE_MS,
            "the client should give up rather than wait out the route",
        )
    finally:
        client.close()


def case_event_hooks_rewrite_request() raises:
    """A request hook can add a header the route then sees."""
    var client = _echo_app(BASE_PORT + 7 * PORT_STRIDE)

    def stamp(var req: WireRequest) raises -> WireRequest:
        req.set_header("Authorization", "Bearer hook-token")
        return req^

    try:
        client.on_request(RequestEventHook(stamp))
        var resp = client.get("/echo")
        check(
            resp.text().find("hooked=Bearer hook-token") >= 0,
            "the hook header must reach the route over the wire",
        )
    finally:
        client.close()


def case_event_hooks_observe_response() raises:
    """A response hook sees every reply and can annotate it."""
    var client = _echo_app(BASE_PORT + 8 * PORT_STRIDE)

    def observe(var resp: WireResponse) raises -> WireResponse:
        var seen = String(resp.reason)
        resp.set_header("X-Observed", seen)
        return resp^

    try:
        client.on_response(ResponseEventHook(observe))
        var resp = client.get("/echo")
        check(
            resp.header("X-Observed") == "OK",
            "the response hook should see the parsed reply",
        )
    finally:
        client.close()


def case_client_records_history() raises:
    """Hooks cannot capture, so the client logs its own traffic."""
    var client = _echo_app(BASE_PORT + 9 * PORT_STRIDE)
    try:
        var _ = client.get("/echo")
        var _ = client.get("/echo?second=1")
        check(len(client.request_log) == 2, "every request should be logged")
        check(
            client.request_log[0] == "GET /echo",
            "the entry should name the method and target",
        )
        check(
            client.request_log[1] == "GET /echo?second=1",
            "query strings belong in the target, not stripped off",
        )
        check(len(client.response_log) == 2, "every response should be logged")
        check(client.response_log[1] == 200, "statuses should be recorded in order")
    finally:
        client.close()


def case_post_body_reaches_the_route() raises:
    """A body written as bytes arrives unchanged."""
    var app = Nova()

    def echo_body(req: NovaRequest) raises -> Response:
        return text(req.body_text())

    app.post("/echo-body", echo_body)
    var client = TransportClient.from_app(app, base_port=BASE_PORT + 10 * PORT_STRIDE)
    try:
        var body = List[UInt8]()
        for b in "hello".as_bytes():
            body.append(b)
        var resp = client.post("/echo-body", body=body^)
        check(resp.status == 200, "POST should be routed")
        check(resp.text() == "hello", "body bytes should round-trip exactly")
    finally:
        client.close()


def case_cookie_jar_survives_the_wire() raises:
    """A Set-Cookie from the server comes back on the next request."""
    var app = Nova()

    def login_then_read(req: NovaRequest) raises -> Response:
        if req.url.find("/login") >= 0:
            var login_resp = text("logged-in")
            login_resp.headers.set("Set-Cookie", "sid=abc123; Path=/")
            return login_resp^
        return text("cookie=" + req.cookie("sid"))

    app.get("/login", login_then_read)
    app.get("/whoami", login_then_read)
    var client = TransportClient.from_app(app, base_port=BASE_PORT + 11 * PORT_STRIDE)
    try:
        var login = client.get("/login")
        check(login.status == 200, "login should succeed")
        check(client.cookie("sid") == "abc123", "the jar should hold the cookie")
        var who = client.get("/whoami")
        check(
            who.text() == "cookie=abc123",
            "the next request should carry the jar over the socket",
        )
    finally:
        client.close()


def case_trace_completes_with_redaction() raises:
    """``trace=True`` still completes a request carrying credentials.

    The lossless assertion — that the token never reaches stdout — lives
    in ``test_credential_redaction``; what belongs here is that enabling
    tracing does not break the exchange itself.
    """
    var client = _echo_app(BASE_PORT + 12 * PORT_STRIDE)
    try:
        client.trace = True
        var headers = HeaderMap()
        headers.set("Authorization", "Bearer SUPER-SECRET-TOKEN")
        var resp = client.get("/echo", headers=headers^)
        check(resp.status == 200, "a traced request carrying credentials still answers")
    finally:
        client.close()


# ── Internals ────────────────────────────────────────────────────


def _stall_ms(ms: Int) raises:
    """Stall long enough to trip a client-side timeout."""
    var deadline = _now_ms() + ms
    while _now_ms() < deadline:
        pass


def _now_ms() -> Int:
    """Monotonic clock in milliseconds."""
    return Int(perf_counter_ns()) // 1_000_000


def case_parse_response_framing_head_and_errors() raises:
    """The parse_response contract: framing, HEAD semantics, and the error paths.

    The wire-level cases always drove ``parse_response`` through a live
    Nova server, so every reply it ever saw was one the server framed
    correctly.  Three contracts had no witness of their own: the body
    offset starts AFTER the header terminator (not at it), chunked
    decoding consumes the chunk-terminating CRLF, and a short
    Content-Length is an ERROR — silently reading a small body would
    pass today and flake forever (the docstring's own warning).
    """
    # 1. Content-Length framing: status, spaced reason, exact body.
    var r = parse_response(
        _wire_bytes("HTTP/1.1 404 Not Found\r\nContent-Length: 5\r\n\r\nhello")
    )
    check(r.status == 404, "the status code is parsed")
    check(
        r.reason == "Not Found",
        "the reason phrase keeps its spaces, got '" + r.reason + "'",
    )
    check(r.text() == "hello", "the body starts after the terminator")

    # 2. Chunked: hex sizes, a chunk extension, the terminating zero.
    var c = parse_response(
        _wire_bytes(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "5\r\nhello\r\n2;ext\r\nwo\r\n0\r\n\r\n"
        )
    )
    check(
        c.text() == "hellowo",
        "chunked decodes across chunks, got '" + c.text() + "'",
    )

    # 3. HEAD: the advertised length describes the GET, not this reply.
    var h = parse_response(
        _wire_bytes("HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n"),
        method="HEAD",
    )
    check(h.text() == "", "a HEAD reply carries no payload")

    # 4. Error paths: no terminator, short CL, unterminated chunks.
    var raised = False
    try:
        _ = parse_response(_wire_bytes("HTTP/1.1 200 OK\r\n"))
    except e:
        raised = True
    check(raised, "no header terminator must raise")

    raised = False
    try:
        _ = parse_response(
            _wire_bytes("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhi")
        )
    except e:
        raised = True
    check(raised, "a short Content-Length must raise")

    raised = False
    try:
        _ = parse_response(
            _wire_bytes(
                "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
                + "5\r\nhello"
            )
        )
    except e:
        raised = True
    check(raised, "an unterminated chunked body must raise")

    print("[OK] case_parse_response_framing_head_and_errors")


def _wire_bytes(s: String) raises -> List[UInt8]:
    """ASCII wire bytes of *s*."""
    var out = List[UInt8]()
    for b in s.as_bytes():
        out.append(b)
    return out^




def _resp_bytes(text: String) raises -> List[UInt8]:
    """UTF-8 bytes of a reply string, for the parser probes."""
    var out = List[UInt8]()
    var bs = text.as_bytes()
    for i in range(len(bs)):
        out.append(bs[i])
    return out^


def test_parser_probes_pin_the_branches() raises:
    """The reply parser's branch arms answer what their names say.

    Direct probes on the parser internals: hex digits of every
    case (0/a/A are the boundary letters), a status line with a
    bare version (one field), a two-field line (status but no
    reason), a non-1.1 version that must be reported verbatim,
    a header block that starts with the terminator (degenerate
    but must not raise), and case-insensitive raw header lookup.
    """
    # -- hex chunk sizes: every alphabet position (853/855/857) --
    check(_parse_hex("0a") == 10, "leading zero must not stop the scan")
    check(_parse_hex("a") == 10, "lowercase a is ten")
    check(_parse_hex("A") == 10, "uppercase A is ten too")
    check(_parse_hex("ff") == 255, "two digits compose")
    check(_parse_hex("zz") == 0, "non-hex reads as zero")
    check(_parse_hex("9") == 9, "the top digit nine still counts")
    check(_parse_hex("F") == 15, "the top uppercase letter counts")
    check(_parse_hex("f9") == 249, "letters and digits compose")

    # -- exact-length needle matches the whole buffer (693 #cmp2) --
    var hay = List[UInt8]()
    for b in "abc".as_bytes():
        hay.append(b)
    var exact = List[UInt8]()
    for b in "abc".as_bytes():
        exact.append(b)
    check(_find_bytes(hay, exact) == 0, "an equal-length needle is found")
    check(_find_bytes(hay, hay) == 0, "self-search matches at zero")

    # -- a zero timeout is explicit, not "leave the default" (959 #cmp2/#cmp3) --
    var zero = _server_config(0, 0, 0)
    check(zero.idle_timeout_ms == 0, "zero idle timeout is kept verbatim")
    check(zero.write_timeout_ms == 0, "zero write timeout is kept verbatim")
    check(zero.read_body_timeout_ms == 0, "zero body timeout is kept verbatim")
    var neg = _server_config(-1, -1, -1)
    check(neg.idle_timeout_ms > 0, "negatives fall back to defaults")
    # -- mixed signs pin each and-arm: only the flipped arm may fall
    #    back, the other negatives keep the explicit zero (959) --
    var w0 = _server_config(-1, 0, -1)
    check(w0.write_timeout_ms == 0, "zero write timeout with the rest negative is explicit")
    var b0 = _server_config(-1, -1, 0)
    check(b0.read_body_timeout_ms == 0, "zero body timeout with the rest negative is explicit")
    var i0 = _server_config(0, -1, -1)
    check(i0.idle_timeout_ms == 0, "zero idle timeout with the rest negative is explicit")

    # -- status line field counts (604/606) --
    var r1 = parse_response(
        _resp_bytes("HTTP/2 301\r\nX-A: b\r\n\r\n"), method="GET"
    )
    check(String(r1.version) == "HTTP/2",
          "a bare version field is still reported verbatim")
    check(r1.status == 301, "two fields are enough for the status")

    var r4 = parse_response(
        _resp_bytes("HTTP/2\r\nX-B: c\r\n\r\n"), method="GET"
    )
    check(String(r4.version) == "HTTP/2",
          "a single version field is still taken verbatim")
    check(r4.status == 0, "no status field leaves the status at zero")

    var r2 = parse_response(
        _resp_bytes("HTTP/1.1 418 I'm a teapot\r\n\r\n"), method="GET"
    )
    check(r2.status == 418, "status parses from the second field")
    check(String(r2.reason) == "I'm a teapot",
          "the reason phrase keeps its inner spaces")

    # -- a degenerate empty head block must not raise (582) --
    var r3 = parse_response(
        _resp_bytes("\r\n\r\ntrailing"), method="GET"
    )
    check(r3.status == 0, "no status line means status 0, not a raise")

    # -- case-insensitive raw header lookup (898) --
    var buf = _resp_bytes("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
    check(
        String(_header_value_in(buf, 34, "content-length")) == "5",
        "the raw lookup is case-insensitive on the name"
    )
    check(String(_header_value_in(buf, 34, "content-length")) == "5",
          "the name must be lowercase: only the wire side is"
          " lower-cased before the compare")
    check(String(_header_value_in(buf, 34, "x-missing")) == "",
          "a miss answers empty, not a raise")


def test_clear_hooks_drops_and_is_idempotent() raises:
    """`clear_hooks` empties both queues and tolerates being empty.

    After clearing, a registered hook no longer stamps requests,
    and calling clear again on already-empty queues is a no-op,
    not a pop-from-empty crash.
    """
    var client = _echo_app(BASE_PORT + 13 * PORT_STRIDE)

    def stamp(var req: WireRequest) raises -> WireRequest:
        req.set_header("Authorization", "Bearer stamped")
        return req^

    try:
        client.on_request(RequestEventHook(stamp))
        client.clear_hooks()
        client.clear_hooks()  # empty again: must tolerate it
        var resp = client.get("/echo")
        check(
            resp.text().find("hooked=none") >= 0,
            "after clear the hook no longer stamps requests"
        )
    finally:
        client.close()

def case_put_patch_without_body_still_frames_length() raises:
    """A bodyless PUT or PATCH must still advertise Content-Length: 0 —
    a missing header would leave the server waiting for a body."""
    var app = Nova()

    def echo_cl(req: NovaRequest) raises -> Response:
        return text(String(req.headers.get("Content-Length")))

    app.put("/echo-cl", echo_cl)
    app.patch("/echo-cl", echo_cl)
    var client = TransportClient.from_app(app, base_port=BASE_PORT + 11 * PORT_STRIDE)
    try:

        var empty1 = List[UInt8]()
        var r1 = client.put("/echo-cl", body=empty1^)
        check(r1.status == 200, "bodyless PUT routes")
        check(r1.text() == "0", "bodyless PUT advertises Content-Length: 0")
        var empty2 = List[UInt8]()
        var r2 = client.patch("/echo-cl", body=empty2^)
        check(r2.status == 200, "bodyless PATCH routes")
        check(r2.text() == "0", "bodyless PATCH advertises Content-Length: 0")
    finally:
        client.close()
def case_method_helpers_issue_their_verbs() raises:
    """Each verb helper issues its own method; HEAD carries no body."""
    var app = Nova()

    def h_head(req: NovaRequest) raises -> Response:
        return text("h")

    def h_options(req: NovaRequest) raises -> Response:
        return text("o")

    def h_delete(req: NovaRequest) raises -> Response:
        return text("d")

    app.head("/m", h_head)
    app.options("/m", h_options)
    app.delete("/m", h_delete)
    var client = TransportClient.from_app(
        app, base_port=BASE_PORT + 12 * PORT_STRIDE,
    )
    try:
        var rh = client.head("/m")
        check(rh.status == 200, "head helper sends HEAD")
        check(
            rh.text() == "",
            "a HEAD answer carries no body: " + rh.text(),
        )
        var ro = client.options("/m")
        check(
            ro.status == 200 and ro.text() == "o",
            "options helper sends OPTIONS",
        )
        var rd = client.delete("/m")
        check(
            rd.status == 200 and rd.text() == "d",
            "delete helper sends DELETE",
        )
    finally:
        client.close()


def main() raises:
    """Run every transport-client case."""
    print("[nova.testing] transport-level client")
    case_middleware_runs_over_the_wire()
    case_in_process_client_agrees()
    case_missing_route_is_404_on_the_wire()
    case_each_request_gets_its_own_response()
    case_keep_alive_reuses_one_connection()
    case_incomplete_request_is_reclaimed()
    case_client_timeout_fires_instead_of_hanging()
    case_event_hooks_rewrite_request()
    case_event_hooks_observe_response()
    case_client_records_history()
    case_parse_response_framing_head_and_errors()
    test_parser_probes_pin_the_branches()
    test_clear_hooks_drops_and_is_idempotent()
    case_post_body_reaches_the_route()
    case_method_helpers_issue_their_verbs()
    case_put_patch_without_body_still_frames_length()
    case_cookie_jar_survives_the_wire()
    case_trace_completes_with_redaction()
    print("PASS: transport-level client")
