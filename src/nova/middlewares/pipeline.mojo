"""Middleware pipeline (onion model) — lives beside the middleware suite."""

from nova.http import Response
from nova.http.static import StaticFiles
from std.collections import List, Optional
from std.memory import ArcPointer, Pointer
from std.memory.alloc import unsafe_alloc
from nova.core.request import NovaRequest
from nova.middlewares.configs import MiddlewareConfig, middleware_config_none


# ── MiddlewareHandler ──────────────────────────────────────────────────────
# Mojo does not allow function types as List generic parameters (the
# compiler resolves ``def(NovaRequest, Pipeline) raises -> Response`` to a
# trait type, not a concrete struct).  Wrapping the function pointer in
# MiddlewareHandler uses the same pattern as RouteHandler / FnHandler.
#
# Middleware function signature (for implementers):
#   def my_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
#       # before ...
#       var resp = pipeline.next(req^)
#       # after ...
#       return resp
#
# Must use ``raises thin`` (a concrete function-pointer type); bare
# ``raises`` (trait) is not allowed.
#
# Mojo has no closures, so a middleware's per-instance configuration cannot be
# captured by its function. It travels *beside* the function instead:
#
#   cfg — the configuration itself, in Mojo, behind an ArcPointer so a
#         per-request clone of this handler copies a reference rather than
#         the payload. A middleware with nothing to configure gets an empty
#         carrier.
struct MiddlewareHandler(Movable, Copyable):
    var f: def(var NovaRequest, Pipeline) raises thin -> Response
    var cfg: ArcPointer[MiddlewareConfig]
    var python_free: Bool
    """The author's promise that this middleware never reaches CPython.

    Middleware runs before the handler no matter which route matched, so
    an ordinary route's ``python_free=True`` used to be void the moment
    *any* middleware was installed: Nova cannot look inside a closure to
    see whether it crosses into Python. This flag is how a middleware
    answers that question for itself.

    Defaults to ``False`` for the same reason a route does — silence is
    not a promise. Nova's own middleware marks itself ``True`` (none of
    it touches Python); third-party middleware opts in when its author
    can vouch for it. Consulted by
    :meth:`~nova.assembly.app_handler.NovaAppHandler.python_free`, where a
    wrong ``True`` costs a segfault on the HTTP/3 reactor rather than an
    exception anyone can catch.
    """

    @always_inline
    def __init__(
        out self,
        f: def(var NovaRequest, Pipeline) raises thin -> Response,
        python_free: Bool = False,
    ):
        self.f = f
        self.cfg = ArcPointer(middleware_config_none())
        self.python_free = python_free

    @always_inline
    def __init__(
        out self,
        f: def(var NovaRequest, Pipeline) raises thin -> Response,
        var cfg: MiddlewareConfig,
        python_free: Bool = False,
    ):
        self.f = f
        self.cfg = ArcPointer(cfg^)
        self.python_free = python_free


# ── Pipeline ───────────────────────────────────────────────────────────────

struct Pipeline(Movable):
    """
    Onion-model middleware pipeline.

    Chains ``middlewares`` in front of the final ``handler``: each
    middleware is invoked in order, and the handler itself runs once the
    onion core is reached.

    ``index_ptr`` is a heap-allocated ``Int``: ``def`` cannot take a
    mutable borrow of a non-``self`` parameter, so the mutable index
    lives behind a ``Pointer`` — dereferencing it lets a read-borrowed
    ``Pipeline`` advance safely.
    """
    var middlewares: List[MiddlewareHandler]
    var handler: def(NovaRequest) raises thin -> Response
    var index_ptr: Pointer[Int, MutUntrackedOrigin]
    var static: Optional[StaticFiles]
    """When set, the onion core is a mounted static file rather than a
    route handler: ``serve()`` runs where the handler would have, so
    middleware still sees — and can still short-circuit before — the
    file read. Empty for ordinary routes."""
    var static_rel: String
    """URL path relative to the mount prefix, paired with ``static``."""

    def __init__(
        out self,
        var middlewares: List[MiddlewareHandler],
        handler: def(NovaRequest) raises thin -> Response,
        var static: Optional[StaticFiles] = Optional[StaticFiles](),
        var static_rel: String = "",
    ):
        self.middlewares = middlewares^
        self.handler = handler
        self.index_ptr = unsafe_alloc[Int](1)
        self.index_ptr[] = 0
        self.static = static^
        self.static_rel = static_rel^

    def cfg(self) -> Optional[ArcPointer[MiddlewareConfig]]:
        """The middleware's own configuration, shared rather than copied.

        Read it on the way *in* — before calling ``next()``. The pipeline
        tracks a cursor, not a call stack, so once an inner middleware has
        been entered this answers with that inner middleware's config. Empty
        when called from the onion core, where no middleware body is running.

        The returned handle is shared with the installed instance. Do not
        mutate through it — two installs of the same middleware must not be
        able to retune each other at request time.
        """
        var idx = self.index_ptr[] - 1
        if idx >= 0 and idx < len(self.middlewares):
            return self.middlewares[idx].cfg
        return Optional[ArcPointer[MiddlewareConfig]]()

    def next(self, var req: NovaRequest) raises -> Response:
        """Run the next middleware, or the final handler once the onion core is reached."""
        if self.index_ptr[] < len(self.middlewares):
            var idx = self.index_ptr[]
            self.index_ptr[] = idx + 1
            # Access the f field in place — no extra MiddlewareHandler copy
            return self.middlewares[idx].f(req^, self)
        # Middlewares exhausted — run the final handler (or serve the
        # mounted file when this request was answered by a static mount).
        if self.static:
            return self.static.value().serve(
                self.static_rel,
                req.header("If-None-Match"),
                req.header("If-Modified-Since"),
                req.header("Range"),
                req.method,
            )
        return self.handler(req)

    def __deinit__(deinit self):
        # Free the allocation to prevent a leak
        self.index_ptr.unsafe_free()
