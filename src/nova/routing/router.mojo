"""Nova Layer 3 router — Segment Trie (Radix Tree) implementation."""

from nova.http import (
    Handler, Request, Response, allow_header, method_not_allowed, not_found,
)
from std.collections import List, Dict, Optional
from nova.core.backpressure import ConcurrencyGate
from nova.core.request import NovaRequest
from nova.routing.raw import RawRouter
from nova.routing.url_for import build_path, build_query
from nova.validation import Schema
from nova.http.problem import problem


comptime ANY_METHOD = "*"
"""Method slot value for a catch-all route.

Routes are stored as ``method + path`` segments, so this sentinel sits in
the method slot and matches **any** method — including ones Nova has no
helper for (``TRACE``, WebDAV verbs, …).  An exact-method route on the
same path always wins; see :meth:`Router.add_route`.
"""


comptime CANONICAL_METHODS = "GET HEAD POST PUT PATCH DELETE OPTIONS TRACE"
"""Well-known methods in their conventional reporting order.

Used to answer ``Allow`` with something the client can rely on: taken from
the trie, the same route set arrives in registration order, which means
the *same* application can emit ``Allow: GET, POST`` today and
``Allow: POST, GET`` after somebody moves a file. Byte-identical output
for an identical routing table is worth the two nested loops — and this
only runs while answering a request that matched no route.
"""


def _canonical_methods(found: List[String]) raises -> List[String]:
    """Reorder *found* canonically, keeping unknown methods at the end.

    Anything outside :data:`CANONICAL_METHODS` (WebDAV verbs, application
    specific ones) keeps its discovery order rather than being dropped.
    """
    var out = List[String]()
    var canon = String(CANONICAL_METHODS).split(" ")

    for i in range(len(canon)):
        var method = String(canon[i])
        for j in range(len(found)):
            if String(found[j]) == method:
                out.append(method)
                break

    for j in range(len(found)):
        var method = String(found[j])
        var already = False
        for i in range(len(out)):
            if String(out[i]) == method:
                already = True
                break
        if not already:
            out.append(method)

    return out^


# ── Route metadata (for introspection / OpenAPI) ─────────────────


struct RouteMeta(Movable, Copyable):
    """Describes one registered route for introspection (OpenAPI etc.).

    Fields:
        method: HTTP method in uppercase (``GET``, ``POST``, ...).
        path: URI template with ``{param}`` placeholders.
        path_params: Names of path parameters in registration order.
        schema: The route's declared body ``Schema``, if any. Carried here
            so introspection (OpenAPI) can document the same validation
            the dispatcher enforces — one declaration, two consumers.
    """
    var method: String
    var path: String
    var path_params: List[String]
    var schema: Optional[Schema]

    def __init__(
        out self,
        method: String,
        path: String,
        var path_params: List[String],
        var schema: Optional[Schema] = Optional[Schema](),
    ):
        self.method = method
        self.path = path
        self.path_params = path_params^
        self.schema = schema^


struct RouteHandler(Movable):
    """
    Wraps a route handler function pointer.

    Mojo 1.0b2 does not support inline function types in generic
    container type parameters (e.g. ``Dict[String, def(...)]``
    crashes ``ParamInf::inferForStruct``). Wrapping the function
    pointer in a concrete struct avoids this compiler limitation -
    the same pattern Flare uses with ``FnHandler``.
    """
    var f: def(NovaRequest) raises thin -> Response
    var schema: Optional[Schema]
    """Optional body schema. When present the dispatcher validates the JSON
    body before calling ``f`` and injects the result into ``req.validated``.
    ``Optional`` keeps plain routes exactly as they were — no parsing cost,
    no behaviour change."""

    @always_inline
    def __init__(
        out self,
        f: def(NovaRequest) raises thin -> Response,
        var schema: Optional[Schema] = Optional[Schema](),
    ):
        """Wrap ``f`` as a route handler. Inlined so the indirection
        layer is eliminated — the same pattern Flare uses with FnHandler."""
        self.f = f
        self.schema = schema^


struct RouteNode(Movable):
    """Trie node using arena-based index referencing to avoid pointer lifetimes."""
    var segment: String
    var is_param: Bool
    var param_name: String
    var handler_idx: Int
    var children: List[Int]

    def __init__(out self, segment: String):
        self.segment = segment
        self.handler_idx = -1
        self.children = List[Int]()
        
        # Parse a dynamic segment, e.g. "{id}" -> is_param=True, param_name="id"
        if segment.find("{") == 0 and segment.rfind("}") == segment.byte_length() - 1 and segment.byte_length() > 2:
            self.is_param = True
            # Slice inside {}: StringSlice -> String explicit conversion
            self.param_name = String(segment[byte=1:segment.byte_length()-1])
        else:
            self.is_param = False
            self.param_name = ""


struct Router(Movable, Handler):
    var nodes: List[RouteNode]
    var handlers: List[RouteHandler]
    var limits: Dict[Int, ConcurrencyGate]
    """Per-route admission caps keyed by ``handler_idx`` (backpressure)."""
    var named: Dict[String, String]
    """Route name → URI template, for :meth:`url_for`."""
    var pure: Dict[Int, Bool]
    """Handler indices that promised a Python-free lane — see
    :meth:`add_route`.  The key is the ``handler_idx``, so the promise
    follows the route through the trie instead of a second copy of the
    path."""
    var raw: RawRouter
    """Raw (pure-Mojo) route lane — see :mod:`nova.routing.raw`."""

    def __init__(out self):
        self.nodes = List[RouteNode]()
        self.handlers = List[RouteHandler]()
        self.limits = Dict[Int, ConcurrencyGate]()
        self.named = Dict[String, String]()
        self.pure = Dict[Int, Bool]()
        self.raw = RawRouter()
        # Index 0 is always the virtual root node (Root)
        self.nodes.append(RouteNode("ROOT"))

    def _parse_segments(self, path: String) raises -> List[String]:
        """
        Split a path into its non-empty segments.

        Leading, trailing and doubled slashes produce empty parts; they are
        dropped so ``/a//b/`` and ``/a/b`` enter the trie identically.

        The method segment is added by the caller — only the path is walked
        here, because :func:`_match_path_from` starts *below* the method
        node and so has no method to prepend.
        """
        var segments = List[String]()

        var parts = path.split("/")
        for i in range(len(parts)):
            if parts[i].byte_length() > 0:
                segments.append(String(parts[i]))
        return segments^

    def add_route(
        mut self,
        method: String,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        max_concurrent: Int = 0,
        name: String = "",
        python_free: Bool = False,
        var schema: Optional[Schema] = Optional[Schema](),
    ) raises:
        """Insert a route into the segment trie.

        Args:
            method: HTTP method in uppercase, or ``"*"``
                (:data:`ANY_METHOD`) for a catch-all that matches every
                method — the escape hatch for mounting a WSGI / ASGI app
                that speaks methods Nova has no helper for.  A route on
                the same path with a concrete method takes precedence.
            path: URI template with ``{param}`` placeholders.
            handler: Route handler.
            max_concurrent: Admission cap for this route — at most this
                many requests in flight at once; further requests get a
                503 instead of queueing.  ``0`` (default) means
                unlimited, which is the pre-existing behaviour.
            name: Optional name for :meth:`url_for`. A route without one
                can still be dispatched; it just cannot be built back
                into a URL. Names are unique — registering the same name
                twice is an error rather than a silent overwrite,
                because the first route would become unreachable by name
                with nothing pointing that out.
            python_free: The author's promise that this route — its
                handler, and every hook/middleware the request crosses
                on the way to it — never reaches CPython. Nova cannot
                prove that about an arbitrary closure, so it has to be
                declared; see
                :meth:`~nova.assembly.app_handler.NovaAppHandler.python_free`.
            schema: Optional body ``Schema``. When given, the dispatcher
                validates the request body before the handler and injects
                the validated field dict into ``req.validated``; a failure
                short-circuits to a 422 response without ever calling the
                handler. Routes without one are unchanged.
        """
        if name.byte_length() > 0:
            if self.named.find(name):
                raise Error(
                    "url_for: route name '" + name + "' is already taken by "
                    + String(self.named[name])
                )
            self.named[name] = String(path)

        var segments = List[String]()
        segments.append(method)
        var path_segments = self._parse_segments(String(path))
        for i in range(len(path_segments)):
            segments.append(String(path_segments[i]))
        var curr_idx = 0

        for i in range(len(segments)):
            var seg = segments[i]
            var found_child_idx = -1

            # Look for an existing child matching this segment
            for j in range(len(self.nodes[curr_idx].children)):
                var child_idx = self.nodes[curr_idx].children[j]
                if self.nodes[child_idx].segment == seg:
                    found_child_idx = child_idx
                    break

            if found_child_idx == -1:
                # Not found — create a new node and append it to the arena
                var new_node = RouteNode(seg)
                var new_idx = len(self.nodes)
                self.nodes.append(new_node^)
                # Record the new node's index in the current node's children
                self.nodes[curr_idx].children.append(new_idx)
                curr_idx = new_idx
            else:
                curr_idx = found_child_idx

        # Bind the handler on the final node
        var h_idx = len(self.handlers)
        self.handlers.append(RouteHandler(handler, schema^))
        self.nodes[curr_idx].handler_idx = h_idx
        if max_concurrent > 0:
            self.limits[h_idx] = ConcurrencyGate(max_concurrent)
        if python_free:
            self.pure[h_idx] = True

    def undeclared_routes(self) -> Int:
        """How many ordinary routes made no Python-free promise.

        Zero means every ordinary route in this app declared itself
        pure — which is what lets
        :meth:`~nova.assembly.app_handler.NovaAppHandler.serves_python`
        answer ``False`` for an app that is not made of raw routes.
        """
        return len(self.handlers) - len(self.pure)

    def declares_pure(self, method: String, path: String) raises -> Bool:
        """Whether the route that *method* + *path* matches promised a
        Python-free lane.

        ``path`` must already be stripped of its query string.  The
        catch-all (``*``) is the fallback, exactly as in
        :meth:`match`: a concrete method beats it when both are
        registered.
        """
        var params = Dict[String, String]()
        var hit = self._walk_from(method, path, params)
        if not hit:
            params = Dict[String, String]()
            hit = self._walk_from(String(ANY_METHOD), path, params)
        if not hit:
            return False
        return self.pure.find(hit.value()) is not None

    def add_raw(
        mut self,
        method: String,
        path: String,
        handler: def(Request) raises thin -> Response,
        offload: Bool = True,
        max_concurrent: Int = 0,
    ) raises:
        """Register a raw (pure-Mojo) route — see :mod:`nova.routing.raw`.

        Args:
            method: HTTP method in uppercase.
            path: Exact path matched literally (no path parameters).
            handler: Pure-Mojo handler taking Flare's ``Request``.
            offload: Serve this route on a worker pthread.
            max_concurrent: Admission cap (``0`` = unlimited).
        """
        self.raw.add(
            method, path, handler, offload=offload,
            max_concurrent=max_concurrent,
        )

    def url_for(self, name: String) raises -> String:
        """Build the URL of a route with no path parameters.

        See :meth:`url_for` — this is the ``/about`` case.
        """
        var empty = Dict[String, String]()
        return self.url_for(name, empty)

    def url_for(self, name: String, params: Dict[String, String]) raises -> String:
        """Build the URL of the route registered under *name*.

        Args:
            name: The name given at registration.
            params: Values for the route's ``{param}`` placeholders.
                Keys that are not path parameters become the query
                string, sorted by key.

        Returns:
            The path, with every value percent-encoded per component.

        Raises:
            Unknown name, or a value missing for one of the route's
            parameters. Both are bugs in the caller, and both are
            cheaper to find here than as a 404 in a browser.

        Example::

            app.get("/users/{id}", show_user, name="user")
            app.url_for("user", {"id": "42"})      # /users/42
            app.url_for("user", {"id": "42", "tab": "posts"})
            # /users/42?tab=posts.
        """
        var template = self.named.find(name)
        if not template:
            raise Error("url_for: no route named '" + name + "'")
        var used = List[String]()
        var path = build_path(String(template.value()), params, used)
        return path + build_query(params, used)

    def gate(self, handler_idx: Int) raises -> Optional[ConcurrencyGate]:
        """Return the admission gate for a route, or ``None`` if it has one.

        Args:
            handler_idx: Index returned by :meth:`match`.
        """
        return self.limits.find(handler_idx)

    def _walk_from(
        self,
        method_seg: String,
        path: String,
        mut params: Dict[String, String],
    ) raises -> Optional[Int]:
        """Walk the trie for one concrete method segment.

        ``path`` is already stripped of its query string.  On a miss
        ``params`` may hold partial path values, so callers that retry
        with a different method start from a fresh dict.
        """
        # Every child of the root is the method node of one lane; there is
        # nothing else on that level to walk, so pick it directly and let
        # _match_path_from own the shared "static first, param second" loop.
        var method_idx = -1
        for j in range(len(self.nodes[0].children)):
            var child_idx = self.nodes[0].children[j]
            if self.nodes[child_idx].segment == method_seg:
                method_idx = child_idx
                break

        if method_idx == -1:
            return Optional[Int](None)

        var handler_idx = self._match_path_from(method_idx, path, params)
        if handler_idx < 0:
            return Optional[Int](None)

        return Optional[Int](handler_idx)

    def _match_path_from(
        self,
        start_idx: Int,
        path: String,
        mut params: Dict[String, String],
    ) raises -> Int:
        """Walk *path* below the node at *start_idx*; return handler idx or -1.

        The shared half of the trie walk: both :func:`_walk_from` (the
        request's own method, then ``*``) and :func:`allowed_methods`
        (every other method, for the ``Allow`` header) ask the same
        question about the same nodes, so the answer should not exist in
        two copies that can drift.
        """
        var segments = self._parse_segments(path)
        var curr_idx = start_idx

        for i in range(len(segments)):
            var seg = segments[i]
            var matched_idx = -1

            # 1. Try an exact (static) match first
            for j in range(len(self.nodes[curr_idx].children)):
                var child_idx = self.nodes[curr_idx].children[j]
                if not self.nodes[child_idx].is_param and self.nodes[child_idx].segment == seg:
                    matched_idx = child_idx
                    break

            # 2. Fall back to a dynamic-parameter match
            if matched_idx == -1:
                for j in range(len(self.nodes[curr_idx].children)):
                    var child_idx = self.nodes[curr_idx].children[j]
                    if self.nodes[child_idx].is_param:
                        matched_idx = child_idx
                        params[self.nodes[child_idx].param_name] = seg
                        break

            if matched_idx == -1:
                return -1

            curr_idx = matched_idx

        return self.nodes[curr_idx].handler_idx

    def _walk_trie(self, req: Request, mut params: Dict[String, String]) raises -> Optional[Int]:
        """Walk the trie to match a route and extract path params without
        invoking the handler.

        ``params`` is created by the caller; matched path parameters are
        filled into it directly.  Returns the matching ``handler_idx``
        or ``None`` when nothing matches.

        Order matters: the request's own method is tried first and the
        catch-all registered under :data:`ANY_METHOD` is the fallback, so
        a concrete ``app.get`` on a path beats an ``app.any`` next to it.
        """
        var url = req.url
        var qmark = url.find("?")
        var path = url if qmark < 0 else String(url[byte=0:qmark])

        var hit = self._walk_from(req.method, path, params)
        if hit:
            return hit^

        # 上一次匹配可能半途往 params 里写过东西 —— 重来一次就先清空。
        params = Dict[String, String]()
        return self._walk_from(String(ANY_METHOD), path, params)

    def match(self, req: Request, mut params: Dict[String, String]) raises -> Optional[Int]:
        """Public API: match a route, fill ``params``, and return the
        ``handler_idx`` without invoking the handler.

        Used by the middleware Pipeline — the caller passes in a fresh
        ``Dict``, ``match`` fills the path parameters, and the app
        handler builds the ``Pipeline(middlewares, handler_func)``.
        """
        return self._walk_trie(req, params)

    def allowed_methods(self, req: Request) raises -> List[String]:
        """Every method registered on the *path* of ``req``, in a stable order.

        Empty means the path itself is unknown, i.e. answer **404**; anything
        else means the path exists and the client merely picked a verb that
        is not among them, i.e. answer **405** with the list as ``Allow``.
        That distinction used not to exist: a wrong method and a wrong path
        both answered 404, so "the endpoint moved" and "you used the wrong
        verb" were the same wire response.

        Both lanes are asked — the ordinary trie (one walk per registered
        method below the root) and the raw lane (:meth:`RawRouter.methods_for`)
        — because a path registered only with ``app.raw_get`` would
        otherwise still look nonexistent from here.

        The method is deliberately **not** limited to ones a client ever
        sees inside a successfully routed request: the answer is a property
        of the routing table, so it is the same whether the request failed
        or never happened at all.
        """
        var url = req.url
        var qmark = url.find("?")
        var path = String(url) if qmark < 0 else String(url[byte=0:qmark])

        var found = List[String]()
        for j in range(len(self.nodes[0].children)):
            var method_idx = self.nodes[0].children[j]
            var method = self.nodes[method_idx].segment
            if method == String(ANY_METHOD):
                # "*" cannot be sent by a client, and the request already
                # lost the chance to match it — advertising it would tell
                # clients to retry with something that never parses.
                continue
            var probe = Dict[String, String]()
            if self._match_path_from(method_idx, path, probe) >= 0:
                found.append(String(method))

        var raw_methods = self.raw.methods_for(path)
        for i in range(len(raw_methods)):
            var m = String(raw_methods[i])
            var seen = False
            for j in range(len(found)):
                if String(found[j]) == m:
                    seen = True
                    break
            if not seen:
                found.append(m)

        return _canonical_methods(found)

    def dispatch(self, req: Request) raises -> Response:
        """Walk the trie, match a route, and call the handler (bypassing middlewares)."""
        var params = Dict[String, String]()
        var handler_idx_opt = self._walk_trie(req, params)
        if not handler_idx_opt:
            # A miss is two different things, and only one of them is "not
            # found": the path may exist perfectly well under other verbs.
            # RFC 9110 §15.5.6 makes Allow mandatory on 405 precisely
            # because a 405 without it tells the client nothing it did not
            # already know — it has to guess which verb would have worked.
            var allowed = self.allowed_methods(req)
            if len(allowed) > 0:
                var allow_value = allow_header(allowed)
                return method_not_allowed(
                    allow_value,
                    req.method + " " + String(req.url)
                    + " -> allowed: " + allow_value,
                )
            return not_found(
                "Nova 404: Route not found -> "
                + req.method + " " + String(req.url)
            )
        var handler_idx = handler_idx_opt.take()
        var nova_req = NovaRequest(req, params^)
        # Same declared-schema gate as the full app pipeline (bypassing
        # middlewares here, but validation must still hold).
        var route_schema = self.handlers[handler_idx].schema.copy()
        if route_schema:
            try:
                var result = route_schema.value().validate(nova_req.json())
                if not result.is_ok():
                    return result.error_response()
                nova_req.validated = result.unwrap()
            except e:
                var p = problem(422)
                p.detail = String("Invalid JSON body: " + String(e))
                return p.to_response()
        return self.handlers[handler_idx].f(nova_req)

    # ── Route introspection (OpenAPI derivation) ────────────────────────────

    def walk_routes(self) raises -> List[RouteMeta]:
        """Walk the trie and return every registered route as ``RouteMeta``.

        DFS from the root node collects method + path template +
        path-parameter names.  Routes with no handler are skipped.
        """
        var out = List[RouteMeta]()
        # Start DFS from root (index 0), collecting segments.
        var method_buf = List[String]()
        var path_buf = List[String]()
        var param_buf = List[String]()
        _dfs_walk(
            self.nodes, self.handlers, node_idx=0,
            method_buf=method_buf, path_buf=path_buf,
            param_buf=param_buf, routes=out,
        )
        return out^

    # ── Handler trait impl ──────────────────────────────────────────────────

    def serve(self, req: Request) raises -> Response:
        """Handler trait: delegates to the routing dispatch.

        Makes ``Router`` compatible with ``HttpServer.serve``'s
        ``Handler``-typed overload, the same pattern Flare's own
        ``Router`` uses.
        """
        return self.dispatch(req)


# ── Free function: DFS walk for introspection ───────────────────


struct _WalkFrame(Movable):
    """Explicit DFS frame used to avoid recursive calls in Mojo."""
    var node_idx: Int
    var next_child: Int
    var method_len: Int
    var path_len: Int
    var param_len: Int
    var entered: Bool

    def __init__(
        out self,
        node_idx: Int,
        method_len: Int,
        path_len: Int,
        param_len: Int,
    ):
        self.node_idx = node_idx
        self.next_child = 0
        self.method_len = method_len
        self.path_len = path_len
        self.param_len = param_len
        self.entered = False


def _dfs_walk(
    nodes: List[RouteNode],
    handlers: List[RouteHandler],
    node_idx: Int,
    mut method_buf: List[String],
    mut path_buf: List[String],
    mut param_buf: List[String],
    mut routes: List[RouteMeta],
) raises:
    """Iteratively walk the trie to collect route metadata.

    Uses an explicit stack instead of recursive calls to avoid Mojo's
    recursion diagnostics and to guard against accidental graph cycles.
    """
    if node_idx < 0 or node_idx >= len(nodes):
        return

    var stack = List[_WalkFrame]()
    stack.append(
        _WalkFrame(
            node_idx=node_idx,
            method_len=len(method_buf),
            path_len=len(path_buf),
            param_len=len(param_buf),
        )
    )

    while len(stack) > 0:
        var top_i = len(stack) - 1
        var curr_idx = stack[top_i].node_idx

        if not stack[top_i].entered:
            # Skip invalid nodes and cycle edges defensively.
            if curr_idx < 0 or curr_idx >= len(nodes):
                _ = stack.pop()
                continue
            var in_path = False
            for k in range(top_i):
                if stack[k].node_idx == curr_idx:
                    in_path = True
                    break
            if in_path:
                _ = stack.pop()
                continue
            stack[top_i].entered = True

            # Root node (segment=="ROOT") contributes nothing to the path.
            var is_root = curr_idx == 0 and nodes[curr_idx].segment == "ROOT"
            if not is_root:
                var seg = nodes[curr_idx].segment
                var is_param = nodes[curr_idx].is_param
                # Method is always the first non-root segment.
                if len(method_buf) == 0:
                    method_buf.append(seg)
                else:
                    if is_param:
                        path_buf.append("{" + nodes[curr_idx].param_name + "}")
                        param_buf.append(nodes[curr_idx].param_name)
                    else:
                        path_buf.append(seg)

            # Emit route if this node has a handler.
            if nodes[curr_idx].handler_idx >= 0:
                var method = method_buf[0] if len(method_buf) > 0 else ""
                # 通配路由不进 introspection：OpenAPI 里没有「任意方法」这个
                # 操作，硬塞一个 "*" 只会产出一份不合法的文档。
                if method == String(ANY_METHOD):
                    continue
                var path = "/"
                for i in range(len(path_buf)):
                    if i > 0:
                        path += "/"
                    path += path_buf[i]
                var params_copy = List[String]()
                for i in range(len(param_buf)):
                    params_copy.append(param_buf[i])
                # Carry the declared schema so OpenAPI can document the
                # same validation the dispatcher enforces.
                var h_idx = nodes[curr_idx].handler_idx
                var route_schema = handlers[h_idx].schema.copy()
                routes.append(
                    RouteMeta(
                        method=method,
                        path=path,
                        path_params=params_copy^,
                        schema=route_schema^,
                    )
                )

        var n_children = len(nodes[curr_idx].children)
        if stack[top_i].next_child < n_children:
            var child_pos = stack[top_i].next_child
            stack[top_i].next_child += 1
            var child_idx = nodes[curr_idx].children[child_pos]

            if child_idx >= 0 and child_idx < len(nodes):
                stack.append(
                    _WalkFrame(
                        node_idx=child_idx,
                        method_len=len(method_buf),
                        path_len=len(path_buf),
                        param_len=len(param_buf),
                    )
                )
            continue

        # Done with this node: backtrack and clear on-path marker.
        var method_len = stack[top_i].method_len
        var path_len = stack[top_i].path_len
        var param_len = stack[top_i].param_len
        while len(method_buf) > method_len:
            _ = method_buf.pop()
        while len(path_buf) > path_len:
            _ = path_buf.pop()
        while len(param_buf) > param_len:
            _ = param_buf.pop()

        _ = stack.pop()