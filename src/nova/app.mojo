"""Nova Layer 4: developer-facing application interface.

Provides a FastAPI-inspired API on top of :class:`Router`,
:class:`MiddlewareHandler`, and Flare's :class:`HttpServer`.
"""

from flare.net import SocketAddr
from flare.http import HttpServer, Request, Response, Handler, ServerConfig
from flare.http.server import not_found
from flare.tcp import TcpListener

from std.collections import Optional, List, Dict

from nova.routing.router import Router
from nova.routing.group import RouterGroup
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.exception import (
    ExceptionHandler, HTTPErrorInfo, _parse_http_error,
    _default_error_response,
)
from nova.core.lifecycle import (
    StartHandler, ShutdownHandler,
    BeforeRequestHook, AfterRequestHook,
)
from nova.di.container import DIContainer
from nova.http.static import StaticFiles
from nova.mcp.server import McpServer, mcp_init_server, mcp_handler, mcp_handler_get
from nova.observability.metrics import (
    MetricsMiddleware, metrics_handler,
)
from nova.observability.health import (
    liveness_handler, readiness_handler,
)
from nova.http.tls_server import serve_tls


# ── Static mount descriptor ──────────────────────────────────────────


struct StaticMount(Copyable, Movable):
    """Describes one static-file mount point.

    Fields:
        prefix: URL prefix (e.g. ``"/static"``) to match.
        handler: The ``StaticFiles`` instance serving files.
    """
    var prefix: String
    var handler: StaticFiles

    def __init__(out self, var prefix: String, var handler: StaticFiles):
        self.prefix = prefix^
        self.handler = handler^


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

    def __init__(
        out self,
        var router: Router,
        var middlewares: List[MiddlewareHandler],
        var exception_handlers: Dict[Int, ExceptionHandler],
        var before_hooks: List[BeforeRequestHook],
        var after_hooks: List[AfterRequestHook],
        var max_body_size: Optional[Int],
        var static_mounts: List[StaticMount],
    ):
        self.router = router^
        self.middlewares = middlewares^
        self.exception_handlers = exception_handlers^
        self.before_hooks = before_hooks^
        self.after_hooks = after_hooks^
        self.max_body_size = max_body_size^
        self.static_mounts = static_mounts^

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
            var nova_req = NovaRequest(req, params^)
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
        var nova_req = NovaRequest(req, params^)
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


struct Nova(Movable):
    """Developer-facing application with FastAPI-style routing.

    Wraps Flare's ``HttpServer`` and Nova's ``Router``. Route handlers
    receive ``NovaRequest`` and return ``Response``.
    """
    var router: Optional[Router]
    var middlewares: Optional[List[MiddlewareHandler]]
    var di_container: Optional[DIContainer]
    var exception_handlers: Optional[Dict[Int, ExceptionHandler]]
    var startup_handlers: Optional[List[StartHandler]]
    var shutdown_handlers: Optional[List[ShutdownHandler]]
    var before_request_hooks: Optional[List[BeforeRequestHook]]
    var after_request_hooks: Optional[List[AfterRequestHook]]
    var max_body_size: Optional[Int]
    var static_mounts: Optional[List[StaticMount]]

    def __init__(out self) raises:
        self.router = Optional(Router())
        self.middlewares = Optional(List[MiddlewareHandler]())
        self.di_container = Optional(DIContainer())
        self.exception_handlers = Optional(
            Dict[Int, ExceptionHandler]()
        )
        self.startup_handlers = Optional(List[StartHandler]())
        self.shutdown_handlers = Optional(List[ShutdownHandler]())
        self.before_request_hooks = Optional(List[BeforeRequestHook]())
        self.after_request_hooks = Optional(List[AfterRequestHook]())
        self.max_body_size = Optional[Int]()  # None = no limit
        self.static_mounts = Optional(List[StaticMount]())

    # --- Middleware / route registration ---

    def add_middleware(mut self, var mw: MiddlewareHandler):
        """Register a middleware — appended to the end of the chain."""
        var mws = self.middlewares.take()
        mws.append(mw^)
        self.middlewares = Optional(mws^)

    # --- HTTP method shortcuts ---

    def get(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a GET route."""
        var router = self.router.take()
        router.add_route("GET", path, handler)
        self.router = Optional(router^)

    def post(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a POST route."""
        var router = self.router.take()
        router.add_route("POST", path, handler)
        self.router = Optional(router^)

    def put(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a PUT route."""
        var router = self.router.take()
        router.add_route("PUT", path, handler)
        self.router = Optional(router^)

    def delete(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a DELETE route."""
        var router = self.router.take()
        router.add_route("DELETE", path, handler)
        self.router = Optional(router^)

    def patch(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a PATCH route."""
        var router = self.router.take()
        router.add_route("PATCH", path, handler)
        self.router = Optional(router^)

    def options(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register an OPTIONS route."""
        var router = self.router.take()
        router.add_route("OPTIONS", path, handler)
        self.router = Optional(router^)

    def head(mut self, path: String, handler: def(NovaRequest) raises thin -> Response) raises:
        """Register a HEAD route."""
        var router = self.router.take()
        router.add_route("HEAD", path, handler)
        self.router = Optional(router^)

    # --- Exception handling ---

    def add_exception_handler(
        mut self,
        status_code: Int,
        handler: def(String, String, Int, String) raises thin -> Response,
    ):
        """Register a per-status-code exception handler."""
        var handlers = self.exception_handlers.take()
        handlers[status_code] = ExceptionHandler(handler)
        self.exception_handlers = Optional(handlers^)

    # --- Lifecycle hooks ---

    def on_startup(mut self, handler: def() raises thin -> Bool):
        """Register a startup handler (runs once before server starts)."""
        var handlers = self.startup_handlers.take()
        handlers.append(StartHandler(handler))
        self.startup_handlers = Optional(handlers^)

    def on_shutdown(mut self, handler: def() raises thin -> Bool):
        """Register a shutdown handler (runs once during graceful shutdown)."""
        var handlers = self.shutdown_handlers.take()
        handlers.append(ShutdownHandler(handler))
        self.shutdown_handlers = Optional(handlers^)

    def before_request(mut self, handler: def(String, String) raises thin -> Bool):
        """Register a hook that fires before every request."""
        var hooks = self.before_request_hooks.take()
        hooks.append(BeforeRequestHook(handler))
        self.before_request_hooks = Optional(hooks^)

    def after_request(mut self, handler: def(var Response) raises thin -> Response):
        """Register a hook that fires after every response is produced."""
        var hooks = self.after_request_hooks.take()
        hooks.append(AfterRequestHook(handler))
        self.after_request_hooks = Optional(hooks^)

    # --- Request body size limit ---

    def set_max_body_size(mut self, size_bytes: Int):
        """Limit incoming request bodies to *size_bytes*."""
        self.max_body_size = Optional(Int(size_bytes))

    # --- Static file mounting ---

    def mount_static(mut self, prefix: String, sf: StaticFiles):
        """Serve static files from a local directory under *prefix*.

        Every request whose URL path starts with *prefix* is served
        from :class:`StaticFiles` *before* router matching. The
        prefix is stripped from the URL before the file lookup.

        Example::

            app.mount_static("/static", StaticFiles("public/"))
        """
        var mounts = self.static_mounts.take()
        mounts.append(StaticMount(prefix, sf))
        self.static_mounts = Optional(mounts^)

    # --- Route grouping ---

    def group(mut self, prefix: String) raises -> RouterGroup:
        """Return a ``RouterGroup`` for prefixed route registration.

        Example::

            var api = app.group("/api")
            api.get("/users", list_users)
        """
        return RouterGroup(prefix)

    def include_router(mut self, group: RouterGroup) raises:
        """Register all routes from a ``RouterGroup`` onto this app.

        Each deferred route record is registered via the corresponding
        HTTP method shortcut (get/post/put/delete/patch/options).
        The ``group`` is borrowed (not consumed) so the caller
        retains ownership.
        """
        var router = self.router.take()
        for i in range(len(group.routes)):
            var rec = group.routes[i].copy()
            var full_path = group.prefix + rec.path
            router.add_route(rec.method, full_path, rec.handler)
        self.router = Optional(router^)

    # --- MCP (Model Context Protocol) ---

    def mcp(mut self, path: String, var server: McpServer) raises:
        """Register an MCP endpoint at *path* with the given server config.

        Installs tools/resources/prompts into global state, then registers
        both POST (JSON-RPC) and GET (SSE) routes at *path*.

        Example::

            var mcp = McpServer(McpServerInfo("MyTools", "1.0"), caps)
            mcp.register_tool(McpTool(name="greet", ...), handler)
            app.mcp("/mcp", mcp^)
        """
        mcp_init_server(server^)

        var router = self.router.take()
        router.add_route("POST", path, mcp_handler)
        router.add_route("GET", path, mcp_handler_get)
        self.router = Optional(router^)

    # --- Observability: metrics ---

    def enable_metrics(mut self, path: String = "/metrics") raises:
        """Enable Prometheus metrics collection + a ``/metrics`` endpoint.

        Registers a :class:`MetricsMiddleware` (auto-counts requests,
        active connections, latency histogram) and exposes the
        Prometheus text format at *path*.

        Example::

            app.enable_metrics()          # GET /metrics
            app.enable_metrics("/prom")   # custom path
        """
        var mw = MetricsMiddleware(exclude_path=path)
        self.add_middleware(mw.install())
        self.get(path, metrics_handler)

    # --- Observability: health checks ---

    def health(
        mut self,
        liveness_path: String = "/health",
        readiness_path: String = "/ready",
    ) raises:
        """Register liveness and readiness endpoints.

        - ``liveness_path`` (default ``/health``) returns 200 while the
          process is alive.
        - ``readiness_path`` (default ``/ready``) runs all registered
          health checks and returns 200 when every dependency is up,
          503 otherwise.

        Register checks with
        :func:`nova.observability.health.health_register` before
        starting the server.

        Example::

            health_register("db", Python.evaluate("lambda: db_ok()"))
            app.health()
        """
        self.get(liveness_path, liveness_handler)
        self.get(readiness_path, readiness_handler)

    # --- Dependency injection ---

    def di(mut self) -> DIContainer:
        """Access the dependency-injection container."""
        return self.di_container.take()

    # --- Serve ---

    def run(
        mut self,
        host: String = "0.0.0.0",
        port: Int = 8000,
        reuse_port: Bool = False,
        ssl_certfile: String = "",
        ssl_keyfile: String = "",
    ) raises:
        """Start the HTTP server and block until shutdown.

        Pass ``ssl_certfile`` + ``ssl_keyfile`` (PEM paths) to serve
        HTTPS instead of plain HTTP. Both must be provided together.

        This is the main entry point for running a Nova application.
        """
        # Execute startup handlers.
        var startup = self.startup_handlers.take()
        if len(startup) > 0:
            for i in range(len(startup)):
                _ = startup[i].f()

        # Build the handler that bridges Flare ↔ Nova.
        var router = self.router.take()
        var mws = self.middlewares.take()
        var excs = self.exception_handlers.take()
        var before = self.before_request_hooks.take()
        var after = self.after_request_hooks.take()
        var shutdown = self.shutdown_handlers.take()
        var static_mounts = self.static_mounts.take()

        # max_body_size may be empty (not set) — guard the take()
        var max_body: Optional[Int]
        if self.max_body_size:
            max_body = Optional(self.max_body_size.take())
        else:
            max_body = Optional[Int]()

        var handler = NovaAppHandler(
            router^, mws^, excs^, before^, after^, max_body^, static_mounts^,
        )

        if ssl_certfile != "" or ssl_keyfile != "":
            if ssl_certfile == "" or ssl_keyfile == "":
                raise Error(
                    "Nova.run: ssl_certfile and ssl_keyfile must be set"
                    " together for HTTPS"
                )
            _serve_tls(handler^, host, port, ssl_certfile, ssl_keyfile, reuse_port)
        else:
            _serve(handler^, host, port, reuse_port)

        # --- Shutdown handlers ---
        if len(shutdown) > 0:
            for i in range(len(shutdown)):
                try:
                    _ = shutdown[i].f()
                except e:
                    print("Nova: shutdown handler error: " + String(e))


def _serve(var handler: NovaAppHandler, host: String, port: Int, reuse_port: Bool = False) raises:
    """Free-function bridge: owns ``handler`` and passes it to the server."""
    var addr_str = host + ":" + String(port)
    var addr = SocketAddr.parse(addr_str)

    var listener = TcpListener.bind_with_options(addr, reuse_port=reuse_port)
    # Flare's default keep-alive cap (100 requests) forces a connection
    # teardown + re-establishment every 100 requests — visible as read
    # errors under sustained load (e.g. wrk) and extra TCP setup latency.
    # Nova apps are expected to hold connections open; raise the cap to a
    # near-unbounded value.
    # idle_timeout_ms: Flare defaults to 500ms. Handlers that block while
    # reading an upstream stream (e.g. LLM chat proxying via Flare's own
    # HttpClient, which runs on a separate event loop) leave the client
    # connection with no I/O for seconds; the 500ms idle timer then kills
    # the connection mid-stream. Raise to 120s to tolerate long upstream
    # waits while still recycling truly idle keep-alive connections.
    # write_timeout_ms: defaults to 5000ms in Flare. A handler that blocks
    # for longer than 5s (synchronous upstream fetch, e.g. an LLM call that
    # buffers the full SSE stream before returning) trips the write timer;
    # the connection is then torn down after only the first few bytes are
    # flushed — observed as a 2-frame SSE stream followed by curl exit 18.
    # Keep it in step with idle_timeout_ms for blocking handlers.
    var config = ServerConfig(
        max_keepalive_requests=1_000_000,
        idle_timeout_ms=120_000,
        write_timeout_ms=120_000,
    )
    var server = HttpServer(listener^, config^)

    print("Nova Framework is running!")
    print("Listening on http://" + addr_str)
    if reuse_port:
        print("SO_REUSEPORT enabled — ready for multi-process scaling.")
    print("Powered by Flare Async I/O Engine")

    server.serve(handler^)


def _serve_tls(
    var handler: NovaAppHandler,
    host: String,
    port: Int,
    cert_file: String,
    key_file: String,
    reuse_port: Bool = False,
) raises:
    """Free-function bridge: HTTPS serve loop via :func:`serve_tls`."""
    serve_tls(handler^, host, port, cert_file, key_file, reuse_port)
