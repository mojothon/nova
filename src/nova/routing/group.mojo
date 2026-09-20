"""Nova Layer 4: Router Group for modular routing."""

from nova.http import Response
from std.collections import List
from nova.core.request import NovaRequest
from nova.routing.router import ANY_METHOD

struct RouteRecord(Movable, Copyable):
    """Deferred route registration record.

    Stores a handler function pointer alongside HTTP method and path.
    The handler signature matches ``RouteHandler`` and ``Nova``'s own
    registration methods.
    """
    var method: String
    var path: String
    var handler: def(NovaRequest) raises thin -> Response
    var name: String
    """Optional name for ``url_for`` — carried into the router by
    :meth:`~nova.Nova.include_router`."""

    def __init__(
        out self,
        method: String,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.method = method
        self.path = path
        self.handler = handler
        self.name = name


struct RouterGroup(Movable):
    """Route group for modular route management.

    Groups routes under a shared prefix so they can be registered
    onto the main ``Router`` in one call.

    Example::

        var users = RouterGroup("/api/users")
    """
    var prefix: String
    var routes: List[RouteRecord]

    def __init__(out self, prefix: String):
        self.prefix = prefix
        self.routes = List[RouteRecord]()

    def get(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("GET", path, handler, name=name))

    def post(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("POST", path, handler, name=name))

    def put(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("PUT", path, handler, name=name))

    def delete(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("DELETE", path, handler, name=name))

    def patch(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("PATCH", path, handler, name=name))

    def options(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        self.routes.append(RouteRecord("OPTIONS", path, handler, name=name))

    def any(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        name: String = "",
    ):
        """Register a catch-all route (every method) under the group prefix.

        The record is forwarded verbatim by ``include_router``, so the
        prefix is applied exactly as it is for the per-method helpers.
        """
        self.routes.append(
            RouteRecord(String(ANY_METHOD), path, handler, name=name)
        )
