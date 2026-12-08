"""Nova Layer 4: Request wrapper.

Wraps flare's ``Request`` and adds path-param extraction, query-string
parsing, form/multipart parsing, and cookie access so that handlers
receive a single ``NovaRequest`` with all request data already resolved.
"""

from std.python import Python, PythonObject
from nova.core.scope import RequestScope
# Import wire types from their defining submodules, NOT the nova.http
# aggregate: that package's __init__ pulls in http3/client/sse, which import
# nova.core.request — importing it here would close a core<->http cycle.
from nova.http.request import Request
from nova.http.form import FormData, parse_form_urlencoded
from nova.http.multipart import MultipartForm, MultipartPart, parse_multipart_form_data
from nova.http.cookie import Cookie, CookieJar, parse_cookie_header
from json.prelude import loads, Value
from std.collections import Dict, List, Optional


def _ascii_lower(s: String) -> String:
    """ASCII-only lowercase — the form HTTP header names are compared in.

    ``String.lower()`` is the Unicode-aware fold and costs ~110 ns per
    character (2,897 ns for a 29-character header name, measured).
    ``header()`` used to pay it on *every* miss — including headers that are
    absent altogether, which is the common case: the CORS preflight pair is
    read on each request but only sent on preflights. HTTP field names are
    ASCII tokens (RFC 9110 §5.1), so bytes outside ``A-Z`` are copied
    through untouched; a Unicode-aware fold would be wrong here anyway.
    """
    var src = s.as_bytes()
    var n = len(src)
    var buf = List[UInt8](capacity=n)
    for i in range(n):
        var c = src[i]
        if c >= UInt8(65) and c <= UInt8(90):
            buf.append(c + UInt8(32))
        else:
            buf.append(c)
    return String(unsafe_from_utf8=Span[UInt8, _](buf))


def _ascii_lower_eq(s: String, folded: String) -> Bool:
    """True when ``s`` folds to ``folded`` — ``folded`` must already be lowercase.

    The allocation-free counterpart of ``_ascii_lower(s) == folded``: only used
    by the last-ditch scan in ``header()``, where allocating a String per stored
    key would cost more than the comparison it feeds.
    """
    var a = s.as_bytes()
    var b = folded.as_bytes()
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        var c = a[i]
        if c >= UInt8(65) and c <= UInt8(90):
            c += UInt8(32)
        if c != b[i]:
            return False
    return True


struct NovaRequest(Movable):
    """Nova request: copies key fields from flare ``Request`` + route params.

    ``Movable`` but NOT ``Copyable`` — avoids accidental deep copies of
    the body bytes and ``Dict`` fields.
    """
    var method: String
    var url: String
    var body: List[UInt8]
    """Raw request body bytes. Same type as ``flare.http.Request.body``."""
    var path_params: Dict[String, String]
    var query_params: Dict[String, String]
    var headers: Dict[String, String]
    """Copied request headers. Populated by middleware, not from flare
    ``HeaderMap`` (which has no public iteration API)."""
    var state: Dict[String, String]
    """Request-scoped context bag for middleware-to-handler data flow."""
    var validated: Dict[String, String]
    """Field values validated by a route's declared ``Schema``.

    Populated by the dispatcher **before** the handler runs when the route
    was registered with ``schema=``.  Values are the schema's coerced
    strings (see ``ValidationResult.unwrap``); absent when the route has no
    schema, so handlers on plain routes never pay for a dict build.  This
    is why ``validation`` is wired into the dispatcher instead of left as
    a hand-called helper: one declaration at registration, no per-handler
    ``validate``/``is_ok``/``unwrap`` boilerplate.
    """
    var scope: RequestScope
    """Request-scoped Mojo values — the Python-free counterpart of ``di``.

    Typed slots (string / int / bool, plus a ``PythonObject`` escape
    hatch) instead of one untyped dict; see :class:`nova.core.scope.
    RequestScope`.  Reads never raise, writes work through an immutable
    ``req`` binding, and copies of the scope alias the same state — so a
    middleware can read after ``pipeline.next(req^)`` what the handler
    wrote.  **New code should prefer this field**: nothing here touches
    CPython unless you use the object slot.
    """
    var di: PythonObject
    """Dependency injection scope — Python dict ``{key: value}``.

    **Materialised lazily**: an app that never touches DI pays nothing —
    the field starts as ``None`` and :func:`di_ensure` builds the dict on
    first use.  Reading it directly before anything was installed yields
    ``None``, so prefer the typed helpers (``di_get_engine`` …) or call
    :func:`di_ensure` first.  The DI middleware and the session /
    i18n middlewares all ensure it before use.

    Kept for 1.0 compatibility; values that have a Mojo shape belong in
    :attr:`scope` instead."""
    var di_overrides: PythonObject
    """Request-level DI overrides — Python dict ``{key: value}``.

    Also lazily materialised; ``req.di_override()`` and
    :func:`di_ensure_overrides` are the intended entry points.  Each
    key-value pair overwrites the corresponding entry in ``req.di``
    after scope resolution but before the handler."""
    var _di_ready: Bool
    """Whether :func:`di_ensure` has already built the scope dict."""
    var _di_overrides_ready: Bool
    """Whether :func:`di_ensure_overrides` has already built the dict."""
    var _cookie_header: String
    """Cached ``Cookie`` request header for lazy cookie parsing."""
    var _peer_ip: String
    """Kernel-observed peer IP — the address the OS saw on the socket,
    before any ``X-Forwarded-For`` handling."""
    var _trusted_proxies: List[String]
    """Proxy IPs allowed to set ``X-Forwarded-For``.  Empty means no
    proxy trust: ``client_ip()`` always returns the direct peer and a
    spoofed header is simply ignored."""

    def __init__(
        out self,
        req: Request,
        var path_params: Dict[String, String],
        trusted_proxies: List[String] = List[String](),
    ) raises:
        self.method = req.method
        self.url = req.url
        self.body = req.body.copy()
        self.path_params = path_params^
        self.query_params = Dict[String, String]()
        self.headers = Dict[String, String]()
        self.state = Dict[String, String]()
        self.validated = Dict[String, String]()
        self.scope = RequestScope()
        # DI scope / overrides start unmaterialised (``PythonObject()`` is
        # ``None``).  Building two Python dicts here used to be the only
        # unconditional Python work in the request path — an app that never
        # installs DI does not need them, and H3's raw pthread had to take
        # the GIL purely to survive this line.
        self.di = PythonObject()
        self.di_overrides = PythonObject()
        self._di_ready = False
        self._di_overrides_ready = False
        self._cookie_header = ""
        self._peer_ip = String(req.peer.ip)
        self._trusted_proxies = trusted_proxies.copy()

        self._parse_query()

        # Copy commonly-used request headers into the Nova dict.
        # HeaderMap has no public iteration API, so each known key is
        # probed individually. TestClient and middleware depend on these
        # being available via req.header().
        var auth = req.headers.get("Authorization")
        if auth != "":
            self.headers["Authorization"] = auth

        var ct = req.headers.get("Content-Type")
        if ct != "":
            self.headers["Content-Type"] = ct

        var cookie_hdr = req.headers.get("Cookie")
        if cookie_hdr != "":
            self._cookie_header = cookie_hdr
            # Also expose via req.header("Cookie") — the session, i18n and
            # CSRF middleware all read it there (raw value, unparsed).
            self.headers["Cookie"] = cookie_hdr

        # CSRF double-submit header. ``nova.security.CsrfMiddleware`` compares
        # ``req.header(header_name)`` against the ``csrf_token`` cookie, so the
        # header MUST be in this dict — without an explicit grab the kernel
        # middleware reads "" and rejects every unsafe method with 403.
        self._grab_header(req, "X-CSRF-Token")

        # Extended headers for TestClient / debugging convenience.
        self._grab_header(req, "Accept")
        self._grab_header(req, "User-Agent")
        self._grab_header(req, "X-Request-ID")
        self._grab_header(req, "X-Request-Id")
        self._grab_header(req, "Origin")
        self._grab_header(req, "Referer")
        self._grab_header(req, "Content-Length")
        self._grab_header(req, "Content-Type")
        self._grab_header(req, "Authorization")
        self._grab_header(req, "Host")
        # CORS preflight headers
        self._grab_header(req, "Access-Control-Request-Method")
        self._grab_header(req, "Access-Control-Request-Headers")
        # Compression negotiation header
        self._grab_header(req, "Accept-Encoding")
        # i18n locale negotiation (nova.i18n middleware)
        self._grab_header(req, "Accept-Language")
        # Distributed tracing headers (W3C TraceContext — traceparent and
        # tracestate; case-insensitive on the Flare side; stored lowercase so
        # req.header("traceparent") / req.header("tracestate") hits).
        self._grab_header(req, "traceparent")
        self._grab_header(req, "tracestate")
        # MCP SSE long-lived stream session id (GET /mcp handshake).
        self._grab_header(req, "MCP-Session-Id")
        # SSE resumption: browser EventSource echoes this on reconnect.
        self._grab_header(req, "Last-Event-ID")
        # HTTP conditional request (cache middleware 304 revalidation).
        # Both axes have to be here: when a static mount is the core of the
        # onion, the pipeline asks *this* dict — not the Flare request — for
        # them (see ``Pipeline.next``), so either one missing silently
        # degrades every conditional request to a full-body 200.
        self._grab_header(req, "If-None-Match")
        self._grab_header(req, "If-Modified-Since")
        # Byte-range request — read back by StaticFiles when a static
        # mount is the core of the middleware onion.
        self._grab_header(req, "Range")
        # Trusted-proxy resolution (see client_ip()); kept in the header
        # dict so middleware can read it back.
        self._grab_header(req, "X-Forwarded-For")

    def _grab_header(mut self, req: Request, name: String):
        """Copy a single header from a Flare ``Request`` into
        ``self.headers`` if present (no-op when absent).
        Key is stored in original casing from the function argument."""
        var val = req.headers.get(name)
        if val != "":
            self.headers[name] = val
    
    def _parse_query(mut self) raises:
        """Parse the query string from the URL (e.g. ``?key=value&name=nova``)."""
        var qmark = self.url.find("?")
        if qmark == -1:
            return
            
        # Everything after the leading ``?``
        var query_str = self.url[byte=qmark+1:self.url.byte_length()]
        var pairs = query_str.split("&")
        
        for i in range(len(pairs)):
            var pair = pairs[i]
            if pair.byte_length() == 0:
                continue
                
            var eq = pair.find("=")
            if eq != -1:
                var key = pair[byte=0:eq]
                var val = pair[byte=eq+1:pair.byte_length()]
                self.query_params[String(key)] = String(val)
            else:
                # Bare key without ``=`` (e.g. ``?debug``) maps to ""
                self.query_params[String(pair)] = ""

    def param(self, key: String) -> String:
        """
        Get a dynamic path parameter from the route.

        E.g. for route ``/users/{id}`` and request ``/users/123``,
        ``req.param("id")`` returns ``"123"``.  Returns ``""`` when absent.
        """
        var opt_val = self.path_params.find(key)
        if opt_val:
            return opt_val.value()
        return ""
    
    def query(self, key: String) -> String:
        """
        Get a URL query parameter.

        E.g. for request ``/users?role=admin``, ``req.query("role")``
        returns ``"admin"``.  Returns ``""`` when absent.
        """
        var opt_val = self.query_params.find(key)
        if opt_val:
            return opt_val.value()
        return ""
        
    def query_opt(self, key: String) -> Optional[String]:
        var opt_val = self.query_params.find(key)
        if opt_val:
            return opt_val.value()
        return None

    def body_text(self) raises -> String:
        """Return body bytes as a UTF-8-preserving String.

        NUL bytes are replaced with ``?``; all other bytes — including
        multi-byte UTF-8 sequences — are copied through verbatim, so
        JSON request bodies with Chinese/emoji content survive
        byte-exactly (no double-encoding, no ``?`` mangling).
        """
        var acc = List[UInt8](capacity=len(self.body))
        for b in self.body:
            if Int(b) == 0:
                acc.append(UInt8(ord("?")))
            else:
                acc.append(b)
        return String(unsafe_from_utf8=Span[UInt8, _](acc))
    
    def header(self, key: String, default: String = "") -> String:
        """Get an HTTP request header, ignoring case.

        The kernel stores headers under their canonical spelling
        (``Accept-Encoding``) while ``traceparent`` / ``tracestate`` are
        deliberately lowercase, so no single spelling is universal and the
        lookup tries all of them:

        1. the key verbatim — the common case, one dict probe;
        2. the key folded to lowercase — covers a lowercase-stored header
           queried in any casing, and any key already all-lowercase;
        3. a scan folding *what is stored* — the only way to reach a header
           stored canonically (``Content-Type``) from a lowercase query.

        Step 3 is allocation-free but linear, so it only runs on a miss;
        a hit at step 1 or 2 never pays it.
        """
        # Try exact match first
        var opt_val = self.headers.find(key)
        if opt_val:
            return opt_val.value()
        # Fallback: try lowercased key
        var lower_key = _ascii_lower(key)
        if lower_key != key:
            var opt_val2 = self.headers.find(lower_key)
            if opt_val2:
                return opt_val2.value()
        # Last resort: the stored spelling may be canonical. Compare folded
        # forms so an all-caps query reaches it too.
        for kv in self.headers.items():
            if _ascii_lower_eq(kv.key, lower_key):
                return kv.value
        return default

    def peer_ip(self) -> String:
        """The kernel-observed peer address, before any proxy headers."""
        return self._peer_ip

    def client_ip(self) -> String:
        """Best-effort real client IP.

        With no trusted proxies configured (the default), returns the
        direct peer — any ``X-Forwarded-For`` header is ignored, so a
        spoofed header cannot fake an address.

        When ``peer_ip()`` is in the trusted-proxy list, ``X-Forwarded-For``
        is parsed right-to-left and the first hop NOT in the trusted list
        is returned (the nginx/Gin algorithm); if every hop is trusted,
        the leftmost entry (the original client) wins.
        """
        if len(self._trusted_proxies) == 0:
            return self._peer_ip
        # A non-empty trusted list is not permission to believe the header:
        # the TCP peer must be a trusted proxy *first*.  Without this check
        # any client that can reach the server directly forges an address,
        # and every rate limit, audit line and address-based rule keyed off
        # client_ip() sees the forged one.
        if not self._is_trusted(self._peer_ip):
            return self._peer_ip
        var xff = self.header("X-Forwarded-For")
        if xff == "":
            return self._peer_ip
        var parts = xff.split(",")
        for i in range(len(parts) - 1, -1, -1):
            # String.strip() yields a StringSpan — wrap back into a String.
            var hop = String(String(parts[i]).strip())
            if not self._is_trusted(hop):
                return hop
        if len(parts) > 0:
            return String(String(parts[0]).strip())
        return self._peer_ip

    def _is_trusted(self, ip: String) -> Bool:
        for i in range(len(self._trusted_proxies)):
            if self._trusted_proxies[i] == ip:
                return True
        return False
    
    def json(self) raises -> Value:
        """Parses the request body into a high-performance JSON Value."""
        return loads(self.body_text())

    # ── Content-Type & Form/Multipart ─────────────────────────────────

    def content_type(self) -> String:
        """Return the ``Content-Type`` header value, or ``""`` if absent."""
        return self.header("Content-Type")

    def form(self) raises -> FormData:
        """Parse ``application/x-www-form-urlencoded`` request body.

        Returns a ``FormData`` multimap.  The body is decoded via
        ``body_text()`` (ASCII-safe), then parsed per the WHATWG
        application/x-www-form-urlencoded algorithm.

        Returns:
            ``FormData`` with decoded name-value pairs in insertion order.

        Raises:
            ``Error`` if a percent-escape is malformed.
        """
        return parse_form_urlencoded(self.body_text())

    def multipart(self) raises -> MultipartForm:
        """Parse ``multipart/form-data`` request body.

        Extracts the boundary from the ``Content-Type`` header and
        decodes all parts (text fields and file uploads).

        Returns:
            ``MultipartForm`` containing all parts in receive order.

        Raises:
            ``Error`` if the boundary is missing or the body is malformed.
        """
        var ct = self.content_type()
        if ct == "":
            raise Error("multipart: missing Content-Type header")
        return parse_multipart_form_data(self.body, ct)

    # ── Cookie access ────────────────────────────────────────────────

    def cookies(self) raises -> CookieJar:
        """Parse the ``Cookie`` request header into a ``CookieJar``.

        Returns an empty ``CookieJar`` when no ``Cookie`` header is
        present.
        """
        if self._cookie_header == "":
            return CookieJar()
        var cookie_list = parse_cookie_header(self._cookie_header)
        var jar = CookieJar()
        for i in range(len(cookie_list)):
            jar.set(cookie_list[i].copy())
        return jar^

    def cookie(self, name: String) raises -> String:
        """Return the value of the cookie named ``name``, or ``""`` if absent.

        Shorthand for ``req.cookies().get(name)``.
        """
        return self.cookies().get(name)

    def cookie_opt(self, name: String) raises -> Optional[String]:
        """Return ``Some(value)`` if cookie ``name`` exists, else ``None``."""
        var jar = self.cookies()
        var v = jar.get(name)
        if v != "":
            return Optional[String](v)
        return Optional[String]()

    # ── DI scope materialisation ────────────────────────────────────

    def di_ready(self) -> Bool:
        """Whether the DI scope dict has been built (``req.di`` is not ``None``)."""
        return self._di_ready

    def di_overrides_ready(self) -> Bool:
        """Whether the override dict has been built."""
        return self._di_overrides_ready

    def di_ensure(mut self) raises -> PythonObject:
        """Return the DI scope dict, building it on first use.

        Every writer funnels through here (DI middleware, session, i18n), so
        an app that installs none of them never allocates a Python dict.
        """
        if not self._di_ready:
            self.di = Python.dict()
            self._di_ready = True
        return self.di

    def di_ensure_overrides(mut self) raises -> PythonObject:
        """Return the override dict, building it on first use."""
        if not self._di_overrides_ready:
            self.di_overrides = Python.dict()
            self._di_overrides_ready = True
        return self.di_overrides

    def di_install(mut self, scope: PythonObject) raises:
        """Install a resolved scope — called by the DI middleware."""
        self.di = scope
        self._di_ready = True

    # ── DI overrides ────────────────────────────────────────────────

    def di_override(mut self, key: String, value: PythonObject) raises:
        """Register a request-level DI override.

        Overrides the ``key`` entry in ``req.di`` with *value* after
        scope resolution but before the route handler executes.
        Must be called from a middleware that runs **before**
        ``di_middleware`` in the registration order.

        Args:
            key: Dependency key (e.g. ``"db"``, ``"config"``).
            value: Replacement Python object.

        Usage in a test/hook middleware::

            def test_mw(var req, pipeline) raises -> Response:
                # Override the database with an in-memory mock
                var mock = _make_mock_db()
                req.di_override("db", mock)
                return pipeline.next(req^)

            # Register BEFORE di_middleware
            app.add_middleware(MiddlewareHandler(test_mw))
        """
        var overrides = self.di_ensure_overrides()
        _ = overrides.__setitem__(PythonObject(key), value=value)