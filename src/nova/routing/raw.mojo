"""Raw route lane: pure-Mojo handlers outside the Nova pipeline.

A raw route is matched by exact ``METHOD path`` and served with **no
NovaRequest, no middleware, no DI, no hooks** — the handler receives
Flare's ``Request`` and returns a ``Response``.  That makes the whole
path pure Mojo, which is the precondition for two things the normal
pipeline cannot have:

* **Offloading.** Selected raw routes run on a worker pthread instead
  of the reactor (see :mod:`nova.http.offload`), so a slow raw endpoint
  no longer freezes every other connection.
* **Python-free serving.** The normal pipeline allocates two Python
  dicts per request (``req.di`` / ``req.di_overrides``) and reads
  middleware config through ``sys`` — a Mojo pthread has no CPython
  thread state, so any of that is a segfault rather than an error.

Registration is opt-in and the semantics are deliberately narrow: raw
routes are for CPU-bound or I/O-bound endpoints that do not need the
framework (ORM, sessions, i18n, templates all go through Python and
therefore must stay on the normal pipeline).  Everything not registered
as raw is served exactly as before.
"""

from std.collections import Dict, Optional

from nova.core.backpressure import ConcurrencyGate
from nova.http import Request, Response


struct RawRouteHandler(Copyable, ImplicitlyCopyable, Movable):
    """One raw route: handler, offload flag, and admission gate.

    Fields:
        f: The handler. Runs on a worker pthread when ``offload`` is set.
        offload: ``True`` to serve this route off the reactor thread.
        gate: Optional concurrency cap (``limit <= 0`` = unlimited).
    """

    var f: def(Request) raises thin -> Response
    var offload: Bool
    var gate: ConcurrencyGate

    def __init__(
        out self,
        f: def(Request) raises thin -> Response,
        offload: Bool,
        max_concurrent: Int,
    ):
        self.f = f
        self.offload = offload
        self.gate = ConcurrencyGate(max_concurrent)

    def __init__(out self, *, copy: Self):
        self.f = copy.f
        self.offload = copy.offload
        self.gate = copy.gate

    def __init__(out self, *, deinit move: Self):
        self.f = move.f
        self.offload = move.offload
        self.gate = move.gate


def _raw_key(method: String, path: String) -> String:
    """Route-table key: ``METHOD /path`` with any query string stripped."""
    var q = path.find("?")
    if q >= 0:
        return method + " " + String(path[byte=0:q])
    return method + " " + path


struct RawRouter(Movable):
    """Exact-match table of raw routes.

    Raw routes are matched by ``METHOD path`` only — no path parameters,
    no prefix matching.  That keeps admission (``wants_offload``) a
    single dict lookup on the reactor thread, where it runs for every
    request.

    Fields:
        routes: Key ``METHOD /path`` to handler.
        offload_enabled: ``True`` once any route asked to be offloaded.
    """

    var routes: Dict[String, RawRouteHandler]
    var offload_enabled: Bool

    def __init__(out self):
        self.routes = Dict[String, RawRouteHandler]()
        self.offload_enabled = False

    def add(
        mut self,
        method: String,
        path: String,
        handler: def(Request) raises thin -> Response,
        offload: Bool = True,
        max_concurrent: Int = 0,
    ) raises:
        """Register a raw route.

        Args:
            method: HTTP method in uppercase.
            path: Exact path (query string is not part of the key).
            handler: Pure-Mojo handler taking Flare's ``Request``.
            offload: Serve this route on a worker pthread.
            max_concurrent: Admission cap; ``0`` means unlimited.
        """
        self.routes[_raw_key(method, path)] = RawRouteHandler(
            handler, offload, max_concurrent
        )
        if offload:
            self.offload_enabled = True

    def lookup(
        self, method: String, path: String,
    ) raises -> Optional[RawRouteHandler]:
        """Return the handler registered for ``METHOD /path``, if any."""
        return self.routes.find(_raw_key(method, path))

    def has_offload(self) -> Bool:
        """``True`` when at least one raw route wants the worker pool."""
        return self.offload_enabled

    def count(self) -> Int:
        """Number of registered raw routes."""
        return len(self.routes)
