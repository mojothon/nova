"""MCP Server — JSON-RPC dispatcher for Nova.

Uses Python-backed shared state (``sys._nova_mcp``) for tool/resource/
prompt registrations — the same pattern as the DI container.

Implements the MCP 2024-11-05 server surface over the Streamable HTTP
transport: ``initialize``, ``ping``, ``tools/list``, ``tools/call``,
``resources/list``, ``resources/read``, ``prompts/list`` and
``prompts/get``.  Handler failures and tool timeouts surface as MCP
``isError: true`` tool results; ``McpServer(tool_timeout_ms=...)``
bounds handler execution (``0`` disables).

Quick start::

    from nova.mcp import (
        mcp_init_server, mcp_handler, mcp_handler_get,
        McpServer, McpServerInfo, McpServerCapabilities,
        McpTool, ToolInputSchema, ToolInputProperty,
    )

    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("MyTools", "1.0"), caps)
    server.register_tool(
        McpTool(name="greet", ...),
        greet_handler,
    )
    mcp_init_server(server^)

    app.post("/mcp", mcp_handler)
    app.get("/mcp", mcp_handler_get)
"""

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.http.body import ChunkSource
from nova.http.cancel import Cancel
from nova.http.response import stream_response

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import (
    SseChannel, SseEvent, stream_sse_response,
)
from nova.app import Nova

from nova.mcp.types import (
    JsonRpcRequest, JsonRpcResponse, JsonRpcErrorResponse,
    McpServerInfo, McpServerCapabilities,
    McpTool, ToolInputProperty, ToolInputSchema,
    McpResource, McpPrompt,
    _new_object, _new_array,
    build_text_content, build_tool_result,
    try_get_string, try_get_int, try_get_value,
    mcp_set_tools, mcp_get_tools_json,
    mcp_set_resources, mcp_get_resources_json,
    mcp_set_prompts, mcp_get_prompts_json,
    mcp_set_timeout_ms, mcp_get_timeout_ms,
    mcp_set_lookup, mcp_get_lookup, mcp_lookup_resolve,
    mcp_set_agent_tool, mcp_get_agent_tool,
    mcp_set_server_info, mcp_get_server_info,
    mcp_set_handler, mcp_get_handler, mcp_call_handler,
    _mcp_store,
    MCP_PROTO_VERSION,
    MCP_INITIALIZE, MCP_INITIALIZED,
    MCP_TOOLS_LIST, MCP_TOOLS_CALL,
    MCP_RESOURCES_LIST, MCP_RESOURCES_READ,
    MCP_PROMPTS_LIST, MCP_PROMPTS_GET,
    MCP_PING, MCP_SAMPLING_CREATE_MESSAGE,
)


# ══════════════════════════════════════════════════════════════════════════════
# McpServer (builder)
# ══════════════════════════════════════════════════════════════════════════════


struct McpServer(Movable):
    """Builder for MCP server configuration.

    Collects tools, resources, and prompts.  After configuration,
    call ``mcp_init_server()`` to install into the shared state.

    ``tool_timeout_ms`` bounds every handler invocation (tools/call,
    resources/read, prompts/get); on expiry the tool result is returned
    with ``isError: true``.  ``0`` disables the bound.

    Example::

        var caps = McpServerCapabilities(tools=True)
        var server = McpServer(McpServerInfo("My Server", "1.0"), caps)
        server.register_tool(
            McpTool(name="greet", description="Greet a user",
                    input_schema=schema),
            greet_handler,
        )
        mcp_init_server(server^)
    """

    var server_info: McpServerInfo
    var capabilities: McpServerCapabilities
    var tools: List[McpTool]
    var resources: List[McpResource]
    var prompts: List[McpPrompt]
    var tool_timeout_ms: Int

    def __init__(
        out self,
        server_info: McpServerInfo = McpServerInfo(),
        capabilities: McpServerCapabilities = McpServerCapabilities(),
        tool_timeout_ms: Int = 0,
    ):
        self.server_info = server_info.copy()
        self.capabilities = capabilities.copy()
        self.tools = List[McpTool]()
        self.resources = List[McpResource]()
        self.prompts = List[McpPrompt]()
        self.tool_timeout_ms = tool_timeout_ms

    def register_tool(mut self, tool: McpTool, handler: PythonObject) raises:
        """Register a tool with a Python callable handler.

        Args:
            tool: Tool definition.
            handler: Python callable ``def handler(args_dict) -> list[dict]``.
        """
        self.capabilities.has_tools = True
        var key = tool.handler_name if tool.handler_name != "" else tool.name
        mcp_set_handler(key, handler)
        self.tools.append(tool.copy())

    def register_resource(mut self, resource: McpResource, handler: PythonObject) raises:
        """Register a resource with a Python callable handler.

        The handler receives the full request params dict
        (``{"uri": ...}``) and returns a list of resource contents
        (``[{"uri": ..., "mimeType": ..., "text": ...}]``).
        """
        self.capabilities.has_resources = True
        var key = resource.handler_name if resource.handler_name != "" else resource.uri
        mcp_set_handler(key, handler)
        self.resources.append(resource.copy())

    def register_prompt(mut self, prompt: McpPrompt, handler: PythonObject) raises:
        """Register a prompt with a Python callable handler.

        The handler receives the full request params dict
        (``{"name": ..., "arguments": ...}``) and returns a list of
        prompt messages (``[{"role": "user", "content": {...}}]``).
        """
        self.capabilities.has_prompts = True
        var key = prompt.handler_name if prompt.handler_name != "" else prompt.name
        mcp_set_handler(key, handler)
        self.prompts.append(prompt.copy())


# ══════════════════════════════════════════════════════════════════════════════
# Init: Serialize server config into Python-backed store
# ══════════════════════════════════════════════════════════════════════════════


def mcp_init_server(var server: McpServer) raises:
    """Serialize *server* configuration into ``sys._nova_mcp``.

    Ownership of *server* is consumed.
    """
    mcp_set_server_info(
        name=server.server_info.name,
        version=server.server_info.version,
        has_tools=server.capabilities.has_tools,
        has_resources=server.capabilities.has_resources,
        has_prompts=server.capabilities.has_prompts,
        has_sampling=server.capabilities.has_sampling,
        has_logging=server.capabilities.has_logging,
    )

    var tools_arr = _new_array()
    for i in range(len(server.tools)):
        tools_arr.append(server.tools[i].to_value())
    mcp_set_tools(dumps(tools_arr))

    var resources_arr = _new_array()
    for i in range(len(server.resources)):
        resources_arr.append(server.resources[i].to_value())
    mcp_set_resources(dumps(resources_arr))

    var prompts_arr = _new_array()
    for i in range(len(server.prompts)):
        prompts_arr.append(server.prompts[i].to_value())
    mcp_set_prompts(dumps(prompts_arr))

    # uri/name → handler-name lookup so resources/read and prompts/get
    # can resolve the handler from the request payload.
    var lookup = Python.dict()
    var set_kv = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
    for i in range(len(server.resources)):
        var res = server.resources[i].copy()
        var rname = res.handler_name if res.handler_name != "" else res.uri
        set_kv(lookup, PythonObject(res.uri), PythonObject(rname))
    for i in range(len(server.prompts)):
        var pr = server.prompts[i].copy()
        var pname = pr.handler_name if pr.handler_name != "" else pr.name
        set_kv(lookup, PythonObject(pr.name), PythonObject(pname))
    mcp_set_lookup(lookup)

    mcp_set_timeout_ms(server.tool_timeout_ms)

    # Ensure the live SSE subscriber pool exists (long-lived connections).
    _ = _mcp_subscribers()


# ══════════════════════════════════════════════════════════════════════════════
# Mount: register an MCP endpoint on a Nova app (extension seam)
# ══════════════════════════════════════════════════════════════════════════════


def mcp_mount(mut app: Nova, path: String, var server: McpServer) raises:
    """Register an MCP endpoint at *path* on a :class:`Nova` app.

    Installs tools/resources/prompts into global state, then registers
    both POST (JSON-RPC) and GET (SSE) routes at *path*.  This is the
    extension-seam replacement for the former ``Nova.mcp()`` method: it
    keeps ``nova.app`` free of any static import from ``nova.mcp`` so the
    dependency graph stays one-directional (app ← mcp).

    Example::

        var mcp = McpServer(McpServerInfo("MyTools", "1.0"), caps)
        mcp.register_tool(McpTool(name="greet", ...), handler)
        mcp_mount(mut app, "/mcp", mcp^)
    """
    mcp_init_server(server^)
    app.post(path, mcp_handler)
    app.get(path, mcp_handler_get)


# ══════════════════════════════════════════════════════════════════════════════
# Route handlers
# ══════════════════════════════════════════════════════════════════════════════


def mcp_handler(req: NovaRequest) raises -> Response:
    """MCP POST handler — JSON-RPC dispatch.

    Use with ``app.post("/mcp", mcp_handler)``.  When a rate limit is
    configured (:func:`mcp_set_rate_limit`) or OAuth is required
    (:func:`nova.mcp.oauth.mcp_set_oauth_required`) the gate runs first:
    a drained token bucket answers ``429`` and a missing/invalid bearer
    token answers ``401``.
    """
    if not _mcp_rate_allowed():
        return nova_json(
            '{"jsonrpc":"2.0","error":{"code":-32029,"message":"rate limit exceeded"}}',
            status=429,
        )
    if _mcp_oauth_required():
        var auth = req.header("Authorization", "")
        if not _mcp_oauth_check(auth):
            return nova_json(
                '{"jsonrpc":"2.0","error":{"code":-32001,"message":"unauthorized"}}',
                status=401,
            )
    return _dispatch_json_rpc(req)


# ── Rate limiting (MCP-level token bucket) ──────────────────────────────


def mcp_set_rate_limit(requests_per_minute: Int) raises:
    """Enable a per-process token bucket on :func:`mcp_handler`.

    The bucket holds ``requests_per_minute`` tokens and refills at
    ``rpm / 60`` tokens per second; a drained bucket answers ``429``.
    ``requests_per_minute <= 0`` disables the limiter (the default).
    """
    var store = _mcp_store()
    var cfg = Python.dict()
    Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg, PythonObject("rpm"), PythonObject(requests_per_minute)
    )
    Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg, PythonObject("tokens"), PythonObject(requests_per_minute)
    )
    Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        cfg, PythonObject("last"), PythonObject(0.0)
    )
    Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        store, PythonObject("rate_limit"), cfg
    )


def mcp_rate_limit_reset() raises:
    """Disable the rate limiter and drop its bucket (tests)."""
    var store = _mcp_store()
    Python.evaluate("lambda d,k: d.__setitem__(k, None)")(
        store, PythonObject("rate_limit")
    )


def _mcp_rate_allowed() raises -> Bool:
    """Token-bucket check — True admits the request, False ⇒ 429."""
    var store = _mcp_store()
    var cfg = Python.evaluate("lambda d: d.get('rate_limit')")(store)
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(cfg))
    )
    if is_none != 0:
        return True
    var rpm = Int(py=Python.evaluate("lambda c: int(c['rpm'])")(cfg))
    if rpm <= 0:
        return True
    var now = Float64(py=Python.float(
        Python.evaluate("lambda: __import__('time').time()")()
    ))
    var last = Float64(py=Python.float(Python.evaluate("lambda c: float(c['last'])")(cfg)))
    var tokens = Float64(py=Python.float(Python.evaluate("lambda c: float(c['tokens'])")(cfg)))
    var elapsed = now - last if last > 0.0 else 60.0
    var cap = Float64(rpm)
    var refill = elapsed * (Float64(rpm) / 60.0)
    tokens += refill
    if tokens > cap:
        tokens = cap
    Python.evaluate("lambda c,t: c.__setitem__('tokens', t)")(
        cfg, Python.float(tokens)
    )
    Python.evaluate("lambda c,n: c.__setitem__('last', n)")(cfg, Python.float(now))
    if tokens < 1.0:
        return False
    Python.evaluate("lambda c,t: c.__setitem__('tokens', t)")(
        cfg, Python.float(tokens - 1.0)
    )
    return True


# ── OAuth gate (bridge — implementation lives in nova.mcp.oauth) ────────


def _mcp_oauth_required() raises -> Bool:
    from nova.mcp.oauth import mcp_oauth_required

    return mcp_oauth_required()


def _mcp_oauth_check(auth: String) raises -> Bool:
    from nova.mcp.oauth import mcp_oauth_check_auth

    return mcp_oauth_check_auth(auth)


def mcp_handler_get(req: NovaRequest) raises -> Response:
    """MCP GET handler — long-lived SSE stream for server→client
    notifications.

    Use with ``app.get("/mcp", mcp_handler_get)``.  The stream stays
    open (the reactor flushes a ``: keep-alive`` heartbeat on idle
    writable edges) and server-side notifications published via
    :func:`mcp_notify` are broadcast to every active subscriber in the
    pool.  Subscribers whose client has gone away (cancelled) are marked
    closed and pruned lazily on the next broadcast.
    """
    var sid = req.header("MCP-Session-Id", "")
    if sid == "":
        return nova_json(
            '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Missing MCP-Session-Id header"}}',
            status=400,
        )

    var sub = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('queue', [])")(sub)
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    Python.evaluate("lambda s, sid: s.__setitem__('session', sid)")(sub, PythonObject(sid))

    var subs = _mcp_subscribers()
    Python.evaluate("lambda l, s: l.append(s)")(subs, sub)

    # Connected notification (kept for backwards compatibility).
    var hello = (
        '{"jsonrpc":"2.0","method":"notifications/message",'
        '"params":{"level":"info","data":"SSE stream connected"}}'
    )
    Python.evaluate("lambda s, f: s['queue'].append(f)")(sub, PythonObject("data: " + hello + "\n\n"))

    var src = McpEventSource(sub.copy())
    var resp = stream_response[McpEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


struct McpEventSource(ChunkSource, Movable):
    """A ``ChunkSource`` that drains pre-formatted MCP SSE frames.

    Each ``next(cancel)`` pulls the next buffered frame from the
    subscriber's Python queue (``{"queue": [...frames...], "closed":
    bool}``).  When the queue is empty the source emits a ``:
    keep-alive`` heartbeat so the reactor always has bytes to flush;
    when the subscriber is marked closed AND drained it returns ``None``
    to end the stream.  A cancelled client is marked ``closed`` so the
    pool prunes it on the next broadcast.

    Frames are stored as fully-formatted SSE text (``data: <json>\\n\\n``)
    by :func:`mcp_notify`, so this source needs no re-serialisation —
    it just moves bytes.
    """

    var _sub: PythonObject

    def __init__(out self, sub: PythonObject):
        self._sub = sub.copy()

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        if cancel.cancelled():
            Python.evaluate("lambda s: s.__setitem__('closed', True)")(self._sub)
            return Optional[List[UInt8]]()
        var q = Python.evaluate("lambda s: s.get('queue', [])")(self._sub)
        var n = Int(py=Python.evaluate("lambda l: int(len(l))")(q))
        if n > 0:
            var ev = Python.evaluate("lambda l: l.pop(0)")(q)
            var text = String(ev)
            var bytes = List[UInt8](capacity=text.byte_length())
            var p = text.unsafe_ptr()
            for i in range(text.byte_length()):
                bytes.append(p[unsafe_offset=i])
            return Optional[List[UInt8]](bytes^)
        var closed = Int(
            py=Python.evaluate("lambda s: int(s.get('closed', False))")(self._sub)
        )
        if closed != 0:
            return Optional[List[UInt8]]()
        var heartbeat = String(": keep-alive\n\n")
        var hb = List[UInt8](capacity=heartbeat.byte_length())
        var hp = heartbeat.unsafe_ptr()
        for i in range(heartbeat.byte_length()):
            hb.append(hp[unsafe_offset=i])
        return Optional[List[UInt8]](hb^)


def _mcp_subscribers() raises -> PythonObject:
    """Get or create the live SSE subscriber pool in ``sys._nova_mcp``."""
    var store = _mcp_store()
    var has_it = Python.evaluate(
        "lambda d: int('sse_subscribers' in d)"
    )(store)
    if Int(py=has_it) == 0:
        Python.evaluate("lambda d: d.__setitem__('sse_subscribers', [])")(store)
    return Python.evaluate("lambda d: d['sse_subscribers']")(store)


def mcp_notify(method: String, params: String = "{}") raises:
    """Broadcast a server→client notification to every active SSE
    subscriber.

    The frame is ``{"jsonrpc":"2.0","method":<method>,"params":<params>}``
    delivered as a single ``data:`` SSE event.  Subscribers marked
    ``closed`` are pruned lazily from the pool.

    Example::

        mcp_notify(
            "notifications/message",
            '{"level":"info","data":"tool finished"}',
        )
    """
    var full = "data: " + (
        '{"jsonrpc":"2.0","method":"' + method + '","params":' + params + "}"
    ) + "\n\n"
    _broadcast_frame(full)


def _broadcast_frame(full: String) raises:
    """Append a pre-formatted SSE frame to every live subscriber's queue.

    Subscribers marked ``closed`` are pruned lazily from the pool.
    """
    var subs = _mcp_subscribers()
    # Prune closed subscribers (iterate a copy, mutate in place).
    Python.evaluate(
        "lambda l: [l.remove(s) for s in l.copy() if s.get('closed', False)]"
    )(subs)
    # Broadcast to every survivor.
    Python.evaluate(
        "lambda l, f: [s['queue'].append(f) for s in l]"
    )(subs, PythonObject(full))


# ══════════════════════════════════════════════════════════════════════════════
# Sampling: server-initiated LLM sampling requests (2024-11-05)
# ══════════════════════════════════════════════════════════════════════════════


def mcp_request_sampling(
    messages_json: String,
    max_tokens: Int,
    system_prompt: String = "",
    temperature: Float64 = 1.0,
    stop_sequences: String = "[]",
) raises -> Int:
    """Issue a server-initiated ``sampling/createMessage`` request.

    The server broadcasts a JSON-RPC *request* (with an id) over the SSE
    subscriber pool; a connected client answers it by POSTing a JSON-RPC
    *response* with the same id back to the MCP endpoint.  This call is
    non-blocking — poll for the answer with
    :func:`mcp_poll_sampling_result`.

    Args:
        messages_json: JSON array of ``CreateMessageRequest`` messages.
        max_tokens: Maximum tokens for the sampled completion.
        system_prompt: Optional system prompt.
        temperature: Sampling temperature (default 1.0).
        stop_sequences: Optional JSON array of stop strings.

    Returns:
        The request id used to poll for the result.
    """
    var store = _mcp_store()
    var next_id = Int(
        py=Python.evaluate("lambda d: int(d.get('sampling_next_id', 0))")(store)
    ) + 1
    Python.evaluate(
        "lambda d, n: d.__setitem__('sampling_next_id', n)"
    )(store, PythonObject(next_id))
    Python.evaluate("lambda d: d.setdefault('sampling_results', {})")(store)

    var params = _new_object()
    params.set("messages", loads(messages_json))
    params.set("maxTokens", Value(max_tokens))
    if system_prompt != "":
        params.set("systemPrompt", Value(system_prompt))
    if temperature != 1.0:
        params.set("temperature", Value(temperature))
    if stop_sequences != "[]":
        params.set("stopSequences", loads(stop_sequences))
    var params_json = dumps(params)

    var full = (
        "data: " + '{"jsonrpc":"2.0","id":' + String(next_id)
        + ',"method":"' + MCP_SAMPLING_CREATE_MESSAGE
        + '","params":' + params_json + "}\n\n"
    )
    _broadcast_frame(full)
    return next_id


def mcp_poll_sampling_result(request_id: Int) raises -> Optional[String]:
    """Return (and consume) the result of a prior sampling request.

    Returns ``None`` while the client has not yet answered; the caller
    retries at its own cadence.
    """
    var store = _mcp_store()
    var results = Python.evaluate("lambda d: d.setdefault('sampling_results', {})")(store)
    var has = Python.evaluate(
        "lambda r, k: int(k in r)"
    )(results, PythonObject(request_id))
    if Int(py=has) == 0:
        return Optional[String]()
    var val = String(
        Python.evaluate("lambda r, k: r.pop(k)")(results, PythonObject(request_id))
    )
    return Optional[String](val^)


def _try_handle_response_frame(body_text: String) raises -> Bool:
    """Store a JSON-RPC response frame as a sampling result.

    Response frames carry an id but no method; they arrive on the POST
    endpoint when a client answers a server-initiated request such as
    ``sampling/createMessage``.  The result is deposited into
    ``sampling_results[id]`` for :func:`mcp_poll_sampling_result`.
    """
    var parsed: Value
    try:
        parsed = loads(body_text)
    except:
        return False
    if not parsed.is_object():
        return False
    var has_method = True
    try:
        _ = parsed["method"]
    except:
        has_method = False
    if has_method:
        return False
    var has_id = False
    var rid: Int = 0
    try:
        var idv = parsed["id"]
        if idv.is_int():
            rid = Int(idv.int_value())
            has_id = True
    except:
        pass
    if not has_id:
        return False
    var result_json = "{}"
    var is_error = False
    try:
        var rv = parsed["result"]
        result_json = dumps(rv)
    except:
        is_error = True
    if is_error:
        try:
            var ev = parsed["error"]
            result_json = '{"error":' + dumps(ev) + "}"
        except:
            pass
    var store = _mcp_store()
    var results = Python.evaluate("lambda d: d.setdefault('sampling_results', {})")(store)
    Python.evaluate(
        "lambda r, k, v: r.__setitem__(k, v)"
    )(results, PythonObject(rid), PythonObject(result_json))
    return True


# ══════════════════════════════════════════════════════════════════════════════
# JSON-RPC dispatch
# ══════════════════════════════════════════════════════════════════════════════


def _dispatch_json_rpc(req: NovaRequest) raises -> Response:
    """Parse JSON-RPC body and dispatch to the appropriate handler."""

    var body_text = req.body_text()
    if body_text == "":
        var err = JsonRpcErrorResponse.internal_error(0)
        return nova_json(err.to_json(), 400)

    # A JSON-RPC response frame (e.g. a client's answer to a server-initiated
    # ``sampling/createMessage`` request) has an id but no method.  Route it
    # before request parsing, which requires a method.
    if _try_handle_response_frame(body_text):
        return nova_json("", status=202)

    var maybe_req = JsonRpcRequest.parse(body_text)
    if not maybe_req:
        var err = JsonRpcErrorResponse.new(-1, -32700, "Parse error")
        return nova_json(err.to_json(), 400)

    var rpc_req = maybe_req.take()

    # Handle notification (no id)
    if not rpc_req.has_id:
        try:
            _handle_notification(rpc_req.method)
        except:
            pass
        return nova_json("", status=202)

    var rid = rpc_req.id

    # Route to method handler
    try:
        var result = _dispatch_method(rpc_req.method, rpc_req)
        var resp = JsonRpcResponse.new(rid, result)
        return nova_json(resp.to_json(), 200)
    except e:
        var err = JsonRpcErrorResponse.internal_error(rid)
        return nova_json(err.to_json(), 500)


# ══════════════════════════════════════════════════════════════════════════════
# Method router
# ══════════════════════════════════════════════════════════════════════════════


def _dispatch_method(method: String, rpc_req: JsonRpcRequest) raises -> Value:
    """Route to the appropriate MCP method handler."""
    if method == MCP_INITIALIZE:
        return _handle_initialize()
    if method == MCP_TOOLS_LIST:
        return _handle_tools_list()
    if method == MCP_TOOLS_CALL:
        return _handle_tools_call(rpc_req)
    if method == MCP_RESOURCES_LIST:
        return _handle_resources_list()
    if method == MCP_RESOURCES_READ:
        return _handle_resources_read(rpc_req)
    if method == MCP_PROMPTS_LIST:
        return _handle_prompts_list()
    if method == MCP_PROMPTS_GET:
        return _handle_prompts_get(rpc_req)
    if method == MCP_PING:
        return _new_object()

    raise Error("Unknown method: " + method)


def _handle_notification(method: String) raises:
    """Handle JSON-RPC notifications."""
    if method == MCP_INITIALIZED:
        pass


# ── initialize ──────────────────────────────────────────────────────────

def _handle_initialize() raises -> Value:
    var result = _new_object()
    result.set("protocolVersion", Value(MCP_PROTO_VERSION))

    var info_dict = mcp_get_server_info()
    var srv_info = _new_object()
    srv_info.set("name", Value(String(Python.evaluate("lambda d: d['name']")(info_dict))))
    srv_info.set("version", Value(String(Python.evaluate("lambda d: d['version']")(info_dict))))
    result.set("serverInfo", srv_info)

    # Capabilities
    var caps = _new_object()
    var has_tools = String(Python.evaluate("lambda d: d['has_tools']")(info_dict))
    if has_tools == "True":
        caps.set("tools", _new_object())
    var has_resources = String(Python.evaluate("lambda d: d['has_resources']")(info_dict))
    if has_resources == "True":
        caps.set("resources", _new_object())
    var has_prompts = String(Python.evaluate("lambda d: d['has_prompts']")(info_dict))
    if has_prompts == "True":
        caps.set("prompts", _new_object())
    var has_logging = String(
        Python.evaluate("lambda d: d.get('has_logging', 'False')")(info_dict)
    )
    if has_logging == "True":
        caps.set("logging", _new_object())
    var has_sampling = String(
        Python.evaluate("lambda d: d.get('has_sampling', 'False')")(info_dict)
    )
    if has_sampling == "True":
        caps.set("sampling", _new_object())
    result.set("capabilities", caps)

    return result^


# ── tools/list ───────────────────────────────────────────────────────────

def _handle_tools_list() raises -> Value:
    var tools_json = mcp_get_tools_json()
    var result = _new_object()
    result.set("tools", loads(tools_json))
    return result^


# ── tools/call ────────────────────────────────────────────────────────────

def _handle_tools_call(rpc_req: JsonRpcRequest) raises -> Value:
    """Handle tools/call by dispatching to registered Python handler.

    Uses Python's json module to parse arguments to avoid Mojo Value
    copy issues with non-ImplicitlyCopyable types.  Handler exceptions
    and timeouts surface as MCP ``isError: true`` tool results instead of
    a JSON-RPC error, per the MCP spec.
    """
    if not rpc_req.has_params:
        raise Error("Missing params for tools/call")

    # Function-scope import keeps nova.mcp decoupled from nova.agent at
    # module load (agent imports mcp.client) — resolved only on dispatch.
    from nova.agent.tool import run_agent_tool

    var params = rpc_req.params()
    var tool_name = params["name"].string_value()

    # Extract args JSON and let Python parse it into a dict
    var args_json: String = "{}"
    try:
        var args_val = params["arguments"]
        args_json = dumps(args_val)
    except:
        pass

    var py_json = Python.import_module("json")
    var args_py = Python.evaluate(
        "lambda mod, s: mod.loads(s)"
    )(py_json, PythonObject(args_json))

    # Agent-backed tool (Agent-as-MCP-tool)?  Run the wrapped agent
    # in-process instead of dispatching to a Python handler.  The agent
    # is rebuilt per call from its config snapshot (see nova.agent.tool).
    var agent_conf = mcp_get_agent_tool(tool_name)
    var is_agent = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is not None)")(agent_conf))
    )
    if is_agent != 0:
        var reply = run_agent_tool(agent_conf, args_py)
        var agent_result = _new_object()
        var agent_block = _new_object()
        agent_block.set("type", Value("text"))
        agent_block.set("text", Value(reply))
        var agent_content = _new_array()
        agent_content.append(agent_block)
        agent_result.set("content", agent_content^)
        return agent_result^

    var handler = mcp_get_handler(tool_name)
    var result_py: PythonObject = Python.evaluate("lambda: None")()
    var error_text: String = ""
    try:
        result_py = _invoke_handler(handler, args_py, mcp_get_timeout_ms())
    except e:
        error_text = String(e)

    var call_result = _new_object()
    if error_text != "":
        var err_block = _new_object()
        err_block.set("type", Value("text"))
        err_block.set("text", Value(error_text))
        var err_content = _new_array()
        err_content.append(err_block)
        call_result.set("content", err_content^)
        call_result.set("isError", Value(True))
    else:
        call_result.set("content", _py_to_array(result_py))
    return call_result^


# ── resources/list ────────────────────────────────────────────────────────

def _handle_resources_list() raises -> Value:
    var resources_json = mcp_get_resources_json()
    var result = _new_object()
    result.set("resources", loads(resources_json))
    return result^


# ── resources/read ────────────────────────────────────────────────────────

def _handle_resources_read(rpc_req: JsonRpcRequest) raises -> Value:
    """Handle resources/read — dispatch to the handler registered for
    the requested uri.  The handler returns a list of resource contents.
    """
    if not rpc_req.has_params:
        raise Error("Missing params for resources/read")

    var params = rpc_req.params()
    var uri = params["uri"].string_value()
    var handler_name = mcp_lookup_resolve(uri)
    if handler_name == "":
        handler_name = uri
    var handler = mcp_get_handler(handler_name)

    var result_py = _invoke_handler(handler, _value_to_py(params), mcp_get_timeout_ms())
    var result = _new_object()
    result.set("contents", _py_to_array(result_py))
    return result^


# ── prompts/list ──────────────────────────────────────────────────────────

def _handle_prompts_list() raises -> Value:
    var prompts_json = mcp_get_prompts_json()
    var result = _new_object()
    result.set("prompts", loads(prompts_json))
    return result^


# ── prompts/get ───────────────────────────────────────────────────────────

def _handle_prompts_get(rpc_req: JsonRpcRequest) raises -> Value:
    """Handle prompts/get — dispatch to the handler registered for the
    requested prompt name.  The handler returns a list of prompt messages.
    """
    if not rpc_req.has_params:
        raise Error("Missing params for prompts/get")

    var params = rpc_req.params()
    var name = params["name"].string_value()
    var handler_name = mcp_get_lookup(name)
    if handler_name == "":
        handler_name = name
    var handler = mcp_get_handler(handler_name)

    var result_py = _invoke_handler(handler, _value_to_py(params), mcp_get_timeout_ms())
    var result = _new_object()
    result.set("messages", _py_to_array(result_py))
    return result^


# ── handler invocation helpers ────────────────────────────────────────────

def _invoke_handler(handler: PythonObject, args: PythonObject, timeout_ms: Int) raises -> PythonObject:
    """Invoke a Python MCP handler, optionally bounding execution time.

    With ``timeout_ms > 0`` the call runs in a one-shot thread-pool
    future; if it does not complete in time, raises ``Error`` with a
    "timed out" message.  The still-running thread is left to finish
    (Python has no safe cooperative cancellation).
    """
    if timeout_ms <= 0:
        return Python.evaluate("lambda h, a: h(a)")(handler, args)

    var py_cf = Python.import_module("concurrent.futures")
    var executor = Python.evaluate("lambda m: m.ThreadPoolExecutor(1)")(py_cf)
    var future = Python.evaluate("lambda ex, h, a: ex.submit(h, a)")(executor, handler, args)
    Python.evaluate(
        "lambda cf, f, ms: cf.wait([f], timeout=ms / 1000.0)"
    )(py_cf, future, PythonObject(timeout_ms))
    var done = Int(py=Python.evaluate("lambda f: int(f.done())")(future))
    var discard = Python.evaluate("lambda ex: ex.shutdown(wait=False)")(executor)
    _ = discard
    if done == 0:
        raise Error("tool timed out after " + String(timeout_ms) + "ms")
    return Python.evaluate("lambda f: f.result()")(future)


def _py_to_array(py_value: PythonObject) raises -> Value:
    """Convert a Python handler result to a JSON array Value.

    Lists pass through; any other value (dict/string/number) is wrapped
    as a single-element array so ``content`` / ``contents`` / ``messages``
    always hold an array.
    """
    var json_str = String(Python.evaluate("lambda r: __import__('json').dumps(r)")(py_value))
    var val = loads(json_str)
    if val.is_array():
        return val^
    var arr = _new_array()
    arr.append(val.copy())
    return arr^


def _value_to_py(v: Value) raises -> PythonObject:
    """Convert a Mojo JSON Value into a Python object (via JSON)."""
    var py_json = Python.import_module("json")
    return Python.evaluate("lambda mod, s: mod.loads(s)")(py_json, PythonObject(dumps(v)))
