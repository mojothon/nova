"""Unit tests for Nova MCP module.

Validates:
- JsonRpcRequest.parse() — JSON-RPC 2.0 request parsing
- JsonRpcResponse.to_json() — response serialization
- JsonRpcErrorResponse.to_json() — error serialization
- McpServer tool registration and to_value()
- ToolInputSchema to_value() — JSON Schema generation
- mcp_init_server + mcp_handler — integration via TestClient
- resources/list + resources/read dispatch
- prompts/list + prompts/get dispatch
- tools/call handler error → isError result (MCP spec)
- tools/call timeout via McpServer(tool_timeout_ms=...)
"""

from std.collections import List, Dict, Optional
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject
from json.value import Value, Null
from json.prelude import loads, dumps

from nova.http import HeaderMap

from nova.app import Nova
from nova.http.responses import Response
from nova.testing.client import TestClient, body_text, body_json

from nova.llm.types import _object_has
from nova.mcp.dispatch import mcp_set_verbose_tool_errors
from nova.mcp.dispatch import mcp_set_rate_limit, mcp_rate_limit_reset
from nova.mcp.oauth import mcp_set_oauth_required, _oauth_store
from nova.http.request import Request
from nova.core.request import NovaRequest
from flare.net import SocketAddr, IpAddr
from nova.mcp.server import mcp_mount
from nova.mcp.types import (
    JsonRpcRequest,
    JsonRpcResponse,
    JsonRpcErrorResponse,
    McpServerInfo,
    McpServerCapabilities,
    McpTool,
    ToolInputProperty,
    ToolInputSchema,
    McpResource,
    McpResourceTemplate,
    McpPrompt,
    _new_object,
    _new_array,
    build_text_content,
    build_tool_result,
    try_get_string,
    try_get_int,
    try_get_value,
    mcp_set_tools,
    mcp_get_tools_json,
    mcp_set_server_info,
    mcp_get_server_info,
    mcp_set_handler,
    mcp_get_handler,
    mcp_call_handler,
    mcp_set_agent_tool,
    mcp_get_agent_tool,
    mcp_set_resource_templates_json,
    mcp_get_resource_templates_json,
)

from nova.mcp.server import (
    McpServer,
    mcp_init_server,
    mcp_handler,
    mcp_handler_get,
)

from nova.mcp.resources import (
    file_resource_handler,
    sqlite_resource_handler,
    http_resource_handler,
    register_builtin_resources,
)

from nova.mcp.types import (
    _mcp_store,
    mcp_set_lookup,
    mcp_get_lookup,
    mcp_lookup_resolve,
)
from nova.py_capi import py_dict_contains


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert String to List[UInt8] using memcpy."""
    var n = s.byte_length()
    var body_bytes = List[UInt8]()
    if n == 0:
        return body_bytes^
    body_bytes.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=body_bytes.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return body_bytes^


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Test 1: JsonRpcRequest parsing
# ══════════════════════════════════════════════════════════════════════════════


def test_parse_valid_request() raises:
    """Parse a valid JSON-RPC 2.0 request."""
    var json_str = '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
    var maybe_req = JsonRpcRequest.parse(json_str)
    if maybe_req:
        var req = maybe_req.take()
        assert_true(req.jsonrpc == "2.0", "jsonrpc should be 2.0")
        assert_true(req.method == "tools/list", "method should be tools/list")
        assert_true(req.has_id, "should have id")
        assert_true(req.id == 1, "id should be 1")


def test_parse_notification() raises:
    """Parse a JSON-RPC notification (no id field)."""
    var json_str = '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    var maybe_req = JsonRpcRequest.parse(json_str)
    if maybe_req:
        var req = maybe_req.take()
        assert_true(
            req.method == "notifications/initialized",
            "should parse notification",
        )
        assert_true(not req.has_id, "notification should have no id")


def test_parse_invalid_json() raises:
    """Invalid JSON should return None."""
    var maybe_req = JsonRpcRequest.parse("not json at all")
    assert_true(not maybe_req, "invalid JSON should return None")


def test_parse_missing_method() raises:
    """JSON without method field should return None."""
    var json_str = '{"jsonrpc":"2.0","id":1}'
    var maybe_req = JsonRpcRequest.parse(json_str)
    assert_true(not maybe_req, "missing method should return None")


# ══════════════════════════════════════════════════════════════════════════════
# Test 2: JsonRpcResponse serialization
# ══════════════════════════════════════════════════════════════════════════════


def test_response_to_json() raises:
    """JsonRpcResponse.to_json() produces valid JSON-RPC response."""
    var result = _new_object()
    result.set("tools", _new_array())

    var resp = JsonRpcResponse.new(42, result)
    var json_str = resp.to_json()

    var parsed = loads(json_str)
    assert_true(parsed.is_object(), "response should be a JSON object")
    assert_true(
        parsed["jsonrpc"].string_value() == "2.0", "should have jsonrpc 2.0"
    )


def test_error_response_to_json() raises:
    """JsonRpcErrorResponse.to_json() produces valid JSON-RPC error."""
    var err = JsonRpcErrorResponse.method_not_found(99)
    var json_str = err.to_json()

    var parsed = loads(json_str)
    assert_true(parsed.is_object(), "error should be a JSON object")
    assert_true(
        json_str.find("Method not found") != -1,
        "the method-not-found reply carries its message: " + json_str,
    )
    var p_err = JsonRpcErrorResponse.invalid_params(98).to_json()
    assert_true(
        p_err.find("Invalid params") != -1,
        "the invalid-params reply carries its message: " + p_err,
    )
    var i_err = JsonRpcErrorResponse.internal_error(97).to_json()
    assert_true(
        i_err.find("Internal error") != -1,
        "the internal-error reply carries its message: " + i_err,
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 3: Tool registration and to_value()
# ══════════════════════════════════════════════════════════════════════════════


def test_tool_input_schema_to_value() raises:
    """ToolInputSchema generates valid JSON Schema."""
    var schema = ToolInputSchema()
    schema.add_property(
        ToolInputProperty(
            name="name",
            type_name="string",
            description="User name",
            required=True,
        )
    )
    schema.add_property(
        ToolInputProperty(
            name="age",
            type_name="integer",
            description="User age",
            required=False,
        )
    )

    var val = schema.to_value()
    assert_true(val.is_object(), "schema should be an object")
    assert_true(
        val["type"].string_value() == "object", "root type should be object"
    )

    var props = val["properties"]
    assert_true(props.is_object(), "properties should be an object")


def test_optional_field_omission_and_inclusion() raises:
    """Optional description / mimeType serialize only when non-empty.

    Each to_value() keeps the bare != "" guard: a present field
    lands in the payload, an empty one is omitted entirely —
    flipping the guard to == would drop real descriptions and
    stamp empty ones.
    """
    var schema = ToolInputSchema()
    schema.add_property(
        ToolInputProperty(
            name="q",
            type_name="string",
            description="The query",
            required=True,
        )
    )
    var props = schema.to_value()["properties"]
    assert_true(
        props["q"]["description"].string_value() == "The query",
        "a property description is serialized",
    )

    var res = McpResource(
        uri="file:///x",
        name="x",
        description="Doc x",
        mime_type="text/plain",
    )
    var rv = res.to_value()
    assert_true(
        rv["description"].string_value() == "Doc x", "resource description"
    )
    assert_true(
        rv["mimeType"].string_value() == "text/plain", "resource mimeType"
    )

    var bare = McpResource(uri="file:///y", name="y", mime_type="")
    var bv = bare.to_value()
    assert_true(
        _object_has(bv, "description") == False,
        "empty description is omitted",
    )
    assert_true(
        _object_has(bv, "mimeType") == False,
        "explicitly empty mimeType is omitted (the default is text/plain)",
    )

    var tpl = McpResourceTemplate(
        uri_template="file:///{p}",
        name="t",
        description="Tpl d",
        mime_type="application/json",
    )
    var tv = tpl.to_value()
    assert_true(
        tv["description"].string_value() == "Tpl d",
        "template description",
    )
    assert_true(
        tv["mimeType"].string_value() == "application/json",
        "template mimeType",
    )
    var pr = McpPrompt(name="p", description="Prompt d")
    assert_true(
        pr.to_value()["description"].string_value() == "Prompt d",
        "prompt description",
    )


def test_tool_to_value() raises:
    """McpTool.to_value() generates valid MCP tool definition."""
    var schema = ToolInputSchema()
    schema.add_property(
        ToolInputProperty(
            name="query",
            type_name="string",
            description="Search query",
            required=True,
        )
    )

    var tool = McpTool(
        name="search",
        description="Search documents",
        input_schema=schema,
        handler_name="search",
    )

    var val = tool.to_value()
    assert_true(val["name"].string_value() == "search", "name should match")
    assert_true(
        val["description"].string_value() == "Search documents",
        "description should match",
    )


# ══════════════════════════════════════════════════════════════════════════════
def test_empty_collections_are_omitted() raises:
    """Empty required/arguments lists omit their JSON keys.

    A schema with no required properties renders WITHOUT a
    "required" key, and a prompt with no arguments renders WITHOUT
    "arguments" — an empty JSON array would advertise a contract
    that does not exist.
    """
    var schema = ToolInputSchema()
    var val = schema.to_value()
    assert_true(
        dumps(val).find("required") == -1,
        "an empty schema omits the required key: " + dumps(val),
    )

    var prompt = McpPrompt(name="p", description="d", handler_name="h")
    var pv = prompt.to_value()
    assert_true(
        dumps(pv).find("arguments") == -1,
        "a prompt without arguments omits the key: " + dumps(pv),
    )


# Test 4: McpServer registration
# ══════════════════════════════════════════════════════════════════════════════


def test_server_register_tool() raises:
    """Registering a tool enables tools capability."""
    var caps = McpServerCapabilities(tools=False)
    var server = McpServer(McpServerInfo("Test", "1.0"), caps)

    var schema = ToolInputSchema()
    var tool = McpTool(
        name="test",
        description="A test tool",
        input_schema=schema,
        handler_name="test",
    )
    var handler = Python.evaluate(
        "lambda args: [{'type': 'text', 'text': 'hello'}]"
    )
    server.register_tool(tool, handler)

    assert_true(
        server.capabilities.has_tools, "tools capability should be true"
    )
    assert_true(len(server.tools) == 1, "should have 1 tool")

    # Distinct name vs handler_name: the registry MUST key the
    # handler by handler_name. A ``!= \"\"``→``== \"\"`` flip in
    # register_tool stores it under ``name`` instead — dispatch
    # would then look up the wrong key.
    var tool2 = McpTool(
        name="t1", description="d", input_schema=schema, handler_name="impl_1"
    )
    var handler2 = Python.evaluate(
        "lambda args: [{'type': 'text', 'text': 'impl'}]"
    )
    server.register_tool(tool2, handler2)
    var got = mcp_get_handler("impl_1")
    var out = Python.evaluate("lambda h: h({})")(got)
    var text = String(
        py=out.__getitem__(PythonObject(0)).__getitem__(PythonObject("text"))
    )
    assert_true(text == "impl", "handler stored under handler_name")
    assert_true(
        server.tools[len(server.tools) - 1].name == "t1",
        "the tool itself keeps its advertised name",
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 5: Integration — mcp_init_server + mcp_handler via TestClient
# ══════════════════════════════════════════════════════════════════════════════


def test_mcp_integration_initialize() raises:
    """Initialize request returns server info + capabilities."""
    var caps = McpServerCapabilities(tools=True, resources=True, prompts=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_tool(
        McpTool(name="greet", description="Greet a user", handler_name="greet"),
        Python.evaluate(
            "lambda args: [{'type': 'text', 'text': 'Hello, ' +"
            " args.get('name', 'World') + '!'}]"
        ),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var init_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":1,"method":"initialize",'
        '"params":{"protocolVersion":"2024-11-05","capabilities":{},'
        '"clientInfo":{"name":"test","version":"1.0"}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=init_body^, headers=headers^)
    assert_true(resp.status == 200, "initialize should return 200 OK")

    var parsed = body_json(resp)
    var result = parsed["result"]
    assert_true(
        result["protocolVersion"].string_value() == "2024-11-05",
        "protocol version match",
    )
    var caps_result = result["capabilities"]
    assert_true(
        caps_result.is_object() and caps_result["tools"].is_object(),
        "the initialize response advertises the tools capability",
    )
    assert_true(
        caps_result["resources"].is_object(),
        "the initialize response advertises the resources capability",
    )
    assert_true(
        caps_result["prompts"].is_object(),
        "the initialize response advertises the prompts capability",
    )
    # the client sent capabilities:{} — it declares no logging and no
    # sampling, so the response must not advertise them either.  An
    # == -> != flip on the has_* guards would stamp both uninvited.
    assert_true(
        _object_has(caps_result, "logging") == False,
        "no client logging capability -> none advertised",
    )
    assert_true(
        _object_has(caps_result, "sampling") == False,
        "no client sampling capability -> none advertised",
    )


def test_mcp_integration_tools_list() raises:
    """Tools/list returns registered tools."""
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_tool(
        McpTool(name="greet", description="Greet a user", handler_name="greet"),
        Python.evaluate("lambda args: [{'type': 'text', 'text': 'ok'}]"),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var list_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=list_body^, headers=headers^)
    assert_true(resp.status == 200, "tools/list should return 200 OK")

    var parsed = body_json(resp)
    var tools = parsed["result"]["tools"]
    assert_true(tools.is_array(), "tools should be an array")


def test_mcp_integration_tools_call() raises:
    """Tools/call invokes the handler and returns result."""
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_tool(
        McpTool(name="greet", description="Greet a user", handler_name="greet"),
        Python.evaluate(
            "lambda args: [{'type': 'text', 'text': 'Hello, ' +"
            " args.get('name', 'World') + '!'}]"
        ),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var call_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":3,"method":"tools/call",'
        '"params":{"name":"greet","arguments":{"name":"Alice"}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=call_body^, headers=headers^)
    assert_true(resp.status == 200, "tools/call should return 200 OK")

    var parsed = body_json(resp)
    var content = parsed["result"]["content"]
    assert_true(content.is_array(), "content should be an array")

    var first_block = content[Int(0)]
    assert_true(
        first_block["type"].string_value() == "text",
        "content type should be text",
    )
    assert_true(
        first_block["text"].string_value() == "Hello, Alice!",
        "the arguments JSON flows into the handler",
    )


def test_mcp_integration_parse_error() raises:
    """Invalid JSON returns the JSON-RPC parse error, 400."""
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    mcp_init_server(server^)
    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)
    var body = _str_to_bytes('{"jsonrpc":"2.0", broken')
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    headers.set("Content-Type", "application/json")
    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(
        resp.status == 400,
        "broken JSON must be 400, got " + String(resp.status),
    )
    var perr = body_text(resp)
    assert_true(
        perr.find("Parse error") != -1,
        "the parse-error reply names the failure: " + perr,
    )


def _mcp_get_req(var headers: HeaderMap) raises -> NovaRequest:
    var req = Request(
        method=String("GET"),
        url=String("/mcp"),
        body=List[UInt8](),
        version=String("HTTP/1.1"),
        peer=SocketAddr(IpAddr(String("127.0.0.1"), False), UInt16(0)),
        expose_errors=True,
    )
    req.headers = headers^
    return NovaRequest(req, Dict[String, String]())


def test_mcp_integration_get_gates() raises:
    """GET /mcp carries the same auth and session gates as POST."""
    var oauth_cfg = _oauth_store()
    _ = oauth_cfg["tokens"].clear()
    mcp_set_oauth_required(True)
    var no_auth = mcp_handler_get(_mcp_get_req(HeaderMap()))
    assert_true(no_auth.status == 401, "unauthenticated GET must 401")
    var unauth_body = body_text(no_auth)
    assert_true(
        unauth_body.find('"error"') != -1,
        "the unauthorized GET body carries the error member: " + unauth_body,
    )
    mcp_set_oauth_required(False)
    var no_sid = mcp_handler_get(_mcp_get_req(HeaderMap()))
    assert_true(no_sid.status == 400, "GET without MCP-Session-Id must 400")
    var no_sid_body = body_text(no_sid)
    assert_true(
        no_sid_body.find("Missing MCP-Session-Id") != -1,
        "the missing-session reply names the header: " + no_sid_body,
    )


def test_mcp_integration_post_auth_gate() raises:
    """POST /mcp honors the OAuth bearer gate and the issued session id."""
    var oauth2 = _oauth_store()
    _ = oauth2["tokens"].clear()
    mcp_set_oauth_required(True)
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("AuthTest", "0.1"), caps)
    mcp_init_server(server^)
    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var init_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":1,"method":"initialize",'
        '"params":{"protocolVersion":"2024-11-05","capabilities":{},'
        '"clientInfo":{"name":"t","version":"1"}}}'
    )

    var denied = client.post(
        "/mcp", body=init_body.copy(), headers=headers.copy()
    )
    assert_true(denied.status == 401, "a POST without a bearer must 401")
    var denied_body = body_text(denied)
    assert_true(
        denied_body.find('"error"') != -1,
        "the 401 reply carries the error member: " + denied_body,
    )

    var oauth = _oauth_store()
    var tokens = oauth["tokens"]
    var entry = Python.dict()
    entry["subject"] = PythonObject("alice")
    entry["expires_at"] = PythonObject(9999999999.0)
    tokens["alice-token"] = entry
    var authed = HeaderMap()
    authed.set("Content-Type", "application/json")
    authed.set("Authorization", "Bearer alice-token")
    var ok = client.post("/mcp", body=init_body^, headers=authed^)
    assert_true(ok.status == 200, "the valid bearer passes the gate")
    var sid = ok.headers.get("MCP-Session-Id")
    assert_true(
        String(sid).startswith("mcp-session-"),
        "the issued session id carries the mcp-session- prefix: " + String(sid),
    )
    # An unknown session id is rejected with the invalid-session reply.
    var bogus = HeaderMap()
    bogus.set("Content-Type", "application/json")
    bogus.set("Authorization", "Bearer alice-token")
    bogus.set("MCP-Session-Id", "never-issued")
    var bad_sid = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":2,"method":"tools/list"}'),
        headers=bogus^,
    )
    assert_true(
        bad_sid.status == 404,
        "an unknown session id must 404, got " + String(bad_sid.status),
    )
    var bad_body = body_text(bad_sid)
    assert_true(
        bad_body.find('"error"') != -1,
        "the invalid-session reply carries the error member: " + bad_body,
    )

    # Without a session id only initialize passes the gate.
    var bob = Python.dict()
    bob["subject"] = PythonObject("bob")
    bob["expires_at"] = PythonObject(9999999999.0)
    tokens["bob-token"] = bob
    var no_sid_hdr = HeaderMap()
    no_sid_hdr.set("Content-Type", "application/json")
    no_sid_hdr.set("Authorization", "Bearer bob-token")
    var no_sid_reply = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":2,"method":"tools/list"}'),
        headers=no_sid_hdr^,
    )
    assert_true(
        no_sid_reply.status == 400, "a POST without a session id must 400"
    )
    var missing_body = body_text(no_sid_reply)
    assert_true(
        missing_body.find('"error"') != -1,
        "the missing-session reply carries the error member: " + missing_body,
    )
    assert_true(
        missing_body.find("Missing MCP-Session-Id") != -1,
        "the missing-session reply names the header: " + missing_body,
    )
    # A body that fails JSON parsing answers the same missing-session reply.
    var broken_hdr = HeaderMap()
    broken_hdr.set("Content-Type", "application/json")
    broken_hdr.set("Authorization", "Bearer bob-token")
    var broken_reply = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0", broken'),
        headers=broken_hdr^,
    )
    assert_true(
        broken_reply.status == 400,
        "unparsable JSON without a session id must 400",
    )
    var broken_body = body_text(broken_reply)
    assert_true(
        broken_body.find('"error"') != -1,
        "the unparsable-JSON reply carries the error member: " + broken_body,
    )
    mcp_set_oauth_required(False)
    _ = _oauth_store()["tokens"].clear()


def test_mcp_integration_rate_limit() raises:
    """A drained one-token bucket answers the second POST with 429."""
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("RateTest", "0.1"), caps)
    mcp_init_server(server^)
    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var ping = _str_to_bytes('{"jsonrpc":"2.0","id":1,"method":"ping"}')
    mcp_set_rate_limit(1)
    var first = client.post("/mcp", body=ping.copy(), headers=headers.copy())
    var second = client.post("/mcp", body=ping^, headers=headers^)
    mcp_rate_limit_reset()
    assert_true(
        first.status == 200, "the first request within the limit passes"
    )
    assert_true(second.status == 429, "the drained bucket must answer 429")
    var rl_body = body_text(second)
    assert_true(
        rl_body.find("rate limit exceeded") != -1,
        "the 429 reply names the limit: " + rl_body,
    )
    # rpm=0 is the "no limit" sentinel: the <= guard must admit it
    # unconditionally — a < flip would push 0 through the bucket
    # math (cap 0, tokens clamp to 0, every request 429).
    var h2 = HeaderMap()
    h2.set("Content-Type", "application/json")
    mcp_set_rate_limit(0)
    var unlimited = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":2,"method":"ping"}'),
        headers=h2^,
    )
    mcp_rate_limit_reset()
    assert_true(
        unlimited.status == 200,
        "rpm=0 admits requests without limit, got " + String(unlimited.status),
    )


def test_mcp_integration_ping() raises:
    """Ping returns empty object."""
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var ping_body = _str_to_bytes('{"jsonrpc":"2.0","id":4,"method":"ping"}')
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=ping_body^, headers=headers^)
    assert_true(resp.status == 200, "ping should return 200 OK")


def test_mcp_integration_unknown_method() raises:
    """Unknown method returns error."""
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes('{"jsonrpc":"2.0","id":5,"method":"nonexistent"}')
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 500, "unknown method should return error")


# ══════════════════════════════════════════════════════════════════════════════
# Test 7: resources/list + resources/read
# ══════════════════════════════════════════════════════════════════════════════


def _resource_server(handler: PythonObject) raises -> McpServer:
    var caps = McpServerCapabilities(resources=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_resource(
        McpResource(
            uri="file:///readme",
            name="README",
            description="The readme",
            mime_type="text/plain",
            handler_name="readme",
        ),
        handler,
    )
    return server^


def test_mcp_integration_resources_list() raises:
    """Resources/list returns registered resources."""
    var server = _resource_server(
        Python.evaluate(
            "lambda params: [{'uri': 'file:///readme', 'mimeType':"
            " 'text/plain', 'text': 'hello resource'}]"
        )
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":7,"method":"resources/list"}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "resources/list should return 200 OK")

    var parsed = body_json(resp)
    var resources = parsed["result"]["resources"]
    assert_true(resources.is_array(), "resources should be an array")
    assert_true(
        resources[Int(0)]["uri"].string_value() == "file:///readme",
        "uri should match",
    )


def test_mcp_integration_resources_read() raises:
    """Resources/read dispatches to the handler for the requested uri."""
    var server = _resource_server(
        Python.evaluate(
            "lambda params: [{'uri': 'file:///readme', 'mimeType':"
            " 'text/plain', 'text': 'hello resource'}]"
        )
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":8,"method":"resources/read","params":{"uri":"file:///readme"}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "resources/read should return 200 OK")

    var parsed = body_json(resp)
    var contents = parsed["result"]["contents"]
    assert_true(contents.is_array(), "contents should be an array")
    assert_true(
        contents[Int(0)]["text"].string_value() == "hello resource",
        "resource text should match",
    )


def _template_server() raises -> McpServer:
    var caps = McpServerCapabilities(resources=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_resource_template(
        McpResourceTemplate(
            uri_template="file:///{path}",
            name="Project files",
            description="Read files under the project root",
            mime_type="text/plain",
        ),
    )
    return server^


def test_mcp_integration_resource_templates_list() raises:
    """Resources/templates/list returns registered URI templates."""
    mcp_init_server(_template_server())

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":9,"method":"resources/templates/list"}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "templates/list should return 200 OK")

    var parsed = body_json(resp)
    var templates = parsed["result"]["templates"]
    assert_true(templates.is_array(), "templates should be an array")

    assert_true(
        templates[Int(0)]["uriTemplate"].string_value() == "file:///{path}",
        "uriTemplate should match",
    )
    assert_true(
        templates[Int(0)]["name"].string_value() == "Project files",
        "template name should match",
    )


def test_mcp_resource_template_store_roundtrip() raises:
    """Template JSON survives the store roundtrip like resources do."""
    mcp_set_resource_templates_json(
        '[{"uriTemplate":"sqlite:///{table}","name":"Tables"}]'
    )
    var got = mcp_get_resource_templates_json()
    assert_true(
        got.find("uriTemplate") != -1 and got.find("sqlite:///{table}") != -1,
        "template store roundtrip",
    )
    # restore empty so later integration tests see a clean store
    mcp_set_resource_templates_json("[]")


# ══════════════════════════════════════════════════════════════════════════════
# Test 8: prompts/list + prompts/get
# ══════════════════════════════════════════════════════════════════════════════


def _prompt_server(handler: PythonObject) raises -> McpServer:
    var caps = McpServerCapabilities(prompts=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_prompt(
        McpPrompt(
            name="greet",
            description="Greeting prompt",
            handler_name="greet_prompt",
        ),
        handler,
    )
    return server^


def test_mcp_integration_prompts_list() raises:
    """Prompts/list returns registered prompts."""
    var server = _prompt_server(
        Python.evaluate(
            "lambda params: [{'role': 'user', 'content': {'type': 'text',"
            " 'text': 'Hello ' + params.get('name', 'there')}}]"
        )
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes('{"jsonrpc":"2.0","id":9,"method":"prompts/list"}')
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "prompts/list should return 200 OK")

    var parsed = body_json(resp)
    var prompts = parsed["result"]["prompts"]
    assert_true(prompts.is_array(), "prompts should be an array")
    assert_true(
        prompts[Int(0)]["name"].string_value() == "greet",
        "prompt name should match",
    )


def test_mcp_integration_prompts_get() raises:
    """Prompts/get dispatches to the handler and returns messages."""
    var server = _prompt_server(
        Python.evaluate(
            "lambda params: [{'role': 'user', 'content': {'type': 'text',"
            " 'text': 'Hello ' + params.get('arguments', {}).get('name',"
            " 'there')}}]"
        )
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":10,"method":"prompts/get","params":{"name":"greet","arguments":{"name":"Nova"}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "prompts/get should return 200 OK")

    var parsed = body_json(resp)
    var messages = parsed["result"]["messages"]
    assert_true(messages.is_array(), "messages should be an array")
    assert_true(
        messages[Int(0)]["role"].string_value() == "user", "role should be user"
    )
    assert_true(
        messages[Int(0)]["content"]["text"].string_value() == "Hello Nova",
        "prompt text should interpolate arguments",
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 9: tool error → isError + tool timeout
# ══════════════════════════════════════════════════════════════════════════════


def test_mcp_tool_error_is_error() raises:
    """A raising handler surfaces as an isError tool result, not a 500."""
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_tool(
        McpTool(name="boom", description="Raises", handler_name="boom"),
        Python.evaluate("lambda args: 1 / 0"),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"boom","arguments":{}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "tool error should still be 200 OK")

    var parsed = body_json(resp)
    var result = parsed["result"]
    assert_true(result["isError"].bool_value(), "isError should be true")
    var text = result["content"][Int(0)]["text"].string_value()
    # Redacted by default: the exception body (paths, SQL, stack frames)
    # must not reach the remote caller; only the verbose opt-in restores it.
    assert_true(
        text.find("division by zero") == -1,
        "redacted error leaked the exception: " + text,
    )
    assert_true(text.find("failed") >= 0, "generic failure text: " + text)
    # the tool name is interpolated into the redaction message — a
    # dropped interpolation gives every failing tool the same text
    assert_true(
        text.find("tool 'boom' failed (details in the server log)") >= 0,
        "generic text names the tool: " + text,
    )
    mcp_set_verbose_tool_errors(True)
    var body2 = _str_to_bytes(
        '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"boom","arguments":{}}}'
    )
    var headers2 = HeaderMap()
    headers2.set("Content-Type", "application/json")
    var resp2 = client.post("/mcp", body=body2^, headers=headers2^)
    var parsed2 = body_json(resp2)
    var text2 = parsed2["result"]["content"][Int(0)]["text"].string_value()
    assert_true(
        text2.find("division by zero") >= 0,
        "verbose mode should echo the exception: " + text2,
    )
    mcp_set_verbose_tool_errors(False)


def test_mcp_tool_timeout() raises:
    """A slow handler is bounded by tool_timeout_ms and yields isError."""
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(
        server_info=McpServerInfo("TestServer", "0.1"),
        capabilities=caps,
        tool_timeout_ms=100,
    )
    server.register_tool(
        McpTool(name="slow", description="Sleeps", handler_name="slow"),
        Python.evaluate(
            "lambda args: (__import__('time').sleep(1), [{'type': 'text',"
            " 'text': 'slow'}])[1]"
        ),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"slow","arguments":{}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    var resp = client.post("/mcp", body=body^, headers=headers^)
    assert_true(resp.status == 200, "timeout should still be 200 OK")

    var parsed = body_json(resp)
    var result = parsed["result"]
    assert_true(
        result["isError"].bool_value(), "isError should be true on timeout"
    )
    var text = result["content"][Int(0)]["text"].string_value()
    assert_true(
        text.find("timed out") >= 0, "timeout text should mention timed out"
    )


def test_mcp_timeout_message_is_sanitized() raises:
    """A handler exception mentioning "timed out" renders the
    deterministic timeout message — never the raw detail.

    The timeout arm runs BEFORE the verbose arm: even with verbose
    tool errors opted in, a \'timed out...\' detail is stripped to
    \'tool \'x\' timed out\'. Any other content in the exception
    (here, a fake secret) must not leak to the caller.
    """
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    server.register_tool(
        McpTool(
            name="leaky",
            description="Raises a timed-out error",
            handler_name="leaky",
        ),
        Python.evaluate(
            "lambda args: (_ for _ in ()).throw(RuntimeError('timed out:"
            " secret=10.0.0.1'))"
        ),
    )
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)

    var client = TestClient.from_app(app)

    var body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"leaky","arguments":{}}}'
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    mcp_set_verbose_tool_errors(True)
    var resp = client.post("/mcp", body=body^, headers=headers^)
    var parsed = body_json(resp)
    var result = parsed["result"]
    assert_true(result["isError"].bool_value(), "isError should be true")
    var text = result["content"][Int(0)]["text"].string_value()
    assert_true(
        text == "tool 'leaky' timed out",
        "the timeout message is the deterministic one: " + text,
    )
    assert_true(
        text.find("secret") == -1,
        "the raw detail leaked through the timeout arm: " + text,
    )
    mcp_set_verbose_tool_errors(False)


# ══════════════════════════════════════════════════════════════════════════════
# Test 6: Utility helpers
# ══════════════════════════════════════════════════════════════════════════════


def test_build_text_content() raises:
    """Build_text_content creates valid MCP content block."""
    var block = build_text_content("Hello")
    assert_true(block.is_object(), "should be an object")
    assert_true(block["type"].string_value() == "text", "type should be text")
    assert_true(block["text"].string_value() == "Hello", "text should match")


def test_build_tool_result() raises:
    """Build_tool_result wraps content with isError support."""
    var content = _new_array()
    content.append(build_text_content("OK"))

    var result = build_tool_result(content, is_error=False)
    assert_true(result.is_object(), "should be an object")
    assert_true(result["content"].is_array(), "content should be an array")

    var err_result = build_tool_result(content, is_error=True)
    assert_true(err_result["isError"].bool_value(), "isError should be true")


def test_try_get_helpers_and_iserror_gate() raises:
    """The try_get_* type gates, plus the isError omission on success.

    The suite imported ``try_get_string`` / ``try_get_int`` /
    ``try_get_value`` but never CALLED them: neither the type gate
    (an int is not a string, a string is not an int) nor the
    missing-key ``None`` path had a witness.  ``build_tool_result``
    with ``is_error=False`` was only checked for having a content
    array — never for OMITTING the ``isError`` key, so a client reading
    the flag would see a spurious value.
    """
    var obj = _new_object()
    obj.set("name", Value("nova"))
    obj.set("count", Value(7))
    obj.set("inner", _new_object())

    # string gate
    var nm = try_get_string(obj, "name")
    if not nm:
        raise Error("an existing string key must be returned")
    assert_true(nm.value() == "nova", "the string value must round-trip")
    assert_true(not try_get_string(obj, "missing"), "a missing key is None")
    assert_true(not try_get_string(obj, "count"), "an int is not a string")

    # int gate
    var ct = try_get_int(obj, "count")
    if not ct:
        raise Error("an existing int key must be returned")
    assert_true(ct.value() == 7, "the int value must round-trip")
    assert_true(not try_get_int(obj, "missing"), "a missing key is None")
    assert_true(not try_get_int(obj, "name"), "a string is not an int")

    # raw value gate
    var inner = try_get_value(obj, "inner")
    if not inner:
        raise Error("an existing object key must be returned")
    assert_true(inner.value().is_object(), "the raw value must round-trip")
    assert_true(not try_get_value(obj, "missing"), "a missing key is None")

    # isError is OMITTED on success, not written as false
    var content = _new_array()
    content.append(build_text_content("OK"))
    var ok = build_tool_result(content, is_error=False)
    assert_true(
        dumps(ok).find("isError") == -1,
        "isError must be absent on success, got " + dumps(ok),
    )


# ══════════════════════════════════════════════════════════════════════════════
# Test 10: Built-in resource providers (file / sqlite / http)
# ══════════════════════════════════════════════════════════════════════════════


def _write_file(path: String, content: String) raises:
    """Write text content to a file, creating parent dirs."""
    var py_os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda o, p: o.makedirs(o.path.dirname(p), exist_ok=True)"
    )(py_os, PythonObject(path))
    var py_b = Python.import_module("builtins")
    _ = Python.evaluate(
        "lambda b, p, d: (lambda f: (f.write(d), f.close()))(b.open(p, 'w'))"
    )(py_b, PythonObject(path), PythonObject(content))


def _rm_file(path: String) raises:
    """Remove a file if it exists."""
    var py_os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda o, p: (o.path.exists(p) and o.remove(p), None)"
    )(py_os, PythonObject(path))


def _call_py_handler(
    handler: PythonObject, params: PythonObject
) raises -> PythonObject:
    """Invoke a Python MCP handler with a params dict."""
    return Python.evaluate("lambda h, a: h(a)")(handler, params)


def _set_uri(params: PythonObject, uri: String) raises:
    var set_kv = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
    set_kv(params, PythonObject("uri"), PythonObject(uri))


def test_builtin_file_handler() raises:
    """File provider reads a file from the configured root."""
    var f = "/tmp/nova_mcp_file_res.txt"
    _rm_file(f)
    _write_file(f, "hello file resource")

    var handler = file_resource_handler("/tmp")
    var params = Python.dict()
    _set_uri(params, "file:///nova_mcp_file_res.txt")
    var out = _call_py_handler(handler, params)
    var text = String(Python.evaluate("lambda r: r[0]['text']")(out))
    assert_true(text == "hello file resource", "file text should match")

    _rm_file(f)
    print("[OK] test_builtin_file_handler passed")


def test_builtin_file_escape_blocked() raises:
    """File provider rejects URIs that escape the configured root."""
    var handler = file_resource_handler("/tmp")
    var params = Python.dict()
    _set_uri(params, "file:///../../etc/hostname")
    var blocked = True
    try:
        _ = _call_py_handler(handler, params)
        blocked = False
    except:
        pass
    assert_true(blocked, "path escape should be rejected")
    print("[OK] test_builtin_file_escape_blocked passed")


def test_builtin_sqlite_handler() raises:
    """SQLite provider dumps a table as JSON rows."""
    var db = "/tmp/nova_mcp_sqlite_res.db"
    _rm_file(db)
    var py_sqlite = Python.import_module("sqlite3")
    _ = Python.evaluate(
        "lambda m, p: (lambda c: ("
        "c.execute('CREATE TABLE users(id INTEGER, name TEXT)'), "
        "c.execute(\"INSERT INTO users VALUES (1, 'alice')\"), "
        "c.execute('CREATE TABLE user_meta(id INTEGER, k TEXT)'), "
        "c.execute(\"INSERT INTO user_meta VALUES (7, 'beta')\"), "
        "c.commit(), c.close()))(m.connect(p))"
    )(py_sqlite, PythonObject(db))

    var handler = sqlite_resource_handler(db)
    var params = Python.dict()
    _set_uri(params, "sqlite://?table=users")
    var out = _call_py_handler(handler, params)
    var text = String(Python.evaluate("lambda r: r[0]['text']")(out))
    assert_true(text.find("alice") >= 0, "sqlite json should contain alice")
    assert_true(text.find("1") >= 0, "sqlite json should contain the row id")

    # underscore in the table name: the identifier gate must accept it
    _set_uri(params, "sqlite://?table=user_meta")
    var out2 = _call_py_handler(handler, params)
    var text2 = String(Python.evaluate("lambda r: r[0]['text']")(out2))
    assert_true(
        text2.find("beta") >= 0, "underscore table name should pass the gate"
    )

    _rm_file(db)
    print("[OK] test_builtin_sqlite_handler passed")


def test_builtin_http_handler() raises:
    """HTTP provider fetches a local URL body."""
    var root = "/tmp/nova_mcp_http_res"
    var py_os = Python.import_module("os")
    _ = Python.evaluate("lambda o, p: (o.makedirs(p, exist_ok=True), None)")(
        py_os, PythonObject(root)
    )
    _write_file(root + "/hello.txt", "hello from http server")

    var py_http = Python.import_module("http.server")
    var py_th = Python.import_module("threading")
    var py_ft = Python.import_module("functools")
    var hcls = Python.evaluate("lambda m: m.SimpleHTTPRequestHandler")(py_http)
    var bound = Python.evaluate("lambda f, h, d: f.partial(h, directory=d)")(
        py_ft, hcls, PythonObject(root)
    )
    var srv = Python.evaluate(
        "lambda m, h: m.ThreadingHTTPServer(('127.0.0.1', 0), h)"
    )(py_http, bound)
    var port = Int(py=Python.evaluate("lambda s: s.server_address[1]")(srv))
    var thread = Python.evaluate(
        "lambda th, s: th.Thread(target=s.serve_forever, daemon=True)"
    )(py_th, srv)
    _ = Python.evaluate("lambda t: t.start()")(thread)

    var handler = http_resource_handler(timeout_ms=5000)
    var params = Python.dict()
    _set_uri(params, "http://127.0.0.1:" + String(port) + "/hello.txt")
    var out = _call_py_handler(handler, params)
    var text = String(Python.evaluate("lambda r: r[0]['text']")(out))
    assert_true(text == "hello from http server", "http body should match")

    _ = Python.evaluate("lambda s: s.shutdown()")(srv)
    _ = Python.evaluate("lambda s: s.server_close()")(srv)
    var py_shutil = Python.import_module("shutil")
    _ = Python.evaluate("lambda s, p: s.rmtree(p, ignore_errors=True)")(
        py_shutil, PythonObject(root)
    )
    print("[OK] test_builtin_http_handler passed")


def test_mcp_integration_builtin_resources() raises:
    """Register_builtin_resources serves list + prefix-resolved reads."""
    var f = "/tmp/nova_mcp_integration.txt"
    var db = "/tmp/nova_mcp_integration.db"
    _rm_file(f)
    _rm_file(db)
    _write_file(f, "integration file content")
    var py_sqlite = Python.import_module("sqlite3")
    _ = Python.evaluate(
        "lambda m, p: (lambda c: ("
        "c.execute('CREATE TABLE items(id INTEGER, name TEXT)'), "
        "c.execute(\"INSERT INTO items VALUES (1, 'gadget')\"), "
        "c.commit(), c.close()))(m.connect(p))"
    )(py_sqlite, PythonObject(db))

    var caps = McpServerCapabilities(resources=True)
    var server = McpServer(McpServerInfo("TestServer", "0.1"), caps)
    register_builtin_resources(server, file_root="/tmp", sqlite_db=db)
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)

    # resources/list — file://, sqlite://, http://, https://
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var list_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":30,"method":"resources/list"}'
    )
    var resp = client.post("/mcp", body=list_body^, headers=headers^)
    assert_true(resp.status == 200, "list should return 200")
    var parsed = body_json(resp)
    var resources = parsed["result"]["resources"]
    assert_true(resources.is_array(), "resources should be an array")
    assert_true(
        resources.array_count() == 4, "should register 4 builtin resources"
    )

    # resources/read — file:// template resolves by prefix
    var headers2 = HeaderMap()
    headers2.set("Content-Type", "application/json")
    var file_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":31,"method":"resources/read",'
        '"params":{"uri":"file:///nova_mcp_integration.txt"}}'
    )
    var resp2 = client.post("/mcp", body=file_body^, headers=headers2^)
    assert_true(resp2.status == 200, "file read should return 200")
    var parsed2 = body_json(resp2)
    var ftext = parsed2["result"]["contents"][Int(0)]["text"].string_value()
    assert_true(
        ftext == "integration file content", "file content should match"
    )

    # resources/read — sqlite:// template resolves by prefix
    var headers3 = HeaderMap()
    headers3.set("Content-Type", "application/json")
    var sqlite_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":32,"method":"resources/read",'
        '"params":{"uri":"sqlite://?table=items"}}'
    )
    var resp3 = client.post("/mcp", body=sqlite_body^, headers=headers3^)
    assert_true(resp3.status == 200, "sqlite read should return 200")
    var parsed3 = body_json(resp3)
    var stext = parsed3["result"]["contents"][Int(0)]["text"].string_value()
    assert_true(
        stext.find("gadget") >= 0, "sqlite content should contain gadget"
    )

    _rm_file(f)
    _rm_file(db)
    print("[OK] test_mcp_integration_builtin_resources passed")


def test_mcp_lookup_resolve_prefix() raises:
    """Resolve a resource uri: exact key first, else the longest prefix.

    Template resources register their *scheme* — ``file://`` — and serve
    any concrete uri under it, so the fallback has to pick the longest
    matching prefix rather than the first one encountered.  The store is
    process-wide, so the previous mapping is put back afterwards.
    """
    var store = _mcp_store()
    var prev = Python.dict()
    if py_dict_contains(store, "lookup"):
        prev = store[PythonObject("lookup")]

    var mapping = Python.dict()
    mapping[PythonObject("nova://doc")] = PythonObject("h_exact")
    mapping[PythonObject("nova://")] = PythonObject("h_short")
    mapping[PythonObject("nova://doc/deep/")] = PythonObject("h_long")
    mapping[PythonObject("文档://")] = PythonObject("h_utf8")
    mcp_set_lookup(mapping)

    assert_true(
        mcp_lookup_resolve("nova://doc") == "h_exact",
        "exact key should win over a shorter prefix",
    )
    assert_true(
        mcp_lookup_resolve("nova://doc/deep/x") == "h_long",
        "longest matching prefix should win",
    )
    assert_true(
        mcp_lookup_resolve("nova://other") == "h_short",
        "a scheme-only prefix should still resolve",
    )
    assert_true(
        mcp_lookup_resolve("文档://x") == "h_utf8",
        "non-ASCII prefixes should match byte-exactly",
    )
    assert_true(
        mcp_lookup_resolve("other://doc") == "",
        'no matching prefix should return ""',
    )
    assert_true(
        mcp_get_lookup("nova://missing") == "",
        'a missing exact key should return ""',
    )

    store[PythonObject("lookup")] = prev
    print("[OK] test_mcp_lookup_resolve_prefix passed")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_mount_custom_path_both_transports() raises:
    """``mcp_mount`` installs BOTH transports at the caller's path.

    Every integration test wires ``/mcp`` by hand, so the mount seam
    itself — init + POST + GET at a *custom* path — had no witness.  A
    mount that registers only one transport, or that hard-codes the
    legacy ``/mcp`` path, would pass every existing test and break the
    first deployment that mounts MCP anywhere else.
    """
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("MountedServer", "1.0"), caps)
    server.register_tool(
        McpTool(
            name="mounted_tool", description="Mounted", handler_name="mounted"
        ),
        Python.evaluate("lambda args: [{'type': 'text', 'text': 'ok'}]"),
    )
    var app = Nova()
    mcp_mount(app, "/api/mcp", server^)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")

    # 1. The POST transport answers at the custom path, and the server
    #    state was really installed (the mounted tool is listable).
    var init_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":1,"method":"initialize",'
        '"params":{"protocolVersion":"2024-11-05","capabilities":{},'
        '"clientInfo":{"name":"test","version":"1.0"}}}'
    )
    var resp = client.post("/api/mcp", body=init_body^, headers=headers.copy())
    assert_true(resp.status == 200, "initialize at the mounted path is 200")
    assert_true(
        resp.headers.get("MCP-Session-Id") != "",
        "initialize issues a session at the mounted path",
    )

    var list_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
    )
    var resp2 = client.post("/api/mcp", body=list_body^, headers=headers.copy())
    assert_true(resp2.status == 200, "tools/list at the mounted path is 200")
    var body2 = body_text(resp2)
    assert_true(
        body2.find("mounted_tool") >= 0,
        "the mounted server's tools are reachable, got: " + body2,
    )

    # 3. The GET transport answers too: without a session the SSE gate
    #    says exactly "Missing MCP-Session-Id" (the POST handler's
    #    empty-body 400 has a different body, so a swapped handler is
    #    visible in the text, not just the status).
    var r_get = client.get("/api/mcp")
    assert_true(r_get.status == 400, "GET without a session is 400")
    assert_true(
        body_text(r_get).find("Missing MCP-Session-Id") >= 0,
        "the 400 is the SSE gate's, not the POST parse error's",
    )

    # 4. The mount went to the CUSTOM path, not the legacy /mcp.
    var legacy_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":9,"method":"initialize",'
        '"params":{"protocolVersion":"2024-11-05","capabilities":{},'
        '"clientInfo":{"name":"test","version":"1.0"}}}'
    )
    var r_legacy = client.post(
        "/mcp", body=legacy_body^, headers=headers.copy()
    )
    assert_true(
        r_legacy.status == 404, "the legacy /mcp must stay unregistered"
    )


def test_py_dict_contains_edges() raises:
    """The FFI probe answers directly: a dict with the key is True,
    a dict without it is False, and a non-dict answers False --
    the latter must also swallow the C-level error flag so the
    caller's next Python call does not trip over a stale error.
    """
    var d = Python.dict()
    _ = d.__setitem__("k", value=PythonObject(1))
    assert_true(
        py_dict_contains(d, "k") == True, "a dict with the key answers True"
    )
    assert_true(
        py_dict_contains(d, "missing") == False,
        "a dict without the key answers False",
    )
    assert_true(
        py_dict_contains(PythonObject("plain string"), "k") == False,
        "a non-dict answers False",
    )
    # the probe left no stale error behind: a plain dict op still works
    assert_true(
        Int(py=d.__getitem__(PythonObject("k"))) == 1,
        "no stale error flag after the non-dict probe",
    )


def test_mcp_types_store_helpers() raises:
    """The registry store helpers round-trip through the global dict."""
    mcp_set_server_info("StoreTest", "1.0", True, False, False)
    var info = mcp_get_server_info()
    assert_true(
        String(info["name"]) == "StoreTest", "the server info round-trips"
    )
    assert_true(
        String(info["has_tools"]) == "True",
        "a true flag reads back as True: " + String(info["has_tools"]),
    )
    assert_true(
        String(info["has_resources"]) == "False",
        "a false flag reads back as False: " + String(info["has_resources"]),
    )
    # The handler and agent-tool registries round-trip by name.
    var echo_fn = Python.evaluate("lambda args: args")
    mcp_set_handler("echo", echo_fn)
    var out = mcp_call_handler("echo", PythonObject("payload"))
    assert_true(
        String(out) == "payload",
        "the handler registry dispatches by name: " + String(out),
    )

    var conf = Python.dict()
    conf["marker"] = PythonObject("snapshot-value")
    mcp_set_agent_tool("agentTool", conf)
    var got = mcp_get_agent_tool("agentTool")
    assert_true(
        String(got["marker"]) == "snapshot-value",
        "the agent-tool registry returns the snapshot",
    )
    var missing = mcp_get_agent_tool("no-such-tool")
    assert_true(
        Bool(py=missing == Python.evaluate("None")),
        "a missing agent tool reads as None",
    )


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_parse_valid_request")
    tests.append("test_parse_notification")
    tests.append("test_parse_invalid_json")
    tests.append("test_parse_missing_method")
    tests.append("test_response_to_json")
    tests.append("test_error_response_to_json")
    tests.append("test_mcp_types_store_helpers")
    tests.append("test_tool_input_schema_to_value")
    tests.append("test_empty_collections_are_omitted")
    tests.append("test_tool_to_value")
    tests.append("test_optional_field_omission_and_inclusion")
    tests.append("test_server_register_tool")
    tests.append("test_mcp_integration_initialize")
    tests.append("test_mount_custom_path_both_transports")
    tests.append("test_mcp_integration_tools_list")
    tests.append("test_mcp_integration_tools_call")
    tests.append("test_mcp_integration_ping")
    tests.append("test_mcp_integration_unknown_method")
    tests.append("test_mcp_integration_parse_error")
    tests.append("test_mcp_integration_get_gates")
    tests.append("test_mcp_integration_rate_limit")
    tests.append("test_mcp_integration_post_auth_gate")
    tests.append("test_mcp_integration_resources_list")
    tests.append("test_mcp_integration_resources_read")
    tests.append("test_mcp_integration_prompts_list")
    tests.append("test_mcp_integration_prompts_get")
    tests.append("test_mcp_tool_error_is_error")
    tests.append("test_mcp_timeout_message_is_sanitized")
    tests.append("test_mcp_tool_timeout")
    tests.append("test_build_text_content")
    tests.append("test_build_tool_result")
    tests.append("test_try_get_helpers_and_iserror_gate")
    tests.append("test_builtin_file_handler")
    tests.append("test_py_dict_contains_edges")
    tests.append("test_builtin_file_escape_blocked")
    tests.append("test_builtin_sqlite_handler")
    tests.append("test_builtin_http_handler")
    tests.append("test_mcp_integration_builtin_resources")
    tests.append("test_mcp_lookup_resolve_prefix")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_parse_valid_request":
                test_parse_valid_request()
            elif name == "test_parse_notification":
                test_parse_notification()
            elif name == "test_parse_invalid_json":
                test_parse_invalid_json()
            elif name == "test_parse_missing_method":
                test_parse_missing_method()
            elif name == "test_response_to_json":
                test_response_to_json()
            elif name == "test_error_response_to_json":
                test_error_response_to_json()
            elif name == "test_mcp_types_store_helpers":
                test_mcp_types_store_helpers()
            elif name == "test_tool_input_schema_to_value":
                test_tool_input_schema_to_value()
            elif name == "test_empty_collections_are_omitted":
                test_empty_collections_are_omitted()
            elif name == "test_tool_to_value":
                test_tool_to_value()
            elif name == "test_optional_field_omission_and_inclusion":
                test_optional_field_omission_and_inclusion()
            elif name == "test_server_register_tool":
                test_server_register_tool()
            elif name == "test_mcp_integration_initialize":
                test_mcp_integration_initialize()
            elif name == "test_mount_custom_path_both_transports":
                test_mount_custom_path_both_transports()
            elif name == "test_mcp_integration_tools_list":
                test_mcp_integration_tools_list()
            elif name == "test_mcp_integration_tools_call":
                test_mcp_integration_tools_call()
            elif name == "test_mcp_integration_ping":
                test_mcp_integration_ping()
            elif name == "test_mcp_integration_unknown_method":
                test_mcp_integration_unknown_method()
            elif name == "test_mcp_integration_parse_error":
                test_mcp_integration_parse_error()
            elif name == "test_mcp_integration_get_gates":
                test_mcp_integration_get_gates()
            elif name == "test_mcp_integration_rate_limit":
                test_mcp_integration_rate_limit()
            elif name == "test_mcp_integration_post_auth_gate":
                test_mcp_integration_post_auth_gate()
            elif name == "test_mcp_integration_resources_list":
                test_mcp_integration_resources_list()
            elif name == "test_mcp_integration_resources_read":
                test_mcp_integration_resources_read()
            elif name == "test_mcp_integration_resource_templates_list":
                test_mcp_integration_resource_templates_list()
            elif name == "test_mcp_resource_template_store_roundtrip":
                test_mcp_resource_template_store_roundtrip()
            elif name == "test_mcp_integration_prompts_list":
                test_mcp_integration_prompts_list()
            elif name == "test_mcp_integration_prompts_get":
                test_mcp_integration_prompts_get()
            elif name == "test_mcp_tool_error_is_error":
                test_mcp_tool_error_is_error()
            elif name == "test_mcp_timeout_message_is_sanitized":
                test_mcp_timeout_message_is_sanitized()
            elif name == "test_mcp_tool_timeout":
                test_mcp_tool_timeout()
            elif name == "test_build_text_content":
                test_build_text_content()
            elif name == "test_build_tool_result":
                test_build_tool_result()
            elif name == "test_try_get_helpers_and_iserror_gate":
                test_try_get_helpers_and_iserror_gate()
            elif name == "test_builtin_file_handler":
                test_builtin_file_handler()
            elif name == "test_builtin_file_escape_blocked":
                test_builtin_file_escape_blocked()
            elif name == "test_builtin_sqlite_handler":
                test_builtin_sqlite_handler()
            elif name == "test_builtin_http_handler":
                test_builtin_http_handler()
            elif name == "test_mcp_integration_builtin_resources":
                test_mcp_integration_builtin_resources()
            elif name == "test_mcp_lookup_resolve_prefix":
                test_mcp_lookup_resolve_prefix()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
