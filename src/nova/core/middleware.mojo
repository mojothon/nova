"""Nova Layer 3.5: Middleware Pipeline (Onion Model)."""

from nova.http import Response
from std.collections import List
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
struct MiddlewareHandler(Movable, Copyable):
    var f: def(var NovaRequest, Pipeline) raises thin -> Response

    @always_inline
    def __init__(
        out self,
        f: def(var NovaRequest, Pipeline) raises thin -> Response,
    ):
        self.f = f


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

    def __init__(
        out self,
        var middlewares: List[MiddlewareHandler],
        handler: def(NovaRequest) raises thin -> Response,
    ):
        self.middlewares = middlewares^
        self.handler = handler
        self.index_ptr = unsafe_alloc[Int](1)
        self.index_ptr[] = 0

    def next(self, var req: NovaRequest) raises -> Response:
        """Run the next middleware, or the final handler once the onion core is reached."""
        if self.index_ptr[] < len(self.middlewares):
            var idx = self.index_ptr[]
            self.index_ptr[] = idx + 1
            # Access the f field in place — no extra MiddlewareHandler copy
            return self.middlewares[idx].f(req^, self)
        # Middlewares exhausted — run the final handler
        return self.handler(req^)

    def __deinit__(deinit self):
        # Free the allocation to prevent a leak
        self.index_ptr.unsafe_free()
