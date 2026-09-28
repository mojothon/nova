"""Transport-level test client — real bytes over a real socket.

:class:`TestClient` stops at the application boundary: it synthesises a
``Request`` struct and calls the handler directly.  That is fast and it
does run the middleware chain, but everything *below* the boundary never
executes — wire framing, header parsing, keep-alive policy, idle and
write timeouts, backpressure.  Any assertion about those either lies or
cannot be written at all.

:class:`TransportClient` moves the seam down to where httpx puts it with
``MockTransport``: nothing above the socket is faked.  ``from_app()``
composes the same handler the app would serve in production, binds a free
port, forks a real reactor child, and every request afterwards is
hand-built HTTP/1.1 bytes written to a real loopback socket, with framing
and status parsed back out of the reply.

Usage::

    var client = TransportClient.from_app(app^)
    var resp = client.get("/hello")
    check(resp.status == 200)
    check(resp.text() == "world")
    client.close()

Two affordances for tests that do not want to hand-roll sockets:

- **Timeouts.** Every request carries a socket-level receive and send
  timeout (``timeout_ms``), so a wedged server fails the test instead of
  hanging CI.  Server-side timeouts are configurable too: pass
  ``idle_timeout_ms``/``write_timeout_ms`` to ``from_app()`` to exercise
  the reactor's own timers.
- **Event hooks.** ``on_request``/``on_response`` callbacks see the
  request before it becomes bytes and the response right after parsing —
  the place to attach a bearer token or re-sign a request, mirroring
  httpx's ``event_hooks``.  Hooks take and return the value (Nova's
  established hook convention), so they can also rewrite it.

Because hooks cannot capture, the client records its own history in
``request_log`` (``"GET /path"`` entries) and ``response_log`` (status
codes) — assertions read from those instead of needing a closure.

Credentials never reach stdout: ``trace=True`` prints each exchange
through :func:`~nova.security.redact.redact_wire`, rendering
``Authorization``/``Cookie`` as ``[secret, N bytes]``.

Port selection mirrors the offload suite: every call claims the first
free port at or above ``base_port``.  Reusing one fixed port races with a
previous run's lingering child and turns a green suite red for reasons
that have nothing to do with the code.
"""

from std.collections import List
from std.ffi import c_int, external_call
from std.memory.alloc import unsafe_alloc
from std.time import perf_counter_ns

from flare.net import SocketAddr, IpAddr
from flare.tcp import TcpStream

from json.prelude import loads, Value

from nova.app import Nova, NovaAppHandler
from nova.http import HeaderMap, HttpServer, ServerConfig
from nova.security.redact import redact_wire
from nova.testing.client import handler_from_app
from nova.testing.cookies import TestCookieJar
from nova.testing.server import fork_server, kill_forked_server


# ═══════════════════════════════════════════════════════════════════
#  Constants
# ═══════════════════════════════════════════════════════════════════

comptime DEFAULT_HOST = "127.0.0.1"
comptime DEFAULT_BASE_PORT = 18461
"""First port the client tries. Well clear of every other suite."""

comptime DEFAULT_PORT_TRIES = 24
"""Consecutive ports each client may claim before giving up."""

comptime DEFAULT_TIMEOUT_MS = 5_000
"""Socket connect/read/write budget. Positive so a wedged server fails."""

comptime NOVA_IDLE_TIMEOUT_MS = 120_000
"""Nova's production idle/write timeouts (``nova.app._serve``)."""

comptime READ_CHUNK = 4096
comptime MAX_RESPONSE_BYTES = 4 * 1024 * 1024
comptime STARTUP_US = 150_000
"""Fallback wait for the child to enter ``serve()``."""


# ═══════════════════════════════════════════════════════════════════
#  Wire request
# ═══════════════════════════════════════════════════════════════════

struct WireRequest(Movable):
    """An outgoing HTTP/1.1 request still in structured form.

    This is the value the request hooks see: after the client has applied
    its defaults (Host, Content-Length, Connection, cookie jar) and one
    instant before serialisation.

    Fields:
        method: HTTP verb — itself HTTP again; try not to think about it.
        target: Request target, path plus optional query string.
        headers: Outgoing headers.
        body: Raw body bytes.
    """

    var method: String
    var target: String
    var headers: HeaderMap
    var body: List[UInt8]

    def __init__(out self, method: String, target: String):
        """Start empty apart from the request line."""
        self.method = method
        self.target = target
        self.headers = HeaderMap()
        self.body = List[UInt8]()

    def set_header(mut self, name: String, value: String) raises:
        """Set ``name`` (replacing any previous value)."""
        self.headers.set(name, value)

    def encode(mut self) raises -> List[UInt8]:
        """Serialise to HTTP/1.1 wire bytes.

        Emits ``Content-Length`` for every request that has a body, and
        nothing for GET/HEAD without one, which is what a browser would
        send — the server's parser is part of what's under test, so this
        cannot paper over framing mistakes.
        """
        var out = List[UInt8]()
        var line = self.method + " " + self.target + " HTTP/1.1\r\n"
        for b in line.as_bytes():
            out.append(b)
        self.headers.encode_to(out)
        for b in "\r\n".as_bytes():
            out.append(b)
        for b in self.body:
            out.append(b)
        return out^


# ═══════════════════════════════════════════════════════════════════
#  Wire response
# ═══════════════════════════════════════════════════════════════════

struct WireResponse(Movable):
    """A response parsed back out of reply bytes.

    Structurally close to ``flare.http.Response`` — enough that a test
    reads the same either way — but built from the wire, so anything the
    server got wrong about framing shows up here (or as a parse error).

    Fields:
        version: HTTP version token from the status line.
        status: Status code.
        reason: Reason phrase.
        headers: Response headers, including repeated ones.
        body: Body bytes after chunked decoding / Content-Length.
    """

    var version: String
    var status: Int
    var reason: String
    var headers: HeaderMap
    var body: List[UInt8]

    def __init__(
        out self,
        version: String,
        status: Int,
        reason: String,
        var headers: HeaderMap,
        var body: List[UInt8],
    ):
        """Compose the parsed parts."""
        self.version = version
        self.status = status
        self.reason = reason
        self.headers = headers^
        self.body = body^

    def header(self, name: String) -> String:
        """Header value for ``name``, or ``""`` when absent."""
        return self.headers.get(name)

    def all_headers(self, name: String) raises -> List[String]:
        """Every value for ``name`` (``Set-Cookie`` repeats)."""
        return self.headers.get_all(name)

    def text(self) raises -> String:
        """Decode the body as UTF-8."""
        return String(unsafe_from_utf8=Span[UInt8, _](self.body))

    def json(self) raises -> Value:
        """Parse the body as JSON.

        Raises:
            ``Error`` if the body is not valid JSON.  The promise made
            elsewhere in the suite about JSON generators applies here
            too: parse it, do not substring it.
        """
        return loads(self.text())

    def set_header(mut self, name: String, value: String) raises:
        """Rewrite/add a response header (response hooks use this)."""
        self.headers.set(name, value)


# ═══════════════════════════════════════════════════════════════════
#  Event hooks
# ═══════════════════════════════════════════════════════════════════

struct RequestEventHook(Movable, Copyable):
    """Pre-flight callback: ``def(var WireRequest) raises thin -> WireRequest``.

    Runs after every default is applied and before serialisation.  Take
    and return so hooks can also rewrite the request — add a bearer
    token, stamp a trace id, retarget the path.  Raising fails the call
    (and therefore the test), which is the intended way to assert on what
    was about to go out.
    """

    var f: def(var WireRequest) raises thin -> WireRequest

    def __init__(out self, f: def(var WireRequest) raises thin -> WireRequest):
        """Wrap the callback."""
        self.f = f


struct ResponseEventHook(Movable, Copyable):
    """Post-flight callback: ``def(var WireResponse) raises thin -> WireResponse``.

    Runs right after parsing, before the response reaches the caller.
    Hooks here also feed nothing back to the server — this is an
    observation point, not a server hook.  Take and return, same rules.
    """

    var f: def(var WireResponse) raises thin -> WireResponse

    def __init__(out self, f: def(var WireResponse) raises thin -> WireResponse):
        """Wrap the callback."""
        self.f = f


# ═══════════════════════════════════════════════════════════════════
#  TransportClient
# ═══════════════════════════════════════════════════════════════════

struct TransportClient(Movable):
    """Test client whose seam sits at the socket, not the handler.

    Construct with :meth:`from_app` (owns a forked server for you) or
    directly from a host/port pair to drive an already-running one.

    Every exchange opens its own connection. ``keep_alive`` does not change
    that: it withholds ``Connection: close`` so the *server* keeps its end
    open, which is what makes server-side keep-alive framing observable at
    all. Reading two replies off one socket is a job for a hand-rolled
    ``TcpStream`` — see ``tests/test_transport_client.mojo`` and
    ``tests/test_static_range_wire.mojo``.

    Fields:
        host: Peer host.
        port: Peer port.
        timeout_ms: Socket budget per operation.
        trace: Print each exchange, redacted, when true.
        keep_alive: Withhold ``Connection: close``, asking the server to hold
            the connection open after its reply. The next request still gets
            a fresh socket.
        server_pid: Child PID when this client owns the server, else 0.
        request_hooks: Pre-flight hooks, in registration order.
        response_hooks: Post-flight hooks, in registration order.
        request_log: Every ``"METHOD target"`` sent, in order.
        response_log: Every status received, in order.
        _jar: Cookie storage, shared semantics with ``TestClient``.
    """

    var host: String
    var port: Int
    var timeout_ms: Int
    var trace: Bool
    var keep_alive: Bool
    var server_pid: Int
    var request_hooks: List[RequestEventHook]
    var response_hooks: List[ResponseEventHook]
    var request_log: List[String]
    var response_log: List[Int]
    var _jar: TestCookieJar

    # ── Construction ──────────────────────────────────────────

    def __init__(
        out self,
        host: String,
        port: Int,
        timeout_ms: Int = DEFAULT_TIMEOUT_MS,
        trace: Bool = False,
        keep_alive: Bool = False,
    ):
        """Drive an already-running server at ``host:port``.

        Use this against a server started elsewhere (a manual binary, a
        container, another fixture).  Nothing is owned: :meth:`close` is
        a no-op for these clients.
        """
        self.host = host
        self.port = port
        self.timeout_ms = timeout_ms
        self.trace = trace
        self.keep_alive = keep_alive
        self.server_pid = 0
        self.request_hooks = List[RequestEventHook]()
        self.response_hooks = List[ResponseEventHook]()
        self.request_log = List[String]()
        self.response_log = List[Int]()
        self._jar = TestCookieJar()

    @staticmethod
    def from_app(
        mut app: Nova,
        base_port: Int = DEFAULT_BASE_PORT,
        timeout_ms: Int = DEFAULT_TIMEOUT_MS,
        trace: Bool = False,
        keep_alive: Bool = False,
        idle_timeout_ms: Int = NOVA_IDLE_TIMEOUT_MS,
        write_timeout_ms: Int = NOVA_IDLE_TIMEOUT_MS,
        read_body_timeout_ms: Int = -1,
    ) raises -> TransportClient:
        """Serve ``app`` in a forked child and return a client for it.

        Args:
            app: A configured application; internals are moved into the
                same handler production would serve.
            base_port: First port to try; the first free one wins.
            timeout_ms: Socket budget for every client operation.
            trace: Print redacted wire transcripts.
            keep_alive: Ask the server not to close the connection after each
                reply (no ``Connection: close`` on the wire). The client's own
                sockets are per-request either way.
            idle_timeout_ms: Reactor idle timer. Nova's production value
                by default; pass something small (e.g. 150) to test the
                timeout path itself.
            write_timeout_ms: Reactor write timer, same contract.
            read_body_timeout_ms: Body-wait timer, same convention. ``-1``
                uses the value nova serves with, which is what tests should
                default to; pass something short only when a case needs a
                stalled request answered inside the test's patience.

        Returns:
            A client bound to the child. Call :meth:`close` to reap it.

        Raises:
            ``Error`` if no port is free or the child never comes up.
        """
        var handler = handler_from_app(app)
        var bound = List[Int]()
        var srv = _bind_free_port(
            base_port, idle_timeout_ms, write_timeout_ms, read_body_timeout_ms, bound
        )
        var port = bound[0]
        var pid = fork_server(srv^, handler^, STARTUP_US)
        var client = TransportClient(
            DEFAULT_HOST, port, timeout_ms, trace, keep_alive,
        )
        client.server_pid = pid
        _wait_ready(DEFAULT_HOST, port, timeout_ms)
        return client^

    def close(mut self):
        """Reap the owned server child, if any. Idempotent."""
        if self.server_pid > 0:
            kill_forked_server(self.server_pid)
            self.server_pid = 0

    # ── Hooks ─────────────────────────────────────────────────

    def on_request(mut self, var hook: RequestEventHook) raises:
        """Register a pre-flight hook (runs before serialisation)."""
        self.request_hooks.append(hook^)

    def on_response(mut self, var hook: ResponseEventHook) raises:
        """Register a post-flight hook (runs after parsing)."""
        self.response_hooks.append(hook^)

    def clear_hooks(mut self):
        """Drop every hook; logs and cookies are kept."""
        while len(self.request_hooks) > 0:
            _ = self.request_hooks.pop()
        while len(self.response_hooks) > 0:
            _ = self.response_hooks.pop()

    # ── Core request ──────────────────────────────────────────

    def request(
        mut self,
        method: String,
        target: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> WireResponse:
        """Send one request over a real socket and parse the reply.

        Applied in order: caller headers become the base map, then Host,
        then the cookie jar (only when the caller did not set ``Cookie``),
        then framing headers, then request hooks, then the wire.

        Args:
            method: HTTP verb.
            target: Path plus optional query string.
            body: Raw body bytes.
            headers: Seed headers; ownership moves into the request.

        Returns:
            The parsed response, after response hooks have seen it.
        """
        var req = WireRequest(method, target)
        req.headers = headers^
        if not req.headers.contains("Host"):
            req.headers.set("Host", self.host + ":" + String(self.port))
        if req.headers.get("Cookie") == "" and not self._jar.is_empty():
            req.headers.set("Cookie", self._jar.header_value())
        if len(body) > 0:
            req.headers.set("Content-Length", String(len(body)))
            req.body = body^
        elif method == "POST" or method == "PUT" or method == "PATCH":
            req.headers.set("Content-Length", "0")
        if not self.keep_alive:
            req.headers.set("Connection", "close")

        for i in range(len(self.request_hooks)):
            var run = self.request_hooks[i].f
            req = run(req^)

        var wire = req.encode()
        if self.trace:
            print("-- request -->\n" + redact_wire(_clone_bytes(wire)))
        var raw = self._exchange(wire^, method)
        var resp = parse_response(raw^, method)

        for i in range(len(self.response_hooks)):
            var run = self.response_hooks[i].f
            resp = run(resp^)

        if self.trace:
            print(
                "<-- response --\nHTTP/1.1 "
                + String(resp.status)
                + " "
                + resp.reason
            )
        self._jar.absorb_headers(resp.headers)
        self.request_log.append(method + " " + target)
        self.response_log.append(resp.status)
        return resp^

    # ── HTTP verb shortcuts ───────────────────────────────────

    def get(
        mut self, target: String, var headers: HeaderMap = HeaderMap()
    ) raises -> WireResponse:
        """Issue a ``GET``."""
        return self.request(String("GET"), target, headers=headers^)

    def head(
        mut self, target: String, var headers: HeaderMap = HeaderMap()
    ) raises -> WireResponse:
        """Issue a ``HEAD``."""
        return self.request(String("HEAD"), target, headers=headers^)

    def options(
        mut self, target: String, var headers: HeaderMap = HeaderMap()
    ) raises -> WireResponse:
        """Issue an ``OPTIONS``."""
        return self.request(String("OPTIONS"), target, headers=headers^)

    def delete(
        mut self, target: String, var headers: HeaderMap = HeaderMap()
    ) raises -> WireResponse:
        """Issue a ``DELETE``."""
        return self.request(String("DELETE"), target, headers=headers^)

    def post(
        mut self,
        target: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> WireResponse:
        """Issue a ``POST`` with an optional body."""
        return self.request(String("POST"), target, body=body^, headers=headers^)

    def put(
        mut self,
        target: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> WireResponse:
        """Issue a ``PUT`` with an optional body."""
        return self.request(String("PUT"), target, body=body^, headers=headers^)

    def patch(
        mut self,
        target: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> WireResponse:
        """Issue a ``PATCH`` with an optional body."""
        return self.request(String("PATCH"), target, body=body^, headers=headers^)

    # ── Cookie jar ────────────────────────────────────────────

    def cookie(self, name: String) -> String:
        """Jar value for ``name``, or ``""`` when absent."""
        return self._jar.get(name)

    def set_cookie(mut self, name: String, value: String) raises:
        """Seed a cookie before the first request."""
        self._jar.set(name, value)

    def clear_cookies(mut self):
        """Empty the jar."""
        self._jar.clear()

    def cookie_header(self) -> String:
        """The ``Cookie`` value the next request would send."""
        return self._jar.header_value()

    # ── Socket layer ──────────────────────────────────────────

    def _connect(self) raises -> TcpStream:
        """Open a connection inside the configured timeout."""
        var addr = SocketAddr(IpAddr(self.host, False), UInt16(self.port))
        var s = TcpStream.connect_timeout(addr, self.timeout_ms)
        s.set_recv_timeout(self.timeout_ms)
        s.set_send_timeout(self.timeout_ms)
        return s^

    def _exchange(
        mut self, var wire: List[UInt8], method: String = "GET",
    ) raises -> List[UInt8]:
        """Write request bytes and read the reply back to completion."""
        var s = self._connect()
        s.write_all(Span[UInt8, _](wire))
        var out = read_response_bytes(s, MAX_RESPONSE_BYTES, method)
        s.close()
        return out^


# ═══════════════════════════════════════════════════════════════════
#  Wire codec
# ═══════════════════════════════════════════════════════════════════


def parse_response(
    var raw: List[UInt8], method: String = "GET",
) raises -> WireResponse:
    """Parse HTTP/1.1 reply bytes into a :class:`WireResponse`.

    Handles both framed bodies (``Content-Length``) and chunked ones,
    because Nova streams SSE and NDJSON through the chunked path and a
    client that only understood Content-Length would read those as
    garbage — or hang waiting for EOF.

    Args:
        raw: Reply bytes, head block plus whatever body followed.
        method: The method this is a reply to. A reply to ``HEAD``
            carries the headers the equivalent ``GET`` would have sent
            — including its ``Content-Length`` — and no payload
            (:RFC:`9110` §9.3.2), so the advertised length is read as
            information about the resource, not as a byte count to take
            from ``raw``.

    Raises:
        ``Error`` if the reply never reaches a header terminator, i.e.
        what is being parsed is not an HTTP response at all.
    """
    var header_end = _find_bytes(raw, _crlfcrlf())
    if header_end < 0:
        raise Error(
            "no header terminator in "
            + String(len(raw))
            + " response bytes — not an HTTP reply"
        )
    var head = List[UInt8]()
    for i in range(header_end):
        head.append(raw[i])
    var rest = List[UInt8]()
    for i in range(header_end + 4, len(raw)):
        rest.append(raw[i])

    var lines = _split_crlf(head^)
    var version = String("HTTP/1.1")
    var status = 0
    var reason = String("")
    var headers = HeaderMap()
    for i in range(len(lines)):
        var line = lines[i]
        if i == 0:
            var parts = _shlex_split(line)
            if len(parts) >= 1:
                version = parts[0]
            if len(parts) >= 2:
                status = _parse_int_or_zero(parts[1])
            # The reason phrase contains spaces ("Not Found"), so it is
            # every remaining field joined back — not just field two.
            for r in range(2, len(parts)):
                if reason.byte_length() > 0:
                    reason += " "
                reason += parts[r]
            continue
        var colon = line.find(":")
        if colon <= 0:
            continue
        var name = String(line[byte=0:colon])
        if name == "":
            continue
        var value = String(String(line[byte=colon + 1:]).strip())
        headers.set(name, value)

    if method == "HEAD":
        # What it claims is what the GET would have weighed; on the wire
        # there are no bytes after the header block.
        return WireResponse(version, status, reason, headers^, List[UInt8]())
    var body = _take_body(headers, rest^)
    return WireResponse(version, status, reason, headers^, body^)


def read_response_bytes(
    mut s: TcpStream,
    max_bytes: Int = MAX_RESPONSE_BYTES,
    method: String = "GET",
) raises -> List[UInt8]:
    """Read one reply off ``s``, stopping the instant it is complete.

    Reads until EOF *or* until the declared length is satisfied — the
    second condition is the one that makes keep-alive usable, since a
    server holding the connection open would otherwise leave the client
    blocked in ``read`` until something times out.

    Args:
        s: Open stream to read from.
        max_bytes: Give up after this many bytes rather than growing
            without bound on a runaway reply.
        method: The method this is a reply to. ``HEAD`` answers end with
            their header block however many bytes they claim
            (:RFC:`9110` §9.3.2), so waiting for that many would only
            burn the socket timeout.
    """
    var no_body = method == "HEAD"
    var out = List[UInt8]()
    var buf = unsafe_alloc[UInt8](READ_CHUNK)
    while len(out) < max_bytes:
        var n = s.read(buf, READ_CHUNK)
        if n <= 0:
            break
        for i in range(n):
            out.append(buf.unsafe_offset(i)[])
        if _reply_complete(out, no_body):
            break
    buf.unsafe_free()
    return out^


# ═══════════════════════════════════════════════════════════════════
#  Internals
# ═══════════════════════════════════════════════════════════════════


def _clone_bytes(bytes: List[UInt8]) -> List[UInt8]:
    """Copy byte lists so a trace can print without eating the request."""
    var out = List[UInt8]()
    for b in bytes:
        out.append(b)
    return out^


def _crlfcrlf() -> List[UInt8]:
    """The four bytes that end a header block."""
    var out = List[UInt8]()
    out.append(13)
    out.append(10)
    out.append(13)
    out.append(10)
    return out^


def _find_bytes(buf: List[UInt8], needle: List[UInt8]) -> Int:
    """First index of ``needle`` in ``buf``, or -1."""
    if len(needle) == 0 or len(buf) < len(needle):
        return -1
    for i in range(len(buf) - len(needle) + 1):
        var matched = True
        for j in range(len(needle)):
            if buf[i + j] != needle[j]:
                matched = False
                break
        if matched:
            return i
    return -1


def _split_crlf(var raw: List[UInt8]) -> List[String]:
    """Split a head block into lines, dropping the terminators."""
    var lines = List[String]()
    var start = 0
    var i = 0
    while i + 1 < len(raw):
        if raw[i] == 13 and raw[i + 1] == 10:
            var chunk = List[UInt8]()
            for k in range(start, i):
                chunk.append(raw[k])
            lines.append(String(unsafe_from_utf8=Span[UInt8, _](chunk)))
            i += 2
            start = i
        else:
            i += 1
    if start < len(raw):
        var tail = List[UInt8]()
        for k in range(start, len(raw)):
            tail.append(raw[k])
        lines.append(String(unsafe_from_utf8=Span[UInt8, _](tail)))
    return lines^


def _shlex_split(line: String) raises -> List[String]:
    """Split a status line on runs of spaces, dropping empty fields."""
    var parts = List[String]()
    var pieces = line.split(" ")
    for i in range(len(pieces)):
        var piece = String(pieces[i])
        if piece == "":
            continue
        parts.append(piece)
    return parts^


def _parse_int_or_zero(text: String) raises -> Int:
    """``Int(text)`` that reports 0 rather than raising on garbage."""
    if text.byte_length() == 0:
        return 0
    for b in text.as_bytes():
        if b < 48 or b > 57:
            return 0
    return Int(String(text))


def _take_body(
    headers: HeaderMap, var rest: List[UInt8],
) raises -> List[UInt8]:
    """Extract the body from post-header bytes.

    Chunked first (Nova's streaming responses use it), then
    ``Content-Length``, then "whatever arrived" for the read-to-EOF case.
    A short Content-Length is raised rather than silently returned: it
    means the connection died mid-body, and a test that reads that as a
    small body will pass today and fail randomly later.
    """
    var transfer = String(headers.get("Transfer-Encoding")).lower()
    if transfer.find("chunked") >= 0:
        return _unchunk(rest^)

    var cl_text = String(headers.get("Content-Length"))
    if cl_text == "":
        return rest^
    var want = _parse_int_or_zero(cl_text)
    if want <= len(rest):
        return _truncate(rest^, want)
    # A short read means the peer died mid-body. Report it: a test that
    # reads this as "small body" passes today and flakes forever after.
    raise Error(
        "truncated body: Content-Length="
        + cl_text
        + " but only "
        + String(len(rest))
        + " bytes arrived"
    )


def _unchunk(var data: List[UInt8]) raises -> List[UInt8]:
    """Decode HTTP/1.1 chunked transfer encoding."""
    var out = List[UInt8]()
    var pos = 0
    while True:
        var line_end = _find_bytes_at(data, _crlf(), pos)
        if line_end < 0:
            raise Error("chunked body: unterminated chunk size")
        var size_text = _slice_text(data, pos, line_end)
        var size = _parse_hex(size_text)
        pos = line_end + 2
        if size == 0:
            break
        if pos + size > len(data):
            raise Error(
                "chunked body: declared " + String(size)
                + " bytes, " + String(len(data) - pos) + " available"
            )
        for i in range(size):
            out.append(data[pos + i])
        pos += size + 2
    return out^


def _truncate(var buf: List[UInt8], size: Int) -> List[UInt8]:
    """First ``size`` bytes of ``buf``."""
    var out = List[UInt8]()
    var limit = size if size < len(buf) else len(buf)
    for i in range(limit):
        out.append(buf[i])
    return out^


def _find_bytes_at(buf: List[UInt8], needle: List[UInt8], start: Int) -> Int:
    """First index of ``needle`` at or after ``start``, or -1."""
    if len(needle) == 0 or start < 0:
        return -1
    for i in range(start, len(buf) - len(needle) + 1):
        var matched = True
        for j in range(len(needle)):
            if buf[i + j] != needle[j]:
                matched = False
                break
        if matched:
            return i
    return -1


def _crlf() -> List[UInt8]:
    """Two bytes: carriage return, line feed."""
    var out = List[UInt8]()
    out.append(13)
    out.append(10)
    return out^


def _slice_text(buf: List[UInt8], from_index: Int, to_index: Int) -> String:
    """Bytes ``[from_index, to_index)`` rendered as text."""
    var lo = from_index if from_index > 0 else 0
    var hi = to_index if to_index < len(buf) else len(buf)
    var part = List[UInt8]()
    for i in range(lo, hi):
        part.append(buf[i])
    return String(unsafe_from_utf8=Span[UInt8, _](part))


def _parse_hex(text: String) raises -> Int:
    """Parse a hex chunk-size (unparseable pieces read as 0)."""
    var value = 0
    for b in text.as_bytes():
        if b >= 48 and b <= 57:
            value = value * 16 + (Int(b) - 48)
        elif b >= 97 and b <= 102:
            value = value * 16 + (Int(b) - 87)
        elif b >= 65 and b <= 70:
            value = value * 16 + (Int(b) - 55)
        else:
            break
    return value


def _reply_complete(buf: List[UInt8], no_body: Bool = False) raises -> Bool:
    """Is there a whole response in ``buf`` already?

    Args:
        buf: Bytes read from the socket so far.
        no_body: The reply is to a ``HEAD``, so it ends with the header
            block no matter what ``Content-Length`` it advertises — see
            :func:`parse_response`.
    """
    var header_end = _find_bytes(buf, _crlfcrlf())
    if header_end < 0:
        return False
    if no_body:
        return True
    var transfer = String(_slice_text(buf, 0, header_end)).lower()
    if transfer.find("transfer-encoding:") >= 0 and transfer.find("chunked") >= 0:
        return _find_bytes_at(buf, _zero_chunk(), header_end + 4) >= 0
    var cl = _header_value_in(buf, header_end, "content-length")
    if cl == "":
        return False
    var want = _parse_int_or_zero(cl)
    return len(buf) >= header_end + 4 + want


def _header_value_in(buf: List[UInt8], header_end: Int, name: String) -> String:
    """Case-insensitive header lookup inside a raw head block."""
    var head = String(_slice_text(buf, 0, header_end))
    var lines = head.split("\r\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        var colon = line.find(":")
        if colon <= 0:
            continue
        var candidate = String(line[byte=0:colon])
        if String(candidate.strip().lower()) == name:
            return String(String(line[byte=colon + 1:]).strip())
    return ""


def _zero_chunk() -> List[UInt8]:
    """Terminating chunk plus its CRLFs (``0\\r\\n\\r\\n``)."""
    var out = List[UInt8]()
    out.append(48)
    out.append(13)
    out.append(10)
    out.append(13)
    out.append(10)
    return out^


def _bind_free_port(
    base_port: Int,
    idle_timeout_ms: Int,
    write_timeout_ms: Int,
    read_body_timeout_ms: Int,
    mut bound: List[Int],
) raises -> HttpServer:
    """Bind the first free port at or above ``base_port``.

    Args:
        base_port: Where to start looking.
        idle_timeout_ms: Reactor idle timer (< 0 keeps flare defaults).
        write_timeout_ms: Reactor write timer (same convention).
        read_body_timeout_ms: Reactor body-wait timer (same convention).
        bound: Receives the port that was claimed.

    Raises:
        ``Error`` when every candidate in range is taken.
    """
    for offset in range(DEFAULT_PORT_TRIES):
        var candidate = base_port + offset
        try:
            var config = _server_config(
                idle_timeout_ms, write_timeout_ms, read_body_timeout_ms
            )
            var srv = HttpServer.bind(
                SocketAddr.localhost(UInt16(candidate)), config^
            )
            bound.append(candidate)
            return srv^
        except:
            continue
    raise Error(
        "no free port near "
        + String(base_port)
        + " after "
        + String(DEFAULT_PORT_TRIES)
        + " attempts"
    )


def _server_config(
    idle_timeout_ms: Int, write_timeout_ms: Int, read_body_timeout_ms: Int
) -> ServerConfig:
    """Reactor timers. Negative means "leave flare's own defaults"."""
    if idle_timeout_ms < 0 and write_timeout_ms < 0 and read_body_timeout_ms < 0:
        return ServerConfig()
    var idle = idle_timeout_ms if idle_timeout_ms >= 0 else 500
    var write = write_timeout_ms if write_timeout_ms >= 0 else 5_000
    # Same value nova serves with, so tests default to production's body
    # policy and only differ from it when a case asks to.
    var body = read_body_timeout_ms if read_body_timeout_ms >= 0 else 30_000
    return ServerConfig(
        idle_timeout_ms=idle,
        write_timeout_ms=write,
        read_body_timeout_ms=body,
    )


def _wait_ready(host: String, port: Int, timeout_ms: Int) raises:
    """Poll until the child accepts connections.

    ``fork_server`` already sleeps past kernel listen setup; this covers
    the slower tail (loaded CI machines) without slowing the happy path:
    it returns on the first successful connect.
    """
    var deadline = _now_ms() + (timeout_ms if timeout_ms > 0 else 10_000)
    while True:
        var addr = SocketAddr(IpAddr(host, False), UInt16(port))
        try:
            var s = TcpStream.connect_timeout(addr, 200)
            s.close()
            return
        except:
            if _now_ms() >= deadline:
                raise Error(
                    "server never came up on "
                    + host
                    + ":"
                    + String(port)
                )
            _sleep_ms(20)


def _sleep_ms(ms: Int):
    """Real sleep, so readiness polling does not burn a core."""
    _ = external_call["usleep", c_int, c_int](c_int(ms * 1000))


def _now_ms() -> Int:
    """Monotonic clock in milliseconds."""
    return Int(perf_counter_ns()) // 1_000_000
