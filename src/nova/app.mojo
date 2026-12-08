"""Nova Layer 4: developer-facing application interface.

Provides a FastAPI-inspired API on top of :class:`Router`,
:class:`MiddlewareHandler`, and Flare's :class:`HttpServer`.
"""

from flare.net import SocketAddr
from nova.http import (
    HttpServer, Request, Response, Handler, ServerConfig,
    DEFAULT_OFFLOAD_THREADS, DEFAULT_OFFLOAD_CAPACITY,
)
from nova.http.server import not_found
from flare.tcp import TcpListener

from std.collections import Optional, List, Dict
from std.memory import ArcPointer

from nova.routing.router import Router, ANY_METHOD
from nova.routing.group import RouterGroup
from nova.core.request import NovaRequest
from nova.validation import Schema
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.exception import (
    ExceptionHandler, HTTPErrorInfo, _parse_http_error,
    _default_error_response,
)
from nova.core.lifecycle import (
    StartHandler, ShutdownHandler,
    BeforeRequestHook, AfterRequestHook,
)
from nova.di.container import DIContainer
from nova.http.static import StaticFiles
from nova.assembly.app_handler import (
    StaticMount, NovaAppHandler, SharedNovaHandler,
)
from nova.http.http3 import H3Server
from nova.observability.metrics import (
    MetricsMiddleware, metrics_handler,
)
from nova.observability.health import (
    liveness_handler, readiness_handler,
)
from nova.http.tls_server import serve_tls
from nova.worker import is_worker_mode
from nova.middlewares.legacy_errors import LegacyErrorBodiesMiddleware
from nova.graceful import serve_graceful
from nova.http.responses import json as _resp_json, html as _resp_html
from nova.openapi import (
    RouteDesc,
    emit_openapi_json,
    path_tag,
    swagger_ui_html,
)
from std.python import Python, PythonObject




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
    var trusted_proxies: Optional[List[String]]
    """Proxy IPs allowed to set ``X-Forwarded-For`` (empty by default =
    no proxy trust).  ``NovaRequest.client_ip()`` resolves the real
    client only when the direct peer is in this list."""
    var auto_docs_enabled: Bool
    """``False`` (default) — ``run()`` mounts nothing by itself.  Flip
    to ``True`` with :meth:`enable_openapi_docs` and ``run()`` hosts
    ``/openapi.json`` + ``/docs`` via :meth:`mount_openapi_docs`.
    Routes the application already registered under those paths are
    never overwritten."""
    var openapi_title: String
    var openapi_version: String
    var openapi_description: String
    var openapi_server_url: String
    var offload_threads: Int
    """Worker pthreads serving offloaded raw routes (see :meth:`raw_get`)."""
    var offload_capacity: Int
    """Max concurrently parked requests before the pool degrades to inline."""
    var legacy_error_bodies: Bool
    """``False`` (default) — errors Nova produces are RFC 9457 problem
    documents.  Flipped to ``True`` by :meth:`use_legacy_error_bodies`
    along with the middleware installation that goes with it."""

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
        # Default 10 MiB request-body cap: guards against memory-exhaustion
        # attacks out of the box.  Override with set_max_body_size().
        self.max_body_size = Optional[Int](10 * 1024 * 1024)
        self.static_mounts = Optional(List[StaticMount]())
        self.trusted_proxies = Optional(List[String]())
        self.auto_docs_enabled = False
        self.openapi_title = "Nova API"
        self.openapi_version = "0.0.0"
        self.openapi_description = ""
        self.openapi_server_url = ""
        self.offload_threads = DEFAULT_OFFLOAD_THREADS
        self.offload_capacity = DEFAULT_OFFLOAD_CAPACITY
        self.legacy_error_bodies = False

    # --- Middleware / route registration ---

    def add_middleware(mut self, var mw: MiddlewareHandler):
        """Register a middleware — appended to the end of the chain."""
        var mws = self.middlewares.take()
        mws.append(mw^)
        self.middlewares = Optional(mws^)

    def use_legacy_error_bodies(mut self) raises:
        """Send errors in the 1.x body again, everywhere.

        Since 2.0 the framework's own errors are RFC 9457 problem
        documents, with nothing to install (see :mod:`nova.http.problem`).
        Call this when the clients cannot move yet and they get
        ``{"status": N, "detail": "..."}`` back instead — the shape the
        built-in exception handler used to produce.

        It does two things because errors come from two places.  It
        installs :class:`LegacyErrorBodiesMiddleware` for everything the
        chain sees, and it flags the handler for the one path nothing
        inside the chain can rewrite: a route miss is answered by the
        pipeline's terminal, which is ``raises thin`` and therefore
        cannot render anything at all, so the dispatcher fills the body
        in *after* the outermost middleware has already returned (see
        ``_ensure_problem_body`` in :mod:`nova.assembly.app_handler`).

        Honest limit: 1.x never had *one* shape, so there is no single
        "old behaviour" to restore.  Validation comes back as
        ``{"detail": [...]}`` because that is what it was; recovery and
        a 404 came as ``{"error": ...}`` and an empty body, and from here
        they come as ``{"status": N, "detail": ...}``.
        """
        var lm = LegacyErrorBodiesMiddleware()
        self.add_middleware(lm.install())
        self.legacy_error_bodies = True

    # --- HTTP method shortcuts ---

    def get(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a GET route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "GET",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def post(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a POST route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "POST",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def put(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a PUT route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "PUT",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def delete(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a DELETE route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "DELETE",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def patch(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a PATCH route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "PATCH",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def options(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a OPTIONS route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "OPTIONS",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def head(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a HEAD route.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for` — the route
                can then be built back into a URL instead of
                being spelled out at every call site.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`). Nova cannot prove that
                about an arbitrary handler, so it has to be declared;
                the payoff is that the request can be served without
                holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body before this handler and injects the
                validated values into ``req.validated`` (422 on failure).
        """
        var router = self.router.take()
        router.add_route(
            "HEAD",
            path,
            handler,
            max_concurrent=max_concurrent,
            name=name,
            python_free=python_free,
            schema=schema^,
        )
        self.router = Optional(router^)

    def any(
        mut self,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Register a catch-all route — **every** method, not just the
        seven with a helper.

        This is the mount point for a WSGI / ASGI application (see
        :mod:`nova.gateway`): such an app speaks methods Nova has no
        shortcut for, and a gateway that only answers ``GET`` is not a
        gateway.  A route registered with a concrete method on the same
        path still wins — :meth:`any` is the fallback, not a takeover.

        Args:
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap (``0`` = unlimited).
            name: Optional name for :meth:`url_for`.
            python_free: Promise that this route never reaches CPython
                (see :meth:`Router.add_route`); the request can then be
                served without holding the GIL.
            schema: Optional body ``Schema`` — when given, the dispatcher
                validates the body and injects values into ``req.validated``.

        Note:
            A catch-all cannot be expressed in OpenAPI, so it is left out
            of the generated document rather than smuggled in as a
            ``"*"`` operation.
        """
        var router = self.router.take()
        router.add_route(
            String(ANY_METHOD), path, handler,
            max_concurrent=max_concurrent, name=name,
            schema=schema^,
        )
        self.router = Optional(router^)

    # --- Raw (pure-Mojo) route lane ---

    def raw_route(
        mut self,
        method: String,
        path: String,
        handler: def(Request) raises thin -> Response,
        offload: Bool = True,
        max_concurrent: Int = 0,
    ) raises:
        """Register a raw route — see :mod:`nova.routing.raw`.

        A raw route is matched by exact ``METHOD path`` and served with
        no ``NovaRequest``, no middleware, no DI and no hooks, so the
        whole path is pure Mojo.  That is what makes ``offload=True``
        safe: the handler then runs on a worker pthread instead of the
        reactor, and a slow endpoint no longer freezes every other
        keep-alive connection.

        Raw routes deliberately have no access to the ORM, sessions,
        i18n or templates — all of those go through Python and must
        stay on the reactor thread.

        .. warning::

           Raw routes bypass the middleware chain entirely — including
           security middleware (auth, CSRF, CORS, security headers).
           Only register endpoints here that are either public by
           design or do their own checks; never register a sensitive
           route as raw.

        Args:
            method: HTTP method in uppercase.
            path: Exact path (query strings are not part of the key).
            handler: Pure-Mojo handler taking Flare's ``Request``.
            offload: Serve this route on a worker pthread.
            max_concurrent: Admission cap; ``0`` means unlimited.
        """
        var router = self.router.take()
        router.add_raw(
            method, path, handler, offload=offload,
            max_concurrent=max_concurrent,
        )
        self.router = Optional(router^)

    def raw_get(
        mut self,
        path: String,
        handler: def(Request) raises thin -> Response,
        offload: Bool = True,
        max_concurrent: Int = 0,
    ) raises:
        """Register a raw GET route — see :meth:`raw_route`."""
        self.raw_route(
            "GET", path, handler, offload=offload,
            max_concurrent=max_concurrent,
        )

    def raw_post(
        mut self,
        path: String,
        handler: def(Request) raises thin -> Response,
        offload: Bool = True,
        max_concurrent: Int = 0,
    ) raises:
        """Register a raw POST route — see :meth:`raw_route`."""
        self.raw_route(
            "POST", path, handler, offload=offload,
            max_concurrent=max_concurrent,
        )

    def build_handler(mut self) raises -> NovaAppHandler:
        """Materialise the request handler that ``run()`` would serve.

        Exposed so tests can drive the real handler over real sockets
        (``TestClient`` never enters the reactor, so anything that
        depends on *where* a handler runs — connection parking,
        keep-alive scheduling — needs this plus
        :func:`nova.testing.fork_offload_server`).

        Returns:
            A handler owning this app's router, middleware chain and
            static mounts.  The app is left with an empty router, so
            this is a one-shot operation (as in ``run()``).
        """
        var router = self.router.take()
        var mws = self.middlewares.take()
        var excs = self.exception_handlers.take()
        var before = self.before_request_hooks.take()
        var after = self.after_request_hooks.take()
        var mounts = self.static_mounts.take()
        var proxies = self.trusted_proxies.take()
        # max_body_size may be unset — Optional[Int] copies as-is.
        return NovaAppHandler(
            router^, mws^, excs^, before^, after^, self.max_body_size,
            mounts^, proxies^, self.legacy_error_bodies,
        )

    def set_offload(
        mut self,
        threads: Int = DEFAULT_OFFLOAD_THREADS,
        capacity: Int = DEFAULT_OFFLOAD_CAPACITY,
    ):
        """Size the worker pool that serves offloaded raw routes.

        Args:
            threads: Worker pthreads. More threads absorb more
                concurrent slow requests; they do not make one request
                faster.
            capacity: Max concurrently parked requests; beyond this the
                pool degrades to inline serving.
        """
        self.offload_threads = threads
        self.offload_capacity = capacity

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
        """Limit incoming request bodies to *size_bytes*.

        Pass a negative value to disable the limit entirely (the pre-v0.10
        behavior); ``0`` still rejects every body.
        """
        if size_bytes < 0:
            self.max_body_size = Optional[Int]()
        else:
            self.max_body_size = Optional(Int(size_bytes))

    def set_trusted_proxies(mut self, var proxies: List[String]):
        """Mark reverse-proxy IPs as trusted for ``X-Forwarded-For``.

        With an empty list (the default) the client address is always
        the direct peer — spoofed ``X-Forwarded-For`` headers are
        ignored.  When the direct peer is in *proxies*, ``client_ip()``
        walks ``X-Forwarded-For`` right-to-left and returns the first
        hop not in the list (the real client behind the proxy chain).

        Deployments behind a load balancer / reverse proxy should pass
        the LB's outbound IP(s), e.g.
        ``app.set_trusted_proxies(List[String](["10.0.0.10"]))``.
        """
        self.trusted_proxies = Optional(proxies^)

    # --- Static file mounting ---

    def mount_static(
        mut self, prefix: String, sf: StaticFiles, middleware: Bool = True,
    ):
        """Serve static files from a local directory under *prefix*.

        Every request whose URL path starts with *prefix* is served
        from :class:`StaticFiles` *before* router matching. The
        prefix is stripped from the URL before the file lookup.

        Args:
            prefix: URL prefix, e.g. ``"/static"``.
            sf: The :class:`StaticFiles` instance that owns the directory.
            middleware: Whether the response travels back out through
                the middleware chain (default ``True``). The file is the
                core of the onion rather than a side branch, so
                compression, CORS, security headers and any custom
                middleware apply — and one can still answer before the
                file is read. Pass ``False`` for a hot mount where the
                per-request wrapper cost buys nothing (the response
                then bypasses middleware and only sees after-hooks).

        Example::

            app.mount_static("/static", StaticFiles("public/"))
        """
        var mounts = self.static_mounts.take()
        mounts.append(StaticMount(prefix, sf, middleware))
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
            router.add_route(
                rec.method, full_path, rec.handler, name=rec.name
            )
        self.router = Optional(router^)

    # --- Reverse routing ---

    def url_for(self, name: String) raises -> String:
        """Build the URL of a named route that has no path parameters."""
        return self.router.value().url_for(name)

    def url_for(self, name: String, params: Dict[String, String]) raises -> String:
        """Build the URL of the route registered under *name*.

        The point of a name is that the path lives in exactly one place:
        rename the route and every link to it follows, instead of every
        ``"/users/" + id`` in the codebase having to be found again.

        Args:
            name: The name given at registration (``app.get(..., name=)``,
                or ``group.get(..., name=)`` before ``include_router``).
            params: Values for the route's ``{param}`` placeholders;
                keys that are not path parameters become the query
                string.

        Returns:
            The path, percent-encoded per component — a value can never
            change the shape of the URL it is placed in.

        Raises:
            Unknown name, or a value missing for one of the parameters.

        Example::

            app.get("/users/{id}/posts/{slug}", show_post, name="post")
            app.url_for("post", {"id": "42", "slug": "hello"})
            # -> /users/42/posts/hello.
        """
        return self.router.value().url_for(name, params)

    # --- OpenAPI docs (out-of-the-box /docs) ---

    def set_openapi_docs(
        mut self,
        title: String,
        version: String,
        description: String = "",
        server_url: String = "",
    ):
        """Customise the auto-generated OpenAPI document metadata.

        ``server_url`` overrides the default ``http://127.0.0.1:8080``
        ``servers`` entry.  Call before :meth:`run` (or before
        :meth:`mount_openapi_docs`).
        """
        self.openapi_title = title
        self.openapi_version = version
        self.openapi_description = description
        self.openapi_server_url = server_url

    def enable_openapi_docs(mut self):
        """Opt in to hosting ``/openapi.json`` + ``/docs``.

        The mount itself is deferred to :meth:`run`: the document is a
        snapshot of the routes registered so far, and the instant
        before the listener binds is the latest snapshot there is.
        Reach for :meth:`mount_openapi_docs` instead when the routes
        should exist right now (a test client never calls ``run()``).
        """
        self.auto_docs_enabled = True

    def disable_openapi_docs(mut self):
        """Opt back out — the other half of :meth:`enable_openapi_docs`.

        The default already declines the mount, so on a stock app this
        changes nothing; it exists so the two read as one switch.
        """
        self.auto_docs_enabled = False

    def mount_openapi_docs(mut self) raises:
        """Mount ``/openapi.json`` + ``/docs`` right now (idempotent).

        Generates the OpenAPI document from every route registered so
        far (lightweight descriptors: paths, methods and tags; no body
        schemas).  Endpoints the application already registered under
        ``GET /openapi.json`` or ``GET /docs`` keep their own handlers —
        the mount never overwrites them.

        Nobody calls this implicitly.  Unlike
        :meth:`enable_openapi_docs`, it takes the snapshot *now*, so
        call it after the last route registration.
        """
        var router = self.router.take()
        var metas = router.walk_routes()
        var has_spec = False
        var has_docs = False
        for i in range(len(metas)):
            if metas[i].method != "GET":
                continue
            if metas[i].path == "/openapi.json":
                has_spec = True
            if metas[i].path == "/docs":
                has_docs = True
        if has_spec and has_docs:
            self.router = Optional(router^)
            return
        var descs = List[RouteDesc]()
        for i in range(len(metas)):
            var meta = metas[i].copy()
            if meta.method == "GET" and (
                meta.path == "/openapi.json" or meta.path == "/docs"
            ):
                continue
            var d = RouteDesc(method=meta.method.lower(), path=meta.path)
            var tag = path_tag(meta.path)
            if tag.byte_length() > 0:
                d.tag = tag
            descs.append(d^)
        var spec = emit_openapi_json(
            descs,
            self.openapi_title,
            self.openapi_version,
            self.openapi_description,
            self.openapi_server_url,
        )
        _openapi_docs_store_set("spec", spec)
        _openapi_docs_store_set("html", swagger_ui_html())
        if not has_spec:
            router.add_route("GET", "/openapi.json", _serve_openapi_spec)
        if not has_docs:
            router.add_route("GET", "/docs", _serve_openapi_docs)
        print("OpenAPI docs: GET /openapi.json + GET /docs")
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

    def _prepare_for_run(mut self) raises -> NovaAppHandler:
        """Everything ``run()`` does before the reactor takes over.

        Startup handlers fire, then — only if :meth:`enable_openapi_docs`
        was called — ``/openapi.json`` + ``/docs`` are mounted, then the
        handler is built.  It is one method so that "a stock app has no
        docs routes" is a fact a test can walk through instead of one it
        infers from ``run()``'s body.
        """
        var startup = self.startup_handlers.take()
        if len(startup) > 0:
            for i in range(len(startup)):
                _ = startup[i].f()
        if self.auto_docs_enabled:
            self.mount_openapi_docs()
        return self.build_handler()

    def run(
        mut self,
        host: String = "0.0.0.0",
        port: Int = 8000,
        reuse_port: Bool = False,
        ssl_certfile: String = "",
        ssl_keyfile: String = "",
        http3: Bool = False,
        http3_port: Int = 0,
        graceful_shutdown_ms: Int = 0,
        ssl_handshake_timeout_ms: Int = 5_000,
        ssl_io_timeout_ms: Int = 10_000,
        ssl_hello_timeout_ms: Int = 1_000,
        ssl_concurrent: Bool = False,
        ssl_concurrent_python: Bool = False,
        ssl_max_in_flight: Int = 128,
    ) raises:
        """Start the HTTP server and block until shutdown.

        Pass ``ssl_certfile`` + ``ssl_keyfile`` (PEM paths) to serve
        HTTPS instead of plain HTTP. Both must be provided together.
        The HTTPS loop serves one connection at a time, so two deadlines
        keep a single slow client from stalling everyone else:
        ``ssl_handshake_timeout_ms`` bounds everything before the first
        application byte, measured from accept, and ``ssl_io_timeout_ms``
        bounds request reads, response writes and the keep-alive wait.
        Pass ``0`` for either to disable it. Within the handshake budget
        ``ssl_hello_timeout_ms`` bounds just the wait for the peer's
        first byte — a slice of it, not an addition: a peer that never
        speaks is dropped after that wait instead of after the whole
        handshake window, which is how long it would otherwise hold a
        connection thread and an admission slot. ``0`` removes the
        separate cap.

        ``ssl_concurrent=True`` hands each established TLS connection to
        its own thread instead of serving it inside the accept loop. It
        is only offered for an app made entirely of raw routes (see
        ``app.raw_get``): an ordinary route builds a ``NovaRequest`` and
        a DI scope, and both reach CPython, which a connection thread
        cannot do safely. ``ssl_concurrent_python=True`` lifts that for
        apps willing to pay for it — every connection thread then takes
        the GIL and the accept loop gives it up, so Python-bound routes
        run off-loop as well. What it costs: handling serialises on the
        GIL wherever it really is inside Python, and the handler is one
        object shared by every connection thread, so anything it mutates
        per request needs its own locking. Nova can check neither, which
        is why this is an opt-in rather than the meaning of
        ``ssl_concurrent``.

        Set ``http3=True`` to additionally listen for HTTP/3 (QUIC) on
        the same host. QUIC mandates TLS, so ``ssl_certfile`` +
        ``ssl_keyfile`` are required. The H3 listener runs on a
        background thread sharing the same application handler as the
        TCP listener; by default it uses the same port (HTTP/1.1 +
        HTTP/3 can share a port), or set ``http3_port`` to bind a
        different UDP port. The TLS cert must cover the host the H3
        client will connect to (DNS/IP SAN), otherwise the handshake
        fails client-side.

        Set ``graceful_shutdown_ms`` to a positive value to enable
        graceful shutdown: on SIGTERM/SIGINT the server stops accepting
        new connections and drains in-flight requests for up to that
        many milliseconds before exiting (the OS then reaps the
        process). This is the behavior multi-worker deployments should
        use so the master's ``SIGTERM -> wait -> SIGKILL`` sequence
        does not drop active requests. Only applies to the plain-HTTP
        serve path; pass 0 (the default) to keep the previous
        synchronous behavior.

        This is the main entry point for running a Nova application.

        Nothing is hosted implicitly: ``/openapi.json`` + ``/docs``
        exist only when the app asked for them, either with
        :meth:`enable_openapi_docs` (deferred to here, so the document
        sees every route) or by calling :meth:`mount_openapi_docs`.
        """
        # Pre-flight — startup handlers, the opt-in docs mount, then the
        # handler that bridges Flare ↔ Nova.
        var shutdown = self.shutdown_handlers.take()
        var handler = self._prepare_for_run()

        # HTTP/3 runs on a background thread that shares the app handler
        # with the TCP serve loop: move the handler into an ArcPointer
        # and let both transports serve through it (the handler itself
        # is move-only — its Router is not Copyable).
        var shared = ArcPointer[NovaAppHandler](handler^)

        var h3: Optional[H3Server] = Optional[H3Server]()
        if http3:
            if ssl_certfile == "" or ssl_keyfile == "":
                raise Error(
                    "Nova.run: http3=True requires ssl_certfile and"
                    " ssl_keyfile (QUIC mandates TLS)"
                )
            var h3_port = http3_port if http3_port > 0 else port
            var h3srv = H3Server.bind(
                host, h3_port, ssl_certfile, ssl_keyfile, shared.copy(),
            )
            print(
                "Nova Framework HTTP/3: QUIC listening on udp://"
                + host + ":" + String(h3srv.local_port())
            )
            h3 = Optional(h3srv^)

        # Whoever spawned this process already owns the port: without
        # SO_REUSEPORT every worker after the first fails to bind. That
        # is a property of how we were started, not something an app
        # should have to know, so it is decided here — and the HTTPS
        # path below inherits it, which is the one that needed it most
        # (a TLS app whose workers cannot share a port cannot be scaled
        # out at all, whatever ssl_concurrent does inside each process).
        var bind_reuse_port = reuse_port
        if not bind_reuse_port and is_worker_mode():
            bind_reuse_port = True
            print("Nova: worker mode detected — enabling SO_REUSEPORT")

        if ssl_certfile != "" or ssl_keyfile != "":
            if ssl_certfile == "" or ssl_keyfile == "":
                raise Error(
                    "Nova.run: ssl_certfile and ssl_keyfile must be set"
                    " together for HTTPS"
                )
            if graceful_shutdown_ms > 0:
                raise Error(
                    "Nova.run: graceful_shutdown_ms is only supported on"
                    " the plain-HTTP serve path (HTTPS uses _serve_tls)"
                )
            _serve_tls(
                SharedNovaHandler(shared.copy()),
                host,
                port,
                ssl_certfile,
                ssl_keyfile,
                bind_reuse_port,
                ssl_handshake_timeout_ms,
                ssl_io_timeout_ms,
                ssl_hello_timeout_ms,
                ssl_concurrent,
                ssl_concurrent_python,
                ssl_max_in_flight,
            )
        elif graceful_shutdown_ms > 0:
            # Serve on the main thread (the proven synchronous path);
            # a signal watchdog pthread drains in-flight requests via
            # flare's thread-safe HttpServer.drain() on SIGTERM/SIGINT.
            serve_graceful(
                SharedNovaHandler(shared.copy()),
                host, port, bind_reuse_port, graceful_shutdown_ms,
            )
        else:
            if shared[].router.raw.has_offload() and (
                ssl_certfile != "" or graceful_shutdown_ms > 0
            ):
                print(
                    "Nova: warning — offloaded raw routes need the"
                    " plain-HTTP serve path; serving them inline."
                )
            _serve(
                SharedNovaHandler(shared.copy()), host, port, bind_reuse_port,
                self.offload_threads, self.offload_capacity,
            )

        # Stop the H3 background thread once the TCP loop has exited.
        if h3:
            try:
                h3.value().stop_and_join()
            except e:
                print("Nova: HTTP/3 shutdown error: " + String(e))

        # --- Shutdown handlers ---
        if len(shutdown) > 0:
            for i in range(len(shutdown)):
                try:
                    _ = shutdown[i].f()
                except e:
                    print("Nova: shutdown handler error: " + String(e))


def _serve(
    var handler: SharedNovaHandler,
    host: String,
    port: Int,
    reuse_port: Bool = False,
    offload_threads: Int = DEFAULT_OFFLOAD_THREADS,
    offload_capacity: Int = DEFAULT_OFFLOAD_CAPACITY,
) raises:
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
        # How long a peer may owe us body bytes it promised in
        # Content-Length. Before flare 0.3.1 this wait armed the *idle*
        # timer instead, so a half-sent upload held the connection for the
        # whole idle window above and was then dropped with a FIN and no
        # status at all — one quiet client, one parked slot, nothing on the
        # wire either way. It now ends in 408 + Connection: close.
        # Spelled out although it matches flare's default: the other two
        # timeouts live here, and a reader of this block should see the
        # whole policy rather than inherit part of it silently.
        read_body_timeout_ms=30_000,
    )
    var server = HttpServer(listener^, config^)

    print("Nova Framework is running!")
    print("Listening on http://" + addr_str)
    if reuse_port:
        print("SO_REUSEPORT enabled — ready for multi-process scaling.")
    print("Powered by Nova Team.")

    if handler.has_offload():
        print(
            "Offload enabled — " + String(offload_threads)
            + " worker pthreads for parked raw routes."
        )
        server.serve_offload(handler^, offload_threads, offload_capacity)
    else:
        server.serve(handler^)


def _serve_tls(
    var handler: SharedNovaHandler,
    host: String,
    port: Int,
    cert_file: String,
    key_file: String,
    reuse_port: Bool = False,
    handshake_timeout_ms: Int = 5_000,
    io_timeout_ms: Int = 10_000,
    hello_timeout_ms: Int = 1_000,
    concurrent: Bool = False,
    concurrent_python: Bool = False,
    max_in_flight: Int = 128,
) raises:
    """Free-function bridge: HTTPS serve loop via :func:`serve_tls`."""
    # An all-raw app needs no GIL at all, so it keeps the original path.
    # Anything else either stays refused (the default) or is the caller's
    # explicit opt-in, in which case the connection threads take the GIL
    # and this loop hands it over before it starts accepting.
    var take_gil = False
    if concurrent and not handler.serveable_on_thread():
        if not concurrent_python:
            raise Error(
                "ssl_concurrent=True needs an app whose routes are all raw "
                + "(app.raw_get / app.raw_route). An ordinary route builds a "
                + "NovaRequest and a DI scope, both of which reach Python, "
                + "and Python interop from a connection thread hangs instead "
                + "of failing — so refusing here beats hanging later. "
                + "Register the endpoint with app.raw_get(), leave concurrent "
                + "off and keep the serial loop, or pass "
                + "ssl_concurrent_python=True to let each connection thread "
                + "take the GIL (see Nova.run)."
            )
        take_gil = True
    serve_tls(
        handler^,
        host,
        port,
        cert_file,
        key_file,
        reuse_port,
        handshake_timeout_ms,
        io_timeout_ms,
        hello_timeout_ms,
        concurrent,
        take_gil,
        max_in_flight,
    )


# ── OpenAPI docs serving (auto-mount handlers) ────────────────────
#
# The spec / HTML snapshots live in a process-global Python slot so the
# thin (capture-free) route handlers can read them per request.  Each
# Nova instance refreshes the slot when it mounts; multi-worker runs do
# the same inside every worker process.


def _openapi_docs_store_get(key: String) raises -> String:
    """Read a snapshot from the process-global ``nova_openapi_docs`` slot."""
    var store = Python.import_module("sys").modules.setdefault(
        PythonObject("nova_openapi_docs"), Python.dict()
    )
    return String(store.get(PythonObject(key), PythonObject("")))


def _openapi_docs_store_set(key: String, value: String) raises:
    """Write a snapshot into the process-global ``nova_openapi_docs`` slot."""
    var store = Python.import_module("sys").modules.setdefault(
        PythonObject("nova_openapi_docs"), Python.dict()
    )
    _ = store.__setitem__(PythonObject(key), value=PythonObject(value))


def _serve_openapi_spec(req: NovaRequest) raises -> Response:
    """Handler for ``GET /openapi.json`` (auto-mounted)."""
    return _resp_json(_openapi_docs_store_get("spec"))


def _serve_openapi_docs(req: NovaRequest) raises -> Response:
    """Handler for ``GET /docs`` (auto-mounted Swagger UI page)."""
    return _resp_html(_openapi_docs_store_get("html"))
