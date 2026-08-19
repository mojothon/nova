"""Nova Layer 3 router — Segment Trie (Radix Tree) implementation."""

from flare.http import Handler, Request, Response, not_found
from std.collections import List, Dict, Optional
from nova.core.request import NovaRequest


# ── Route metadata (for introspection / OpenAPI) ─────────────────


struct RouteMeta(Movable, Copyable):
    """Describes one registered route for introspection (OpenAPI etc.).

    Fields:
        method: HTTP method in uppercase (``GET``, ``POST``, ...).
        path: URI template with ``{param}`` placeholders.
        path_params: Names of path parameters in registration order.
    """
    var method: String
    var path: String
    var path_params: List[String]

    def __init__(
        out self,
        method: String,
        path: String,
        var path_params: List[String],
    ):
        self.method = method
        self.path = path
        self.path_params = path_params^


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

    @always_inline
    def __init__(out self, f: def(NovaRequest) raises thin -> Response):
        """Wrap ``f`` as a route handler. Inlined so the indirection
        layer is eliminated — the same pattern Flare uses with FnHandler."""
        self.f = f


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
        
        # 解析动态参数，例如 "{id}" -> is_param=True, param_name="id"
        if segment.find("{") == 0 and segment.rfind("}") == segment.byte_length() - 1 and segment.byte_length() > 2:
            self.is_param = True
            # 截取 {} 中间的字符串：StringSlice → String 显式构造
            self.param_name = String(segment[byte=1:segment.byte_length()-1])
        else:
            self.is_param = False
            self.param_name = ""


struct Router(Movable, Handler):
    var nodes: List[RouteNode]
    var handlers: List[RouteHandler]

    def __init__(out self):
        self.nodes = List[RouteNode]()
        self.handlers = List[RouteHandler]()
        # 索引 0 永远是虚拟根节点 (Root)
        self.nodes.append(RouteNode("ROOT"))

    def _parse_segments(self, method: String, path: String) raises -> List[String]:
        """
        将请求拆分为段，例如 GET /users/{id} -> ["GET", "users", "{id}"].
        """
        var segments = List[String]()
        segments.append(method)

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
    ) raises:
        """将路由插入到 Segment Trie 中."""
        var segments = self._parse_segments(method, String(path))
        var curr_idx = 0

        for i in range(len(segments)):
            var seg = segments[i]
            var found_child_idx = -1

            # 在当前节点的子节点中查找是否已有该段
            for j in range(len(self.nodes[curr_idx].children)):
                var child_idx = self.nodes[curr_idx].children[j]
                if self.nodes[child_idx].segment == seg:
                    found_child_idx = child_idx
                    break

            if found_child_idx == -1:
                # 如果没有找到，创建新节点并加入 Arena
                var new_node = RouteNode(seg)
                var new_idx = len(self.nodes)
                self.nodes.append(new_node^)
                # 将新节点的索引添加到当前节点的 children 中
                self.nodes[curr_idx].children.append(new_idx)
                curr_idx = new_idx
            else:
                curr_idx = found_child_idx

        # 在最后一个节点上绑定 Handler
        var h_idx = len(self.handlers)
        self.handlers.append(RouteHandler(handler))
        self.nodes[curr_idx].handler_idx = h_idx

    def _walk_trie(self, req: Request, mut params: Dict[String, String]) raises -> Optional[Int]:
        """遍历 Trie 树进行路由匹配并提取动态参数，不调用 handler.

        ``params`` 由调用方创建传入，匹配到的路径参数会直接填入其中。
        返回匹配到的 handler_idx，未匹配时返回 None。
        """
        var method = req.method
        var url = req.url
        var qmark = url.find("?")
        var path = url if qmark < 0 else String(url[byte=0:qmark])

        var segments = self._parse_segments(method, String(path))
        var curr_idx = 0

        for i in range(len(segments)):
            var seg = segments[i]
            var matched_idx = -1

            # 1. 优先尝试精确匹配 (Static Match)
            for j in range(len(self.nodes[curr_idx].children)):
                var child_idx = self.nodes[curr_idx].children[j]
                if not self.nodes[child_idx].is_param and self.nodes[child_idx].segment == seg:
                    matched_idx = child_idx
                    break

            # 2. 如果精确匹配失败，尝试动态参数匹配 (Param Match)
            if matched_idx == -1:
                for j in range(len(self.nodes[curr_idx].children)):
                    var child_idx = self.nodes[curr_idx].children[j]
                    if self.nodes[child_idx].is_param:
                        matched_idx = child_idx
                        params[self.nodes[child_idx].param_name] = seg
                        break

            if matched_idx == -1:
                return Optional[Int](None)

            curr_idx = matched_idx

        if self.nodes[curr_idx].handler_idx != -1:
            return Optional[Int](self.nodes[curr_idx].handler_idx)

        return Optional[Int](None)

    def match(self, req: Request, mut params: Dict[String, String]) raises -> Optional[Int]:
        """公开 API：匹配路由，填入 params 并返回 handler_idx，不调用 handler.

        供中间件 Pipeline 使用——调用方创建 Dict 传入，match 填充路径参数，
        NovaAppHandler 再据此构造 Pipeline(middlewares, handler_func)。
        """
        return self._walk_trie(req, params)

    def dispatch(self, req: Request) raises -> Response:
        """遍历 Trie 树匹配路由并调用 handler（不走中间件）."""
        var params = Dict[String, String]()
        var handler_idx_opt = self._walk_trie(req, params)
        if not handler_idx_opt:
            return not_found(
                "Nova 404: Route not found -> "
                + req.method + " " + String(req.url)
            )
        var handler_idx = handler_idx_opt.take()
        var nova_req = NovaRequest(req, params^)
        return self.handlers[handler_idx].f(nova_req^)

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
            self.nodes, node_idx=0,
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
                var path = "/"
                for i in range(len(path_buf)):
                    if i > 0:
                        path += "/"
                    path += path_buf[i]
                var params_copy = List[String]()
                for i in range(len(param_buf)):
                    params_copy.append(param_buf[i])
                routes.append(
                    RouteMeta(method=method, path=path, path_params=params_copy^)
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