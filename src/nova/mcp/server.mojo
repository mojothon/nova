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

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import (
    SseChannel, SseEvent, stream_sse_response,
)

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
    mcp_set_server_info, mcp_get_server_info,
    mcp_set_handler, mcp_get_handler, mcp_call_handler,
    MCP_PROTO_VERSION,
    MCP_INITIALIZE, MCP_INITIALIZED,
    MCP_TOOLS_LIST, MCP_TOOLS_CALL,
    MCP_RESOURCES_LIST, MCP_RESOURCES_READ,
    MCP_PROMPTS_LIST, MCP_PROMPTS_GET,
    MCP_PING,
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


# ══════════════════════════════════════════════════════════════════════════════
# Route handlers
# ══════════════════════════════════════════════════════════════════════════════


def mcp_handler(req: NovaRequest) raises -> Response:
    """MCP POST handler — JSON-RPC dispatch.

    Use with ``app.post("/mcp", mcp_handler)``.
    """
    return _dispatch_json_rpc(req)


def mcp_handler_get(req: NovaRequest) raises -> Response:
    """MCP GET handler — SSE streaming for server→client notifications.

    Use with ``app.get("/mcp", mcp_handler_get)``.
    """
    var sid = req.header("MCP-Session-Id", "")
    if sid == "":
        return nova_json(
            '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Missing MCP-Session-Id header"}}',
            status=400,
        )

    var ch = SseChannel()
    ch.push(SseEvent.message(
        '{"jsonrpc":"2.0","method":"notifications/message","params":{"level":"info","data":"SSE stream connected"}}'
    ))
    ch.close()
    return stream_sse_response(ch^)


# ══════════════════════════════════════════════════════════════════════════════
# JSON-RPC dispatch
# ══════════════════════════════════════════════════════════════════════════════


def _dispatch_json_rpc(req: NovaRequest) raises -> Response:
    """Parse JSON-RPC body and dispatch to the appropriate handler."""

    var body_text = req.body_text()
    if body_text == "":
        var err = JsonRpcErrorResponse.internal_error(0)
        return nova_json(err.to_json(), 400)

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
