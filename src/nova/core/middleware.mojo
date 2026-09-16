"""Nova Layer 3.5: Middleware Pipeline (Onion Model)."""

from nova.http import Response
from nova.http.static import StaticFiles
from std.collections import List, Optional
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from nova.core.request import NovaRequest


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
# ``config_key`` is the middleware's own handle into ``sys._nova_mw_configs``.
# A MiddlewareHandler is a bare function pointer with nowhere to hang state,
# so the key has to travel beside it and the pipeline has to say which handler
# is currently running — otherwise every instance of a middleware type has to
# agree on one process-wide slot, and the last install silently retunes the
# earlier ones. Empty means "this middleware carries no config".
struct MiddlewareHandler(Movable, Copyable):
    var f: def(var NovaRequest, Pipeline) raises thin -> Response
    var config_key: String

    @always_inline
    def __init__(
        out self,
        f: def(var NovaRequest, Pipeline) raises thin -> Response,
        config_key: String = "",
    ):
        self.f = f
        self.config_key = config_key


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
    ``Pipeline`` advance safely. ``config_keys`` mirrors ``middlewares``
    position by position, which is what lets ``current_config_key()``
    answer "whose config am I running under?".
    """
    var middlewares: List[MiddlewareHandler]
    var handler: def(NovaRequest) raises thin -> Response
    var index_ptr: Pointer[Int, MutUntrackedOrigin]
    var config_keys: List[String]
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
        self.config_keys = List[String]()
        for i in range(len(self.middlewares)):
            self.config_keys.append(self.middlewares[i].config_key)
        self.static = static^
        self.static_rel = static_rel^

    def current_config_key(self) -> String:
        """The config key of the middleware whose body is running right now.

        Read it on the way *in* — before calling ``next()``. The pipeline
        tracks its cursor, not a call stack, so once an inner middleware has
        been entered the answer is that inner middleware's key.
        """
        var idx = self.index_ptr[] - 1
        if idx >= 0 and idx < len(self.config_keys):
            return self.config_keys[idx]
        return ""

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
        return self.handler(req^)

    def __deinit__(deinit self):
        # Free the allocation to prevent a leak
        self.index_ptr.unsafe_free()
