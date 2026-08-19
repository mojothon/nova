"""Nova Layer 4: Router Group for modular routing."""

from flare.http import Response
from std.collections import List
from nova.core.request import NovaRequest

struct RouteRecord(Movable, Copyable):
    """Deferred route registration record.

    Stores a handler function pointer alongside HTTP method and path.
    The handler signature matches ``RouteHandler`` and ``Nova``'s own
    registration methods.
    """
    var method: String
    var path: String
    var handler: def(NovaRequest) raises thin -> Response

    def __init__(
        out self,
        method: String,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
    ):
        self.method = method
        self.path = path
        self.handler = handler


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
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("GET", path, handler))

    def post(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("POST", path, handler))

    def put(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("PUT", path, handler))

    def delete(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("DELETE", path, handler))

    def patch(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("PATCH", path, handler))

    def options(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(RouteRecord("OPTIONS", path, handler))
