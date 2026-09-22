"""In-process test client for Nova applications.

``TestClient`` wraps a ``NovaAppHandler`` and synthesises
``flare.http.Request`` objects that flow through the full middleware
pipeline and router — no TCP, no reactor, no port assignment.

Usage::

    var app = Nova()
    app.get("/hello", lambda req: text("world"))
    var client = TestClient.from_app(app)
    var resp = client.get("/hello")
    assert_equal(resp.status, 200)
    assert_equal(body_text(resp), "world")

The client supports the seven standard HTTP methods (GET, POST, PUT,
PATCH, DELETE, HEAD, OPTIONS); each accepts an optional body and
optional headers, and returns the captured ``Response``.

Response helpers:

- ``body_text(resp)``  — decode body bytes into a ``String``.
- ``body_json(resp)``  — parse body as JSON into a ``json.prelude.Value``.
- ``body_lines(resp)`` — split body into lines (useful for SSE / NDJSON).

Construction alternatives:

- ``TestClient.from_app(mut app)`` — consume a ``Nova`` instance, extracting
  its router + middlewares (the app is no longer useable afterward).
- ``TestClient(handler)`` — wrap a pre-built ``NovaAppHandler`` directly.
"""

from std.collections import List
from std.memory import unsafe_memcpy

from nova.http import Request, Response, HeaderMap
from flare.net import SocketAddr, IpAddr
from json.prelude import loads, Value

from nova.core.request import NovaRequest
from nova.app import Nova, NovaAppHandler, StaticMount
from nova.core.lifecycle import BeforeRequestHook, AfterRequestHook
from nova.testing.cookies import TestCookieJar


# ═══════════════════════════════════════════════════════════════════
#  Handler extraction (shared with the transport-level client)
# ═══════════════════════════════════════════════════════════════════


def handler_from_app(mut app: Nova) raises -> NovaAppHandler:
    """Extract the composed handler out of a configured ``Nova`` app.

    Takes the router, middleware list, exception handlers, per-request
    hooks and static mounts out of ``app`` (exactly what ``Nova.run()``
    hands to the server) and returns them as one ``NovaAppHandler``.

    Shared by both test clients — the in-process one and the transport
    level one — so "same app, two transports" cannot drift: whichever
    client you pick, the composition rules are the same function.

    After this call the original ``app`` is no longer useable: its
    internals have been moved out.
    """
    var router = app.router.take()
    var middlewares = app.middlewares.take()
    var exception_handlers = app.exception_handlers.take()
    var before_hooks = app.before_request_hooks.take()
    var after_hooks = app.after_request_hooks.take()
    var static_mounts = app.static_mounts.take()
    # max_body_size may be empty (not set) — guard the take()
    var max_body_size: Optional[Int]
    if app.max_body_size:
        max_body_size = Optional(app.max_body_size.take())
    else:
        max_body_size = Optional[Int]()
    var trusted_proxies = app.trusted_proxies.take()
    var legacy = app.legacy_error_bodies
    return NovaAppHandler(
        router^, middlewares^, exception_handlers^,
        before_hooks^, after_hooks^, max_body_size^,
        static_mounts^, trusted_proxies^, legacy,
    )


# ═══════════════════════════════════════════════════════════════════
#  Body helpers
# ═══════════════════════════════════════════════════════════════════


@always_inline
def _bytes_to_string(bytes: List[UInt8]) raises -> String:
    """Bulk-copy ``List[UInt8]`` into a ``String`` (byte-exact UTF-8)."""
    return String(unsafe_from_utf8=Span[UInt8, _](bytes))


def body_text(resp: Response) raises -> String:
    """Decode the response body bytes as a UTF-8 ``String``.

    Returns ``""`` when the body is empty.
    """
    return _bytes_to_string(resp.body)


# ── JSON body extraction ──────────────────────────────────────


def body_json(resp: Response) raises -> Value:
    """Parse the response body as JSON.

    Returns:
        A ``json.prelude.Value`` representing the parsed document.

    Raises:
        ``Error`` if the body is not valid JSON.
    """
    var text = _bytes_to_string(resp.body)
    return loads(text)


# ── Line splitting (SSE / NDJSON) ────────────────────────────


def body_lines(resp: Response) raises -> List[String]:
    """Split the response body into lines.

    Returns an empty list when the body is empty.  Trailing empty
    lines are trimmed.  Each line is a raw ``String`` — no SSE or
    NDJSON parsing is applied.
    """
    var text = _bytes_to_string(resp.body)
    if text == "":
        return List[String]()
    var slices = text.split("\n")
    var lines = List[String]()
    for i in range(len(slices)):
        var s = String(slices[i])
        lines.append(s)
    # Trim trailing empty lines (common when body ends with \n).
    while len(lines) > 0 and lines[len(lines) - 1] == "":
        var _ = lines.pop()
    return lines^


# ═══════════════════════════════════════════════════════════════════
#  TestClient
# ═══════════════════════════════════════════════════════════════════


struct TestClient(Movable):
    """In-process test client that routes through Nova's full pipeline.

    Holds a ``NovaAppHandler`` (router + middlewares) and synthesises
    ``flare.http.Request`` objects per test call.  Every request flows
    through the same middleware pipeline that a real server would use.

    ``expose_errors`` is always ``True`` so handler-level exceptions
    surface in the response body rather than being swallowed — the
    same test-mode affordance that Flare's ``TestClient`` provides.

    Cookie jar: the client keeps a browser-like session by collecting
    every ``Set-Cookie`` header from responses and injecting the stored
    cookies on the next request — no manual ``Cookie`` header plumbing.
    An explicit ``Cookie`` header passed to ``request()`` takes
    precedence over the jar (callers can still hand-roll headers).
    Cookies sent with ``Max-Age=0`` (or an expired ``Expires``) are
    dropped from the jar, mirroring ``nova.session`` destroy semantics.

    Fields:
        handler: The composed ``NovaAppHandler`` (private).
        _jar: Cookie storage shared with the transport-level client.
    """

    var handler: NovaAppHandler
    var _jar: TestCookieJar

    # ── Constructors ──────────────────────────────────────────

    def __init__(out self, var handler: NovaAppHandler):
        """Wrap a pre-built ``NovaAppHandler`` directly.

        Use this when you already have a handler and just need the
        convenience methods.  For most tests, prefer ``from_app()``.
        """
        self.handler = handler^
        self._jar = TestCookieJar()

    @staticmethod
    def from_app(mut app: Nova) raises -> TestClient:
        """Consume a ``Nova`` application and return a ``TestClient``.

        Extracts the router, middleware list, exception handlers, and
        per-request hooks from the app (matching what ``Nova.run()``
        does internally), then constructs a ``NovaAppHandler``.  After
        this call the original ``app`` is no longer useable — its
        internals have been moved.

        Args:
            app: A fully-configured ``Nova`` instance.

        Returns:
            ``TestClient`` ready to issue requests.
        """
        return TestClient(handler_from_app(app))

    # ── Core request method ───────────────────────────────────

    def request(
        mut self,
        method: String,
        path: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> Response:
        """Synthesise a ``Request`` and run it through the handler.

        The peer address is fixed to ``127.0.0.1:0`` and
        ``expose_errors`` is ``True`` — matching Flare's test-mode
        convention so handler-level errors appear in the body.

        Args:
            method: HTTP method (e.g. ``"GET"``, ``"POST"``).
            path: Request path, optionally with query string
                (e.g. ``"/users?role=admin"``).
            body: Raw request body bytes.
            headers: Request headers as a ``HeaderMap``.

        Returns:
            The ``Response`` produced by the full middleware +
            handler pipeline.
        """
        var req = Request(
            method=method,
            url=path,
            body=body^,
            version=String("HTTP/1.1"),
            peer=SocketAddr(IpAddr("127.0.0.1", False), UInt16(0)),
            expose_errors=True,
        )
        # Cookie jar: inject stored cookies unless the caller supplied an
        # explicit Cookie header (explicit wins, preserving hand-rolled tests).
        if headers.get("Cookie") == "" and not self._jar.is_empty():
            headers.set("Cookie", self._jar.header_value())
        req.headers = headers^
        var resp = self.handler.serve(req)
        self._jar.absorb(resp)
        return resp^

    # ── Cookie jar ─────────────────────────────────────────────

    def cookie_header(self) -> String:
        """The ``Cookie`` value the next request would send (``a=1; b=2``).

        Useful when a test wants to assert on the jar without making a
        request — e.g. "after login the client holds a signed session".
        """
        return self._jar.header_value()

    def cookie(self, name: String) -> String:
        """Return the jar value for ``name``, or ``""`` if absent.

        Mirrors ``HeaderMap.get`` semantics so tests can assert on an
        empty string meaning "no cookie".
        """
        return self._jar.get(name)

    def set_cookie(mut self, name: String, value: String) raises:
        """Insert or replace a cookie in the jar manually.

        Useful for seeding a signed session cookie before the first
        request (e.g. when the handshake endpoint is not part of the
        test).
        """
        self._jar.set(name, value)

    def clear_cookies(mut self):
        """Empty the jar."""
        self._jar.clear()

    # ── HTTP method shortcuts ─────────────────────────────────

    def get(
        mut self, path: String, var headers: HeaderMap = HeaderMap()
    ) raises -> Response:
        """Issue a ``GET`` request."""
        return self.request(String("GET"), path, headers=headers^)

    def head(
        mut self, path: String, var headers: HeaderMap = HeaderMap()
    ) raises -> Response:
        """Issue a ``HEAD`` request."""
        return self.request(String("HEAD"), path, headers=headers^)

    def options(
        mut self, path: String, var headers: HeaderMap = HeaderMap()
    ) raises -> Response:
        """Issue an ``OPTIONS`` request."""
        return self.request(String("OPTIONS"), path, headers=headers^)

    def post(
        mut self,
        path: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> Response:
        """Issue a ``POST`` request with an optional body."""
        return self.request(String("POST"), path, body=body^, headers=headers^)

    def put(
        mut self,
        path: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> Response:
        """Issue a ``PUT`` request with an optional body."""
        return self.request(String("PUT"), path, body=body^, headers=headers^)

    def patch(
        mut self,
        path: String,
        var body: List[UInt8] = List[UInt8](),
        var headers: HeaderMap = HeaderMap(),
    ) raises -> Response:
        """Issue a ``PATCH`` request with an optional body."""
        return self.request(String("PATCH"), path, body=body^, headers=headers^)

    def delete(
        mut self, path: String, var headers: HeaderMap = HeaderMap()
    ) raises -> Response:
        """Issue a ``DELETE`` request."""
        return self.request(String("DELETE"), path, headers=headers^)
