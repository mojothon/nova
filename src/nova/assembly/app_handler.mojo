"""Nova application handler bridge.

Hosts :class:`NovaAppHandler` — the Flare ``Handler`` adapter that runs
the Nova middleware pipeline per request — plus the :class:`StaticMount`
descriptor and the module-level 404 terminal.  It lives in its own
module so the HTTP/3 server (:mod:`nova.http.http3`) and the developer
facade (:mod:`nova.app`) can share it without a circular import.
"""

from nova.http import Request, Response, Handler
from nova.http import OffloadHandler, allow_header

from std.collections import Optional, List, Dict
from std.memory import ArcPointer

from nova.routing.router import Router
from nova.routing.raw import RawRouteHandler
from nova.core.backpressure import ConcurrencyGate
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.exception import (
    ExceptionHandler, _parse_http_error, _default_error_response,
)
from nova.http.problem import PROBLEM_CONTENT_TYPE, legacy_body, problem
from nova.core.lifecycle import BeforeRequestHook, AfterRequestHook
from nova.http.static import StaticFiles


# ── Helpers ───────────────────────────────────────────────────────────


comptime MISS_ALLOW_STATE_KEY = "nova.method-not-allowed"
"""Request-state slot carrying the ``Allow`` value for a mis-routed request.

Written by ``NovaAppHandler.serve`` when a request matched no route but the
path itself *is* registered under other verbs, and read back by
:func:`_not_found_terminal`. It travels in ``NovaRequest.state`` rather
than as an argument because a pipeline core is stored as a plain
``def(NovaRequest) -> Response`` and cannot carry anything else.

Given the name it will be *seen* by middleware — deliberately, since that
is the point of a state bag — and never leaves the process: nothing here
copies the bag into a response.
"""


def _path_only(url: String) -> String:
    """Strip the query string from *url* for exact route lookups."""
    var q = url.find("?")
    if q >= 0:
        return String(url[byte=0:q])
    return url


def _any_python_middleware(middlewares: List[MiddlewareHandler]) -> Bool:
    """Whether any middleware in *middlewares* declined to promise purity.

    A module-level helper rather than a method so the constructor can
    call it while ``out self`` is still being filled in.

    Since 4.2 middleware may vouch for itself
    (:attr:`~nova.middlewares.pipeline.MiddlewareHandler.python_free`); Nova's
    own eight do, having no Python contact anywhere in their call graph.
    Silence is not a promise — anything unmarked still counts here, so a
    third-party middleware behaves exactly as it did before.
    """
    for i in range(len(middlewares)):
        if not middlewares[i].python_free:
            return True
    return False


# ── Static mount descriptor ──────────────────────────────────────────


struct StaticMount(Copyable, Movable):
    """Describes one static-file mount point.

    Fields:
        prefix: URL prefix that maps to a static directory.
        handler: The static file server.
        middleware: Whether responses from this mount travel back out
            through the middleware chain. ``True`` (default) — the file
            is the core of the onion, so compression / CORS / security
            headers apply and a middleware may short-circuit before the
            file is read. ``False`` restores the old bypass (file
            served straight to the socket, after-hooks only) for hot
            mounts where the per-request wrapper cost is not worth it.
    """

    var prefix: String
    var handler: StaticFiles
    var middleware: Bool

    def __init__(
        out self,
        var prefix: String,
        var handler: StaticFiles,
        middleware: Bool = True,
    ):
        self.prefix = prefix^
        self.handler = handler^
        self.middleware = middleware


# ── Nova application handler ─────────────────────────────────────────


struct NovaAppHandler(OffloadHandler, Movable):
    """Bridges Flare ``Handler`` to Nova's middleware pipeline per request.

    One instance is created per ``Nova.run()`` call.  It implements the
    ``OffloadHandler`` trait (``serve`` + ``wants_offload``) so it can be
    passed to Flare's ``HttpServer.serve()`` *and*
    ``HttpServer.serve_offload()``.
    """

    var router: Router
    var middlewares: List[MiddlewareHandler]
    var exception_handlers: Dict[Int, ExceptionHandler]
    var before_hooks: List[BeforeRequestHook]
    var after_hooks: List[AfterRequestHook]
    var max_body_size: Optional[Int]
    var static_mounts: List[StaticMount]
    var trusted_proxies: List[String]
    """Proxy IPs allowed to set ``X-Forwarded-For``.  Empty = no proxy
    trust; ``NovaRequest.client_ip()`` then always returns the direct
    peer (spoof-proof by construction)."""
    var legacy_error_bodies: Bool
    """``True`` = put the 1.x body back on the errors this dispatcher
    fills in itself.  Set by
    :meth:`nova.app.Nova.use_legacy_error_bodies`, which also installs
    the middleware that answers for everything inside the chain."""
    var _no_gate: ConcurrencyGate
    """Disabled gate handed to routes without an admission cap, so the
    hot path never allocates one per request."""
    var _has_raw: Bool
    """Cached ``router.raw.count() > 0`` — lets the per-request raw
    lookup (and the string it builds) be skipped entirely for apps that
    never registered a raw route."""
    var _raw_offload: Bool
    """Cached ``router.raw.has_offload()`` — gates ``wants_offload``."""
    var _python_features: Bool
    """Cached "something that runs on *every* request may reach CPython":
    middleware that declined to promise purity, before/after hooks,
    static mounts and exception handlers.  Hooks and mounts cannot be
    inspected at all; middleware can vouch for itself since 4.2
    (:attr:`~nova.middlewares.pipeline.MiddlewareHandler.python_free`), so
    only the *unpromised* ones count.  None of them is per-route, so any
    one of them rules out a per-route promise — see :meth:`python_free`."""
    var _serves_python: Bool
    """Cached "handling a request may reach CPython" — see
    :meth:`serves_python`.  ``False`` used to require an app made
    entirely of raw routes; since 2.1 it also holds for an app whose
    ordinary routes all declared themselves Python-free (V2-10)."""

    def __init__(
        out self,
        var router: Router,
        var middlewares: List[MiddlewareHandler],
        var exception_handlers: Dict[Int, ExceptionHandler],
        var before_hooks: List[BeforeRequestHook],
        var after_hooks: List[AfterRequestHook],
        var max_body_size: Optional[Int],
        var static_mounts: List[StaticMount],
        var trusted_proxies: List[String],
        legacy_error_bodies: Bool = False,
    ):
        self.router = router^
        self.middlewares = middlewares^
        self.exception_handlers = exception_handlers^
        self.before_hooks = before_hooks^
        self.after_hooks = after_hooks^
        self.max_body_size = max_body_size^
        self.static_mounts = static_mounts^
        self.trusted_proxies = trusted_proxies^
        self.legacy_error_bodies = legacy_error_bodies
        self._no_gate = ConcurrencyGate(0)
        self._has_raw = self.router.raw.count() > 0
        self._raw_offload = self.router.raw.has_offload()
        self._python_features = (
            _any_python_middleware(self.middlewares)
            or len(self.before_hooks) > 0
            or len(self.after_hooks) > 0
            or len(self.static_mounts) > 0
            or len(self.exception_handlers) > 0
        )
        # An ordinary route handler is an arbitrary closure, so a route
        # counts as Python-bound until its author says otherwise —
        # ``app.get(..., python_free=True)``.
        self._serves_python = (
            self._python_features or self.router.undeclared_routes() > 0
        )

    def serve(self, req: Request) raises -> Response:
        # 0. Snapshot method + path for hooks / error reporting
        var method = String(req.method)
        var url = String(req.url)

        # 0-raw. Raw (pure-Mojo) lane: no NovaRequest, no middleware, no
        # DI, no hooks — and therefore no Python.  Everything on this
        # path may run on a worker pthread, where Python interop would
        # be a segfault rather than an error.
        var raw_hit: Optional[RawRouteHandler] = Optional[RawRouteHandler]()
        if self._has_raw:
            raw_hit = self.router.raw.lookup(method, _path_only(url))
        if raw_hit:
            return self._serve_raw(raw_hit.take(), req, url)

        # 0a. Run before_request hooks (if any).
        if len(self.before_hooks) > 0:
            for i in range(len(self.before_hooks)):
                _ = self.before_hooks[i].f(method, url)

        # 0b. Enforce max_body_size BEFORE copying body bytes.
        if self.max_body_size:
            var limit = self.max_body_size.value()
            if len(req.body) > limit:
                var error_resp = self._dispatch_error(
                    method, url, 413,
                    "Request body too large (limit: "
                    + String(limit) + " bytes, received: "
                    + String(len(req.body)) + " bytes)",
                )
                return self._apply_after_hooks(error_resp^, 0)

        # 0c. Static file serving (before router match).
        #
        # The file is the *core of the onion*, not a short-circuit in
        # front of it: with middleware installed the response travels
        # back out through the chain, so compression, CORS, security
        # headers and user middleware all apply — and a middleware can
        # still answer (401, 304, preflight) before the file is opened.
        # Only mounts registered with ``middleware=False`` — and apps
        # with no middleware at all — take the old direct path.
        if len(self.static_mounts) > 0:
            for i in range(len(self.static_mounts)):
                var sm = self.static_mounts[i].copy()
                if url.startswith(sm.prefix):
                    var rel = String(url[byte=sm.prefix.byte_length():url.byte_length()])
                    if not sm.middleware or len(self.middlewares) == 0:
                        try:
                            var sf_resp = sm.handler.serve(
                                rel,
                                req.headers.get("If-None-Match"),
                                req.headers.get("If-Modified-Since"),
                                req.headers.get("Range"),
                                method,
                            )
                            var sf_done = _ensure_problem_body(sf_resp^, method, url, self.legacy_error_bodies)
                            return self._apply_after_hooks(sf_done^, 0)
                        except e:
                            var sf_msg = String(e)
                            var sf_parsed = _parse_http_error(sf_msg)
                            var sf_error = self._dispatch_error(
                                method, url, sf_parsed.status_code, sf_parsed.detail,
                            )
                            return self._apply_after_hooks(sf_error^, 0)
                    var sf_mw = List[MiddlewareHandler]()
                    for j in range(len(self.middlewares)):
                        sf_mw.append(self.middlewares[j].copy())
                    var sf_pipeline = Pipeline(
                        sf_mw^,
                        _not_found_terminal,
                        static=Optional(sm.handler),
                        static_rel=rel,
                    )
                    var sf_req = NovaRequest(
                        req, Dict[String, String](), self.trusted_proxies
                    )
                    try:
                        var sf_resp = sf_pipeline.next(sf_req^)
                        var sf_done = _ensure_problem_body(sf_resp^, method, url, self.legacy_error_bodies)
                        return self._apply_after_hooks(sf_done^, 0)
                    except e:
                        var sf_msg = String(e)
                        var sf_parsed = _parse_http_error(sf_msg)
                        var sf_error = self._dispatch_error(
                            method, url, sf_parsed.status_code, sf_parsed.detail,
                        )
                        return self._apply_after_hooks(sf_error^, 0)

        # 1. Match route FIRST (extracts path params).
        #    For OPTIONS requests to unregistered routes, we still
        #    build the pipeline so CORS middleware can intercept.
        var params = Dict[String, String]()
        var handler_idx_opt = self.router.match(req, params)

        # 1b. On a miss: is the *path* known under some other verb?  Settled
        #     here — before the middlewares run, since it depends only on the
        #     routing table, and only ever paid by requests that matched
        #     nothing. Empty ⇒ genuinely unknown path ⇒ 404 as before.
        var miss_allow = String("")
        if not handler_idx_opt:
            var allowed = self.router.allowed_methods(req)
            if len(allowed) > 0:
                miss_allow = allow_header(allowed)

        # 2. Clone middleware list for request-local state.
        var mw_clone = List[MiddlewareHandler]()
        for i in range(len(self.middlewares)):
            mw_clone.append(self.middlewares[i].copy())

        # 3. Build pipeline — use matched handler or 404 fallback.
        if handler_idx_opt:
            var handler_idx = handler_idx_opt.take()
            # 3a. Backpressure: reject instead of queueing when this
            # route has hit its concurrency cap.
            var gate = self._no_gate
            var gate_opt = self.router.gate(handler_idx)
            if gate_opt:
                gate = gate_opt.value()
            if not gate.try_acquire():
                var busy = self._dispatch_error(
                    method, url, 503,
                    "Too many concurrent requests for this route",
                )
                busy.headers.set("Retry-After", "1")
                return self._apply_after_hooks(busy^, 0)
            var pipeline = Pipeline(
                mw_clone^,
                self.router.handlers[handler_idx].f,
            )
            var nova_req = NovaRequest(req, params^, self.trusted_proxies)

            # 2a. Declared-schema validation (FastAPI-style auto-422).
            # Runs on the assembled NovaRequest, before the pipeline core:
            # a body that fails validation never reaches the handler.  The
            # validated field dict is injected into req.validated so the
            # handler skips the validate/is_ok/unwrap boilerplate.  Routes
            # registered without a schema keep the exact old path.
            var route_schema = self.router.handlers[handler_idx].schema.copy()
            if route_schema:
                try:
                    var result = route_schema.value().validate(nova_req.json())
                    if not result.is_ok():
                        var invalid = result.error_response()
                        gate.release()
                        return self._apply_after_hooks(invalid^, 0)
                    nova_req.validated = result.unwrap()
                except e:
                    # Malformed / non-JSON body -> 422, never a 500.
                    gate.release()
                    var bad = _default_error_response(
                        422, "Invalid JSON body: " + String(e)
                    )
                    return self._apply_after_hooks(bad^, 0)

            try:
                var resp = pipeline.next(nova_req^)
                gate.release()
                var done = _ensure_problem_body(resp^, method, url, self.legacy_error_bodies)
                return self._apply_after_hooks(done^, 0)
            except e:
                gate.release()
                var msg = String(e)
                var parsed = _parse_http_error(msg)
                var error_resp = self._dispatch_error(
                    method, url, parsed.status_code, parsed.detail,
                )
                return self._apply_after_hooks(error_resp^, 0)

        # No route matched — still run through middlewares (e.g. CORS).
        if len(mw_clone) == 0:
            # No middlewares — answer directly. 405 rather than 404 when the
            # path exists under other verbs; it goes through the same error
            # dispatch as every other status, so a registered 405 handler
            # sees it, and Allow is added to whatever that produced.
            if miss_allow != "":
                var denied = self._dispatch_error(
                    method, url, 405, method + " " + url
                    + " -> allowed: " + miss_allow,
                )
                denied.headers.set("Allow", miss_allow)
                return self._apply_after_hooks(denied^, 0)
            var error_resp = self._dispatch_error(
                method, url, 404, "Route not found",
            )
            return self._apply_after_hooks(error_resp^, 0)

        # With middlewares: build pipeline with the miss terminal, which
        # decides 404 vs 405 from what we left in the request state above.
        var pipeline = Pipeline(mw_clone^, _not_found_terminal)
        var nova_req = NovaRequest(req, params^, self.trusted_proxies)
        if miss_allow != "":
            nova_req.state[String(MISS_ALLOW_STATE_KEY)] = miss_allow
        try:
            var resp = pipeline.next(nova_req^)
            var done = _ensure_problem_body(resp^, method, url, self.legacy_error_bodies)
            return self._apply_after_hooks(done^, 0)
        except e:
            var msg = String(e)
            var parsed = _parse_http_error(msg)
            var error_resp = self._dispatch_error(
                method, url, parsed.status_code, parsed.detail,
            )
            return self._apply_after_hooks(error_resp^, 0)

    def serveable_on_thread(self) -> Bool:
        """Whether every request this handler serves stays in Mojo.

        Concurrent TLS dispatch runs each connection on its own pthread,
        where Python interop is a hang or a segfault rather than an
        error — so it is only safe when nothing on the path can reach
        Python. That rules out middleware, hooks, static mounts and
        exception handlers (see :meth:`serves_python`), and it also rules
        out **ordinary routes**: those build a ``NovaRequest`` and a DI
        scope, both of which cross into Python even when the route was
        declared ``python_free``. Raw routes qualify — that is the same
        property ``offload=True`` already relies on.
        """
        if self.serves_python():
            return False
        if not self._has_raw:
            return False
        try:
            if len(self.router.walk_routes()) > 0:
                return False
        except:
            return False
        return True

    def serves_python(self) -> Bool:
        """Whether handling a request may reach CPython.

        Cached at construction time.  Two things make the answer
        ``True``:

        - A feature that runs on *every* request and cannot be
          inspected: before/after hooks, static mounts and exception
          handlers (DI, session data, i18n catalogs and Jinja2 templates
          all arrive as middleware of that kind). Middleware itself
          leaves this list once it promises purity — see
          :attr:`~nova.middlewares.pipeline.MiddlewareHandler.python_free` —
          so since 4.2 only the middleware that stays silent counts.
        - An ordinary route that made no promise.  Its handler is an
          arbitrary closure — Nova cannot look inside it, so a route
          counts as Python-bound until the author declares otherwise
          with ``app.get(..., python_free=True)``.

        ``False`` therefore means: this app installs none of those
        features, and every ordinary route it has declared itself
        Python-free (an app made only of raw routes qualifies trivially
        — it has no ordinary routes at all).

        Used by the HTTP/3 reactor to decide whether it must hold the
        GIL — see :meth:`python_free`.
        """
        return self._serves_python

    def python_free(self, method: String, url: String) -> Bool:
        """Whether serving *this* request provably touches no Python.

        ``True`` in exactly three situations:

        - The app never bound Python at all (:meth:`serves_python` is
          ``False``) — then every request is Python-free, the 404 path
          included, because it falls through to the built-in error
          response.
        - This request matches a raw route.  Raw routes bypass
          ``NovaRequest``, middleware, DI and hooks entirely, so they
          are Python-free by the same contract the offload lane rides
          on — whatever else the app registered is irrelevant.
        - This request matches an ordinary route that declared
          ``python_free=True``, the app installs no hook, static mount
          or exception handler, and every installed middleware promises
          purity in turn.  The promise has to cover the whole path the
          request takes, and middleware does run before the handler no
          matter which route matched — but one that vouches for itself
          is part of a path that stays Python-free.

        Anything else answers ``False``.  Deliberately conservative: on
        a raw pthread a wrong ``True`` is a segfault, not an exception
        anyone can catch, so doubt resolves to holding the GIL.  That
        is also why purity is *declared* rather than inferred — the only
        way to know what an arbitrary closure does is to ask whoever
        wrote it.
        """
        if not self._serves_python:
            return True
        if self._has_raw:
            try:
                if self.router.raw.lookup(method, _path_only(url)):
                    return True
            except:
                return False
        if self._python_features:
            return False
        if len(self.router.pure) > 0:
            try:
                if self.router.declares_pure(method, _path_only(url)):
                    return True
            except:
                return False
        return False

    def wants_offload(self, ref req: Request) -> Bool:
        """Park raw routes that asked for it; keep everything else inline.

        Only routes registered through ``Router.add_raw`` with
        ``offload=True`` are handed to a worker pthread.  Everything
        else — the whole NovaRequest/middleware/DI pipeline — stays on
        the reactor thread, because that pipeline calls into CPython and
        a Mojo pthread has no thread state to call into.
        """
        if not self._raw_offload:
            return False
        try:
            var hit = self.router.raw.lookup(
                String(req.method), _path_only(String(req.url))
            )
            if hit:
                return hit.value().offload
        except:
            return False
        return False

    def _serve_raw(
        self, var route: RawRouteHandler, req: Request, url: String,
    ) raises -> Response:
        """Run a raw (pure-Mojo) route: no NovaRequest, no middleware.

        Safe to run on a worker pthread — nothing on this path touches
        Python.  The admission gate is honoured here too, so a capped
        raw route sheds load instead of filling the offload pool.
        """
        if self.max_body_size:
            var limit = self.max_body_size.value()
            if len(req.body) > limit:
                return _default_error_response(413, "Request body too large")
        if not route.gate.try_acquire():
            var busy = _default_error_response(
                503, "Too many concurrent requests for this route"
            )
            busy.headers.set("Retry-After", "1")
            return busy^
        try:
            var resp = route.f(req)
            route.gate.release()
            return resp^
        except e:
            route.gate.release()
            return _default_error_response(500, String(e))

    def _apply_after_hooks(
        self, var resp: Response, index: Int,
    ) raises -> Response:
        """Tail-recursively apply after_request hooks to *resp*."""
        if index >= len(self.after_hooks):
            return resp^
        var next_resp = self.after_hooks[index].f(resp^)
        return self._apply_after_hooks(next_resp^, index + 1)

    def _dispatch_error(
        self, method: String, path: String, status: Int, detail: String,
    ) raises -> Response:
        """Resolve the exception handler for *status* and produce a response."""
        var h = self.exception_handlers.find(status)
        if h:
            return h.value().f(method, path, status, detail)
        return _default_error_response(status, detail, instance=_path_only(path))


# ══════════════════════════════════════════════════════════════════════════════
# Module-level 404 terminal handler for the onion pipeline.
# It MUST be ``raises thin`` because ``Pipeline.handler`` stores a
# ``def(NovaRequest) raises thin -> Response`` function pointer.
# We construct the ``Response`` in the simplest possible way to stay
# within the ``raises thin`` boundary.
# ══════════════════════════════════════════════════════════════════════════════

def _not_found_terminal(req: NovaRequest) raises -> Response:
    """Terminal for a request that matched no route: bare 404, or 405 + Allow.

    Middlewares (CORS etc.) may have already side-effected the pipeline by
    the time we are called, so whatever we return still belongs to the
    response chain — that is also why the decision cannot be made behind
    their backs by returning early in ``serve``.

    Which status applies is settled before the chain runs and handed over
    in ``req.state`` under :data:`MISS_ALLOW_STATE_KEY`: a pipeline core
    is a plain function of the request and takes no arguments of its own,
    and the request's state bag is precisely the channel for this kind of
    dispatcher-to-core handoff. No key ⇒ the path itself is unknown ⇒ 404.
    """
    var allow_opt = req.state.find(String(MISS_ALLOW_STATE_KEY))
    if allow_opt:
        var denied = Response(status=405, reason="Method Not Allowed")
        denied.headers.set("Allow", String(allow_opt.value()))
        return denied^
    var r = Response(status=404, reason="Not Found")
    return r^


def _ensure_problem_body(
    var resp: Response, method: String, url: String, legacy: Bool,
) raises -> Response:
    """Give a bodyless error response the default problem document.

    :func:`_not_found_terminal` cannot build one itself: it is
    ``raises thin`` (a pipeline core is stored as such a function
    pointer), and every way of rendering a problem document allocates.
    The dispatcher fills it in here instead, on the way out — which is
    also the only place that knows the method and URL that produced it.

    Only responses carrying **neither** a body nor a ``Content-Type``
    are touched: anything that answered with a body of its own has
    already decided what the client should see, and this must not
    second-guess a handler or a middleware that wrote one.

    ``legacy`` is :meth:`nova.app.Nova.use_legacy_error_bodies` reaching
    down to the one path no middleware can rewrite: render the 1.x body
    instead.  It goes through
    :func:`nova.http.problem.legacy_body` rather than building the old
    string twice, so both shapes say the same thing.
    """
    if resp.status < 400:
        return resp^
    if len(resp.body) > 0:
        return resp^
    if String(resp.headers.get("Content-Type")).byte_length() > 0:
        return resp^

    var allow = String(resp.headers.get("Allow"))
    var detail: String
    if allow.byte_length() > 0:
        detail = (
            method + " " + url + " is not allowed here (allowed: " + allow
            + ")"
        )
    else:
        detail = "No route matches " + method + " " + url
    # Rendered here rather than via ``to_response()`` because taking that
    # response's body out of the middle of it would strand the rest.
    var doc = problem(resp.status, detail, instance=_path_only(url)).to_json()
    var out = legacy_body(resp.status, doc) if legacy else String(doc)
    var content_type = (
        "application/json; charset=utf-8" if legacy else PROBLEM_CONTENT_TYPE
    )
    var body = List[UInt8]()
    for b in out.as_bytes():
        body.append(b)
    resp.body = body^
    resp.headers.set("Content-Type", content_type)
    resp.headers.set("Content-Length", String(out.byte_length()))
    return resp^


# ══════════════════════════════════════════════════════════════════════════════
# Shared handler wrapper — lets the TCP serve loop and the HTTP/3
# background thread share ONE NovaAppHandler instance through an
# ArcPointer (the app handler itself is move-only: its Router is not
# Copyable, so it cannot be duplicated).
# ══════════════════════════════════════════════════════════════════════════════


struct SharedNovaHandler(OffloadHandler, Movable):
    """``Handler`` adapter that serves requests through a shared
    :class:`NovaAppHandler` held in an ``ArcPointer``.

    The TCP serve loop and the HTTP/3 background pthread each hold their
    own ``ArcPointer`` copy pointing at the same handler, so routes,
    middleware, hooks and exception handlers behave identically on both
    transports.  Only used when HTTP/3 is enabled; otherwise
    :class:`NovaAppHandler` is passed to the serve loop directly.
    """

    var arc: ArcPointer[NovaAppHandler]

    def __init__(out self, var arc: ArcPointer[NovaAppHandler]):
        self.arc = arc^

    def serve(self, req: Request) raises -> Response:
        return self.arc[].serve(req)

    def wants_offload(self, ref req: Request) -> Bool:
        """Delegate the admission decision to the shared app handler."""
        return self.arc[].wants_offload(req)

    def has_offload(self) -> Bool:
        """``True`` when the app registered at least one offloaded route."""
        return self.arc[].router.raw.has_offload()

    def serveable_on_thread(self) -> Bool:
        """Delegate the concurrent-TLS admission check to the app handler."""
        return self.arc[].serveable_on_thread()
