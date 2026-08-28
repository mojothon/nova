"""Nova application handler bridge.

Hosts :class:`NovaAppHandler` — the Flare ``Handler`` adapter that runs
the Nova middleware pipeline per request — plus the :class:`StaticMount`
descriptor and the module-level 404 terminal.  It lives in its own
module so the HTTP/3 server (:mod:`nova.http.http3`) and the developer
facade (:mod:`nova.app`) can share it without a circular import.
"""

from flare.http import Request, Response, Handler

from std.collections import Optional, List, Dict
from std.memory import ArcPointer

from nova.routing.router import Router
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.exception import (
    ExceptionHandler, _parse_http_error, _default_error_response,
)
from nova.core.lifecycle import BeforeRequestHook, AfterRequestHook
from nova.http.static import StaticFiles


# ── Static mount descriptor ──────────────────────────────────────────


struct StaticMount(Copyable, Movable):
    """Describes one static-file mount point.

    Fields:
        prefix: URL prefix that maps to a static directory.
        handler: The static file server.
    """

    var prefix: String
    var handler: StaticFiles

    def __init__(out self, var prefix: String, var handler: StaticFiles):
        self.prefix = prefix^
        self.handler = handler^


# ── Nova application handler ─────────────────────────────────────────


struct NovaAppHandler(Handler, Movable):
    """Bridges Flare ``Handler`` to Nova's middleware pipeline per request.

    One instance is created per ``Nova.run()`` call.  It implements the
    ``Handler`` trait (``serve(Request) -> Response``) so it can be
    passed directly to Flare's ``HttpServer.serve()``.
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
    ):
        self.router = router^
        self.middlewares = middlewares^
        self.exception_handlers = exception_handlers^
        self.before_hooks = before_hooks^
        self.after_hooks = after_hooks^
        self.max_body_size = max_body_size^
        self.static_mounts = static_mounts^
        self.trusted_proxies = trusted_proxies^

    def serve(self, req: Request) raises -> Response:
        # 0. Snapshot method + path for hooks / error reporting
        var method = String(req.method)
        var url = String(req.url)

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
        if len(self.static_mounts) > 0:
            for i in range(len(self.static_mounts)):
                var sm = self.static_mounts[i].copy()
                if url.startswith(sm.prefix):
                    var rel = String(url[byte=sm.prefix.byte_length():url.byte_length()])
                    try:
                        var sf_resp = sm.handler.serve(rel)
                        return self._apply_after_hooks(sf_resp^, 0)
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

        # 2. Clone middleware list for request-local state.
        var mw_clone = List[MiddlewareHandler]()
        for i in range(len(self.middlewares)):
            mw_clone.append(self.middlewares[i].copy())

        # 3. Build pipeline — use matched handler or 404 fallback.
        if handler_idx_opt:
            var handler_idx = handler_idx_opt.take()
            var pipeline = Pipeline(
                mw_clone^,
                self.router.handlers[handler_idx].f,
            )
            var nova_req = NovaRequest(req, params^, self.trusted_proxies)
            try:
                var resp = pipeline.next(nova_req^)
                return self._apply_after_hooks(resp^, 0)
            except e:
                var msg = String(e)
                var parsed = _parse_http_error(msg)
                var error_resp = self._dispatch_error(
                    method, url, parsed.status_code, parsed.detail,
                )
                return self._apply_after_hooks(error_resp^, 0)

        # No route matched — still run through middlewares (e.g. CORS).
        if len(mw_clone) == 0:
            # No middlewares — return 404 directly.
            var error_resp = self._dispatch_error(
                method, url, 404, "Route not found",
            )
            return self._apply_after_hooks(error_resp^, 0)

        # With middlewares: build pipeline with 404 terminal handler.
        # Use a thin wrapper that constructs Response without calling
        # any ``raises`` functions (Response.__init__ is ``raises``
        # but only due to its defaults; the actual path we take does
        # not throw).
        var pipeline = Pipeline(mw_clone^, _not_found_terminal)
        var nova_req = NovaRequest(req, params^, self.trusted_proxies)
        try:
            var resp = pipeline.next(nova_req^)
            return self._apply_after_hooks(resp^, 0)
        except e:
            var msg = String(e)
            var parsed = _parse_http_error(msg)
            var error_resp = self._dispatch_error(
                method, url, parsed.status_code, parsed.detail,
            )
            return self._apply_after_hooks(error_resp^, 0)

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
        return _default_error_response(status, detail)


# ══════════════════════════════════════════════════════════════════════════════
# Module-level 404 terminal handler for the onion pipeline.
# It MUST be ``raises thin`` because ``Pipeline.handler`` stores a
# ``def(NovaRequest) raises thin -> Response`` function pointer.
# We construct the ``Response`` in the simplest possible way to stay
# within the ``raises thin`` boundary.
# ══════════════════════════════════════════════════════════════════════════════

def _not_found_terminal(req: NovaRequest) raises -> Response:
    """Return a bare 404 — middlewares (CORS etc.) may have already
    side-effected the pipeline before we hit the terminal handler."""
    var r = Response(status=404, reason="Not Found")
    return r^


# ══════════════════════════════════════════════════════════════════════════════
# Shared handler wrapper — lets the TCP serve loop and the HTTP/3
# background thread share ONE NovaAppHandler instance through an
# ArcPointer (the app handler itself is move-only: its Router is not
# Copyable, so it cannot be duplicated).
# ══════════════════════════════════════════════════════════════════════════════


struct SharedNovaHandler(Handler, Movable):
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
