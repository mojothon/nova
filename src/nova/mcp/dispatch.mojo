"""MCP JSON-RPC dispatch — gateway, method router and handlers.

The POST handler gates (rate limit / OAuth) then routes JSON-RPC
requests to the initialize / tools / resources / prompts handlers.
Response frames (client answers to server-initiated sampling requests)
are handed to :mod:`nova.mcp.session`.  The OAuth bridge and the
``run_agent_tool`` import stay function-scoped to keep ``nova.mcp``
decoupled at module load.
"""

from std.ffi import external_call
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response

from nova.mcp.types import (
    JsonRpcRequest, JsonRpcResponse, JsonRpcErrorResponse,
    _new_object, _new_array,
    mcp_get_tools_json, mcp_get_resources_json, mcp_get_prompts_json,
    mcp_get_resource_templates_json,
    mcp_get_timeout_ms, mcp_get_lookup, mcp_lookup_resolve,
    mcp_get_agent_tool, mcp_get_server_info, mcp_get_handler,
    _mcp_store,
    MCP_PROTO_VERSION,
    MCP_INITIALIZE, MCP_INITIALIZED,
    MCP_TOOLS_LIST, MCP_TOOLS_CALL,
    MCP_RESOURCES_LIST, MCP_RESOURCES_READ,
    MCP_RESOURCES_TEMPLATES_LIST,
    MCP_PROMPTS_LIST, MCP_PROMPTS_GET,
    MCP_PING,
)
from nova.mcp.session import _try_handle_response_frame, _mcp_issue_session, _mcp_session_status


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
    from nova.mcp.oauth import mcp_oauth_check_auth, mcp_oauth_subject

    var subject = ""
    var required = _mcp_oauth_required()
    if required:
        var auth = req.header("Authorization", "")
        if not mcp_oauth_check_auth(auth):
            return nova_json(
                '{"jsonrpc":"2.0","error":{"code":-32001,"message":"unauthorized"}}',
                status=401,
            )
        subject = mcp_oauth_subject(auth)
    var sid = req.header("MCP-Session-Id", "")
    if sid != "":
        var session_status = _mcp_session_status(sid, subject)
        if session_status != 0:
            return nova_json('{"error":"invalid session"}', status=session_status)
    elif required:
        var rpc = JsonRpcRequest.parse(req.body_text())
        if not rpc:
            return nova_json('{"error":"Missing MCP-Session-Id"}', status=400)
        var parsed = rpc.take()
        if parsed.method != MCP_INITIALIZE or not parsed.has_id:
            return nova_json('{"error":"Missing MCP-Session-Id"}', status=400)
    return _dispatch_json_rpc(req, subject)


# ── Rate limiting (MCP-level token bucket) ──────────────────────────────
#
# The bucket sits directly in front of every MCP request, so its store
# access used to compile a lambda four times per call.  ``dict.get`` and
# subscript assignment are bound methods / builtin calls, and the None
# test is a single C entry point.


def _py_is_none(o: PythonObject) raises -> Int:
    """``o is None`` — one C call."""
    return Int(external_call["Py_IsNone", Int32](o))


def mcp_set_rate_limit(requests_per_minute: Int) raises:
    """Enable a per-process token bucket on :func:`mcp_handler`.

    The bucket holds ``requests_per_minute`` tokens and refills at
    ``rpm / 60`` tokens per second; a drained bucket answers ``429``.
    ``requests_per_minute <= 0`` disables the limiter (the default).
    """
    var store = _mcp_store()
    var cfg = Python.dict()
    cfg["rpm"] = PythonObject(requests_per_minute)
    cfg["tokens"] = PythonObject(requests_per_minute)
    cfg["last"] = PythonObject(0.0)
    store["rate_limit"] = cfg


def mcp_rate_limit_reset() raises:
    """Disable the rate limiter and drop its bucket (tests)."""
    var store = _mcp_store()
    store["rate_limit"] = PythonObject(None)


def _mcp_rate_allowed() raises -> Bool:
    """Token-bucket check — True admits the request, False ⇒ 429."""
    var store = _mcp_store()
    var cfg = store.get(PythonObject("rate_limit"))
    if _py_is_none(cfg) != 0:
        return True
    var rpm = Int(py=cfg["rpm"])
    if rpm <= 0:
        return True
    var now = Float64(py=Python.import_module("time").time())
    var last = Float64(py=cfg["last"])
    var tokens = Float64(py=cfg["tokens"])
    var elapsed = now - last if last > 0.0 else 60.0
    var cap = Float64(rpm)
    var refill = elapsed * (Float64(rpm) / 60.0)
    tokens += refill
    if tokens > cap:
        tokens = cap
    cfg["tokens"] = Python.float(tokens)
    cfg["last"] = Python.float(now)
    if tokens < 1.0:
        return False
    cfg["tokens"] = Python.float(tokens - 1.0)
    return True


# ── OAuth gate (bridge — implementation lives in nova.mcp.oauth) ────────


def _mcp_oauth_required() raises -> Bool:
    from nova.mcp.oauth import mcp_oauth_required

    return mcp_oauth_required()


def _mcp_oauth_check(auth: String) raises -> Bool:
    from nova.mcp.oauth import mcp_oauth_check_auth

    return mcp_oauth_check_auth(auth)


# ══════════════════════════════════════════════════════════════════════════════
# JSON-RPC dispatch
# ══════════════════════════════════════════════════════════════════════════════


def _dispatch_json_rpc(req: NovaRequest, subject: String = "") raises -> Response:
    """Parse JSON-RPC body and dispatch to the appropriate handler."""

    var body_text = req.body_text()
    if body_text == "":
        var err = JsonRpcErrorResponse.internal_error(0)
        return nova_json(err.to_json(), 400)

    # A JSON-RPC response frame (e.g. a client's answer to a server-initiated
    # ``sampling/createMessage`` request) has an id but no method.  Route it
    # before request parsing, which requires a method.
    if _try_handle_response_frame(body_text, req.header("MCP-Session-Id", "")):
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
        var response = nova_json(resp.to_json(), 200)
        if rpc_req.method == MCP_INITIALIZE:
            response.headers.set("MCP-Session-Id", _mcp_issue_session(subject))
        return response^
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
    if method == MCP_RESOURCES_TEMPLATES_LIST:
        return _handle_resource_templates_list()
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
    srv_info.set("name", Value(String(info_dict["name"])))
    srv_info.set("version", Value(String(info_dict["version"])))
    result.set("serverInfo", srv_info)

    # Capabilities
    var caps = _new_object()
    var has_tools = String(info_dict["has_tools"])
    if has_tools == "True":
        caps.set("tools", _new_object())
    var has_resources = String(info_dict["has_resources"])
    if has_resources == "True":
        caps.set("resources", _new_object())
    var has_prompts = String(info_dict["has_prompts"])
    if has_prompts == "True":
        caps.set("prompts", _new_object())
    var has_logging = String(
        info_dict.get(
            PythonObject("has_logging"), PythonObject("False")
        )
    )
    if has_logging == "True":
        caps.set("logging", _new_object())
    var has_sampling = String(
        info_dict.get(
            PythonObject("has_sampling"), PythonObject("False")
        )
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
    var args_py = py_json.loads(PythonObject(args_json))

    # Agent-backed tool (Agent-as-MCP-tool)?  Run the wrapped agent
    # in-process instead of dispatching to a Python handler.  The agent
    # is rebuilt per call from its config snapshot (see nova.agent.tool).
    var agent_conf = mcp_get_agent_tool(tool_name)
    var is_agent = _py_is_none(agent_conf) == 0
    if is_agent:
        var reply = run_agent_tool(agent_conf, args_py)
        var agent_result = _new_object()
        var agent_block = _new_object()
        agent_block.set("type", Value("text"))
        agent_block.set("text", Value(reply))
        var agent_content = _new_array()
        agent_content.append(agent_block)
        agent_result.set("content", agent_content)
        return agent_result^

    var handler = mcp_get_handler(tool_name)
    var result_py: PythonObject = PythonObject(None)
    var error_text: String = ""
    try:
        result_py = _invoke_handler(handler, args_py, mcp_get_timeout_ms())
    except e:
        var detail = String(e)
        # Full text to the server log, generic text to the remote caller:
        # the isError block used to carry internal paths / SQL / stack
        # frames verbatim to whoever could invoke the tool.
        Python.import_module("sys").stderr.write(
            "nova.mcp.dispatch: tool '" + tool_name + "' failed: "
            + detail + "\n"
        )
        if detail.find("timed out") >= 0:
            error_text = "tool '" + tool_name + "' timed out"
        elif mcp_verbose_tool_errors():
            error_text = detail
        else:
            error_text = (
                "tool '" + tool_name
                + "' failed (details in the server log)"
            )

    var call_result = _new_object()
    if error_text != "":
        var err_block = _new_object()
        err_block.set("type", Value("text"))
        err_block.set("text", Value(error_text))
        var err_content = _new_array()
        err_content.append(err_block)
        call_result.set("content", err_content)
        call_result.set("isError", Value(True))
    else:
        call_result.set("content", _py_to_array(result_py))
    return call_result^


def mcp_set_verbose_tool_errors(verbose: Bool) raises:
    """Opt in to echoing a tool handler's exception text to the caller.

    Default is off: a remote MCP client used to receive the handler's
    exception verbatim — internal paths, SQL, stack frames — via the
    ``isError`` result block. With this off the caller gets a generic
    message and the full text goes to the server's stderr. Timeouts are
    always echoed (they are deterministic and carry no internals).
    """
    _ = _mcp_store().__setitem__(
        PythonObject("verbose_tool_errors"), value=PythonObject(verbose)
    )


def mcp_verbose_tool_errors() raises -> Bool:
    var v = _mcp_store().get(PythonObject("verbose_tool_errors"))
    if v == PythonObject(None):
        return False
    return Bool(py=v)


# ── resources/list ────────────────────────────────────────────────────────

def _handle_resources_list() raises -> Value:
    var resources_json = mcp_get_resources_json()
    var result = _new_object()
    result.set("resources", loads(resources_json))
    return result^


def _handle_resource_templates_list() raises -> Value:
    """Handle resources/templates/list — registered URI templates."""
    var templates_json = mcp_get_resource_templates_json()
    var result = _new_object()
    result.set("templates", loads(templates_json))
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
        return handler(args)

    var py_cf = Python.import_module("concurrent.futures")
    var executor = py_cf.ThreadPoolExecutor(1)
    var future = executor.submit(handler, args)
    var watch = Python.list()
    _ = watch.append(future)
    _ = py_cf.wait(watch, timeout=Python.float(Float64(timeout_ms) / 1000.0))
    var done = Int(py=future.done())
    _ = executor.shutdown(wait=PythonObject(False))
    if done == 0:
        raise Error("tool timed out after " + String(timeout_ms) + "ms")
    return future.result()


def _py_to_array(py_value: PythonObject) raises -> Value:
    """Convert a Python handler result to a JSON array Value.

    Lists pass through; any other value (dict/string/number) is wrapped
    as a single-element array so ``content`` / ``contents`` / ``messages``
    always hold an array.
    """
    var json_str = String(Python.import_module("json").dumps(py_value))
    var val = loads(json_str)
    if val.is_array():
        return val^
    var arr = _new_array()
    arr.append(val.copy())
    return arr^


def _value_to_py(v: Value) raises -> PythonObject:
    """Convert a Mojo JSON Value into a Python object (via JSON)."""
    return Python.import_module("json").loads(PythonObject(dumps(v)))
