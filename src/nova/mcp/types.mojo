"""MCP (Model Context Protocol) type definitions.

Implements JSON-RPC 2.0 message types and MCP-specific protocol types
for the Streamable HTTP transport (2025 spec).

All structs use ``Movable`` + ``Copyable`` (no ``ImplicitlyCopyable``)
because that trait generates synthesized ``__init__`` that conflict with
user-defined keyword constructors in Mojo 1.0b2.  Field assignments use
``.copy()`` explicitly.
"""

from std.collections import List, Dict, Optional
from std.ffi import external_call
from std.memory import Pointer, stack_allocation
from std.python import Python, PythonObject

from nova.py_capi import py_dict_contains
from json.value import Value
from json.prelude import loads, dumps


# ══════════════════════════════════════════════════════════════════════════════
# JSON-RPC 2.0 Types
# ══════════════════════════════════════════════════════════════════════════════


struct JsonRpcRequest(Movable):
    """Parsed JSON-RPC 2.0 request."""

    var jsonrpc: String
    var method: String
    var has_id: Bool
    var id: Int
    var has_params: Bool
    var params_json: String
    var raw_json: String

    def __init__(
        out self,
        jsonrpc: String = "2.0",
        method: String = "",
        has_id: Bool = False,
        id: Int = 0,
        has_params: Bool = False,
        params_json: String = "{}",
        raw_json: String = "",
    ):
        self.jsonrpc = jsonrpc
        self.method = method
        self.has_id = has_id
        self.id = id
        self.has_params = has_params
        self.params_json = params_json
        self.raw_json = raw_json

    @staticmethod
    def parse(json_str: String) raises -> Optional[JsonRpcRequest]:
        try:
            var val = loads(json_str)
            return JsonRpcRequest._from_value(val, json_str)
        except e:
            return Optional[JsonRpcRequest]()

    @staticmethod
    def _from_value(val: Value, raw: String) raises -> Optional[JsonRpcRequest]:
        if not val.is_object():
            return Optional[JsonRpcRequest]()

        var method: String
        try:
            method = val["method"].string_value()
        except:
            return Optional[JsonRpcRequest]()

        var jsonrpc = "2.0"
        try:
            jsonrpc = val["jsonrpc"].string_value()
        except:
            pass

        var has_id = False
        var id: Int = 0
        try:
            var id_val = val["id"]
            if not id_val.is_null() and id_val.is_int():
                id = Int(id_val.int_value())
                has_id = True
        except:
            pass

        var has_params = False
        var params_json: String = "{}"
        try:
            var pval = val["params"]
            if not pval.is_null():
                params_json = dumps(pval)
                has_params = True
        except:
            pass

        var req = JsonRpcRequest(
            jsonrpc=jsonrpc,
            method=method,
            has_id=has_id,
            id=id,
            has_params=has_params,
            params_json=params_json,
            raw_json=raw,
        )
        return Optional(req^)

    def params(self) raises -> Value:
        if self.has_params:
            return loads(self.params_json)
        return _new_object()


struct JsonRpcResponse(Movable):
    """JSON-RPC 2.0 successful response.

    Uses pre-serialized JSON for ``result`` to keep ``__init__``
    ``raises``-free.  Always create via ``new()`` factory.
    """

    var jsonrpc: String
    var id: Int
    var result_json: String

    def __init__(out self):
        self.jsonrpc = ""
        self.id = 0
        self.result_json = "{}"

    @staticmethod
    def new(id: Int, result: Value) raises -> JsonRpcResponse:
        var resp = JsonRpcResponse()
        resp.jsonrpc = "2.0"
        resp.id = id
        resp.result_json = dumps(result)
        return resp^

    def to_json(self) raises -> String:
        var obj = _new_object()
        obj.set("jsonrpc", Value(self.jsonrpc))
        obj.set("id", Value(self.id))
        obj.set("result", loads(self.result_json))
        return dumps(obj)


struct JsonRpcErrorResponse(Movable):
    """JSON-RPC 2.0 error response."""

    var jsonrpc: String
    var id: Int
    var code: Int
    var message: String

    def __init__(
        out self,
        jsonrpc: String = "2.0",
        id: Int = 0,
        code: Int = 0,
        message: String = "",
    ):
        self.jsonrpc = jsonrpc
        self.id = id
        self.code = code
        self.message = message

    def to_json(self) raises -> String:
        var obj = _new_object()
        obj.set("jsonrpc", Value(self.jsonrpc))
        obj.set("id", Value(self.id))
        var err = _new_object()
        err.set("code", Value(self.code))
        err.set("message", Value(self.message))
        obj.set("error", err)
        return dumps(obj)

    @staticmethod
    def new(id: Int, code: Int, message: String) raises -> JsonRpcErrorResponse:
        return JsonRpcErrorResponse(jsonrpc="2.0", id=id, code=code, message=message)

    @staticmethod
    def method_not_found(id: Int) raises -> JsonRpcErrorResponse:
        return JsonRpcErrorResponse.new(id, -32601, "Method not found")

    @staticmethod
    def invalid_params(id: Int) raises -> JsonRpcErrorResponse:
        return JsonRpcErrorResponse.new(id, -32602, "Invalid params")

    @staticmethod
    def internal_error(id: Int) raises -> JsonRpcErrorResponse:
        return JsonRpcErrorResponse.new(id, -32603, "Internal error")


# ══════════════════════════════════════════════════════════════════════════════
# MCP Protocol Constants (compile-time)
# ══════════════════════════════════════════════════════════════════════════════


# ── Shared defaults ──────────────────────────────────────────────────────

comptime MCP_DEFAULT_TIMEOUT_MS = 10_000
"""Default per-RPC timeout for outbound MCP traffic (ms)."""


comptime MCP_PROTO_VERSION = "2024-11-05"
comptime MCP_INITIALIZE = "initialize"
comptime MCP_INITIALIZED = "notifications/initialized"
comptime MCP_TOOLS_LIST = "tools/list"
comptime MCP_TOOLS_CALL = "tools/call"
comptime MCP_RESOURCES_LIST = "resources/list"
comptime MCP_RESOURCES_READ = "resources/read"
comptime MCP_RESOURCES_TEMPLATES_LIST = "resources/templates/list"
comptime MCP_PROMPTS_LIST = "prompts/list"
comptime MCP_PROMPTS_GET = "prompts/get"
comptime MCP_PING = "ping"
comptime MCP_SAMPLING_CREATE_MESSAGE = "sampling/createMessage"


# ══════════════════════════════════════════════════════════════════════════════
# MCP Server Configuration
# ══════════════════════════════════════════════════════════════════════════════


struct McpServerInfo(Movable, Copyable):
    """Metadata about this MCP server."""
    var name: String
    var version: String

    def __init__(out self, name: String = "Nova MCP Server", version: String = "1.0.0"):
        self.name = name
        self.version = version

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("name", Value(self.name))
        v.set("version", Value(self.version))
        return v^


struct McpServerCapabilities(Movable, Copyable):
    """Capabilities declared by this MCP server."""
    var has_tools: Bool
    var has_resources: Bool
    var has_prompts: Bool
    var has_logging: Bool
    var has_sampling: Bool

    def __init__(
        out self,
        tools: Bool = False,
        resources: Bool = False,
        prompts: Bool = False,
        logging: Bool = False,
        sampling: Bool = False,
    ):
        self.has_tools = tools
        self.has_resources = resources
        self.has_prompts = prompts
        self.has_logging = logging
        self.has_sampling = sampling

    def to_value(self) raises -> Value:
        var caps = _new_object()
        if self.has_tools:
            caps.set("tools", _new_object())
        if self.has_resources:
            caps.set("resources", _new_object())
        if self.has_prompts:
            caps.set("prompts", _new_object())
        if self.has_logging:
            caps.set("logging", _new_object())
        if self.has_sampling:
            caps.set("sampling", _new_object())
        return caps^


# ══════════════════════════════════════════════════════════════════════════════
# MCP Tool Definition  (Copyable for List/Dict storage)
# ══════════════════════════════════════════════════════════════════════════════


struct ToolInputProperty(Movable, Copyable):
    """A single property in a tool's input schema."""
    var name: String
    var type_name: String
    var description: String
    var required: Bool

    def __init__(
        out self,
        name: String = "",
        type_name: String = "string",
        description: String = "",
        required: Bool = False,
    ):
        self.name = name
        self.type_name = type_name
        self.description = description
        self.required = required

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("type", Value(self.type_name))
        if self.description != "":
            v.set("description", Value(self.description))
        return v^


struct ToolInputSchema(Movable, Copyable):
    """JSON Schema for a tool's input parameters."""
    var properties: Dict[String, ToolInputProperty]
    var required_fields: List[String]
    var _prop_keys: List[String]  # Track key order for iteration

    def __init__(out self):
        self.properties = Dict[String, ToolInputProperty]()
        self.required_fields = List[String]()
        self._prop_keys = List[String]()

    def add_property(mut self, prop: ToolInputProperty):
        if prop.required:
            self.required_fields.append(prop.name)
        self._prop_keys.append(prop.name)
        self.properties[prop.name] = prop.copy()

    def to_value(self) raises -> Value:
        var schema = _new_object()
        schema.set("type", Value("object"))
        var props = _new_object()

        for i in range(len(self._prop_keys)):
            var k = self._prop_keys[i]
            props.set(k, self.properties[k].to_value())

        schema.set("properties", props)
        if len(self.required_fields) > 0:
            var req_arr = _new_array()
            for i in range(len(self.required_fields)):
                req_arr.append(Value(self.required_fields[i]))
            schema.set("required", req_arr)
        return schema^


struct JsonSchema(Movable, Copyable):
    """A generic JSON Schema document kept as raw JSON text.

    MCP ``outputSchema`` (and client-discovered ``inputSchema``) are
    arbitrary JSON Schema documents — nested objects, arrays, bare
    scalars — that :class:`ToolInputSchema` (a server-side *builder* for
    flat input objects) cannot represent.  Keeping the raw text lets
    validation (``json.schema.validate``) and forwarding stay byte-exact.
    An empty document means "no schema declared" — validation is skipped.
    """
    var raw: String

    def __init__(out self, raw: String = ""):
        self.raw = raw

    def is_empty(self) -> Bool:
        return self.raw.byte_length() == 0

    def to_value(self) raises -> Value:
        if self.is_empty():
            return _new_object()
        return loads(self.raw)


struct McpTool(Movable, Copyable):
    """Registered MCP tool definition.

    Handler is a Python callable stored in ``sys._nova_mcp``,
    looked up by ``handler_name`` at call time.  ``output_schema`` is an
    optional JSON Schema the tool's result must satisfy; when set, agent
    callers validate tool output against it before feeding it back.
    """
    var name: String
    var description: String
    var input_schema: ToolInputSchema
    var output_schema: JsonSchema
    var handler_name: String

    def __init__(
        out self,
        name: String = "",
        description: String = "",
        input_schema: ToolInputSchema = ToolInputSchema(),
        output_schema: JsonSchema = JsonSchema(),
        handler_name: String = "",
    ):
        self.name = name
        self.description = description
        self.input_schema = input_schema.copy()
        self.output_schema = output_schema.copy()
        self.handler_name = handler_name

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("name", Value(self.name))
        v.set("description", Value(self.description))
        v.set("inputSchema", self.input_schema.to_value())
        if not self.output_schema.is_empty():
            v.set("outputSchema", self.output_schema.to_value())
        return v^


# ══════════════════════════════════════════════════════════════════════════════
# MCP Resource / Prompt Definitions
# ══════════════════════════════════════════════════════════════════════════════


struct McpResource(Movable, Copyable):
    """Registered MCP resource definition."""
    var uri: String
    var name: String
    var description: String
    var mime_type: String
    var handler_name: String

    def __init__(
        out self,
        uri: String = "",
        name: String = "",
        description: String = "",
        mime_type: String = "text/plain",
        handler_name: String = "",
    ):
        self.uri = uri
        self.name = name
        self.description = description
        self.mime_type = mime_type
        self.handler_name = handler_name

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("uri", Value(self.uri))
        v.set("name", Value(self.name))
        if self.description != "":
            v.set("description", Value(self.description))
        if self.mime_type != "":
            v.set("mimeType", Value(self.mime_type))
        return v^


struct McpResourceTemplate(Movable, Copyable):
    """Registered MCP URI template (RFC 6570 level-1 style).

    Surfaces through ``resources/templates/list`` so clients can
    discover parameterised resources without probing URIs.
    """
    var uri_template: String
    var name: String
    var description: String
    var mime_type: String

    def __init__(
        out self,
        uri_template: String = "",
        name: String = "",
        description: String = "",
        mime_type: String = "text/plain",
    ):
        self.uri_template = uri_template
        self.name = name
        self.description = description
        self.mime_type = mime_type

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("uriTemplate", Value(self.uri_template))
        v.set("name", Value(self.name))
        if self.description != "":
            v.set("description", Value(self.description))
        if self.mime_type != "":
            v.set("mimeType", Value(self.mime_type))
        return v^

struct McpPrompt(Movable, Copyable):
    """Registered MCP prompt template."""
    var name: String
    var description: String
    var arguments: List[ToolInputProperty]
    var handler_name: String

    def __init__(
        out self,
        name: String = "",
        description: String = "",
        arguments: List[ToolInputProperty] = List[ToolInputProperty](),
        handler_name: String = "",
    ):
        self.name = name
        self.description = description
        self.arguments = arguments.copy()
        self.handler_name = handler_name

    def to_value(self) raises -> Value:
        var v = _new_object()
        v.set("name", Value(self.name))
        if self.description != "":
            v.set("description", Value(self.description))
        if len(self.arguments) > 0:
            var args = _new_array()
            for i in range(len(self.arguments)):
                args.append(self.arguments[i].to_value())
            v.set("arguments", args)
        return v^


# ══════════════════════════════════════════════════════════════════════════════
# Utility: Build JSON Values
# ══════════════════════════════════════════════════════════════════════════════


def _new_object() raises -> Value:
    return loads("{}")


def _new_array() raises -> Value:
    return loads("[]")


def build_text_content(text: String) raises -> Value:
    var block = _new_object()
    block.set("type", Value("text"))
    block.set("text", Value(text))
    return block^


def build_tool_result(content_blocks: Value, is_error: Bool = False) raises -> Value:
    var result = _new_object()
    result.set("content", content_blocks)
    if is_error:
        result.set("isError", Value(True))
    return result^


def try_get_string(val: Value, key: String) raises -> Optional[String]:
    try:
        var v = val[key]
        if v.is_string():
            return Optional[String](v.string_value())
    except:
        pass
    return Optional[String]()


def try_get_int(val: Value, key: String) raises -> Optional[Int]:
    try:
        var v = val[key]
        if v.is_int():
            return Optional[Int](Int(v.int_value()))
    except:
        pass
    return Optional[Int]()


def try_get_value(val: Value, key: String) raises -> Optional[Value]:
    try:
        var v = val[key]
        return Optional[Value](v^)
    except:
        pass
    return Optional[Value]()


# ══════════════════════════════════════════════════════════════════════════════
# Python-backed MCP state store
# ──────────────────────────────────────────────────────────────────────────────
# Every accessor below used to compile a lambda per call — 33 of them in
# this module.  They now use bound dict methods for the plain gets and the
# C entry points below for the rest: ``PyObject_HasAttrString`` for the
# store probe, ``PyDict_Contains`` for the "is it registered?" tests, and
# ``PyDict_Next`` for the template-resource prefix walk.  Nothing here
# compiles source any more, which is where most of a ``tools/call`` round
# trip used to go (229 µs -> 12 µs once this file and mcp/dispatch.mojo
# were both converted).
# ══════════════════════════════════════════════════════════════════════════════


def _zero_slot(slot: Pointer[UInt8, MutUntrackedOrigin]):
    """Zero an 8-byte C out-parameter slot in place."""
    for i in range(8):
        slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native value back out of a C out-parameter slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _py_hasattr(o: PythonObject, name: String) raises -> Int32:
    """``hasattr(o, name)`` — one C call, no source compile."""
    var attr = name
    return external_call["PyObject_HasAttrString", Int32](
        o, attr.as_c_string_span()
    )


def _py_setattr(o: PythonObject, name: String, value: PythonObject) raises -> Int32:
    """``setattr(o, name, value)`` — one C call."""
    var attr = name
    return external_call["PyObject_SetAttrString", Int32](
        o, attr.as_c_string_span(), value
    )


def _dict_next(
    d: PythonObject,
    pos: Pointer[UInt8, MutUntrackedOrigin],
    key: Pointer[UInt8, MutUntrackedOrigin],
    value: Pointer[UInt8, MutUntrackedOrigin],
) -> Int32:
    """One ``PyDict_Next`` step; borrowed key/value land in the slots."""
    return external_call["PyDict_Next", Int32](
        d,
        pos.unsafe_bitcast[NoneType](),
        key.unsafe_bitcast[NoneType](),
        value.unsafe_bitcast[NoneType](),
    )


def _utf8_to_string(ptr: UInt64, n: Int) raises -> String:
    """Copy *n* UTF-8 bytes at *ptr* into a ``String``.

    The byte range is copied verbatim, never ``chr(byte)``, so multibyte
    runs are not re-encoded.
    """
    if ptr == 0 or n <= 0:
        return String("")
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    return String(unsafe_from_utf8=Span[UInt8](unsafe_ptr=p, length=n))


def _mcp_store() raises -> PythonObject:
    """Get or create the MCP state store in sys._nova_mcp."""
    var sys = Python.import_module("sys")
    # setdefault on the module dict, not hasattr-then-setattr: two
    # threads initializing concurrently could otherwise orphan one
    # store (and every handler registered into it) entirely.
    return sys.__dict__.setdefault("_nova_mcp", Python.dict())


def mcp_set_tools(tools_json: String) raises:
    var store = _mcp_store()
    store[PythonObject("tools")] = PythonObject(tools_json)


def mcp_get_tools_json() raises -> String:
    var store = _mcp_store()
    return String(store.get(PythonObject("tools"), PythonObject("[]")))


def _bool_str(b: Bool) -> String:
    if b:
        return "True"
    return "False"


def mcp_set_server_info(name: String, version: String, has_tools: Bool,
                        has_resources: Bool, has_prompts: Bool,
                        has_sampling: Bool = False,
                        has_logging: Bool = False) raises:
    var store = _mcp_store()
    var info = Python.dict()
    info[PythonObject("name")] = PythonObject(name)
    info[PythonObject("version")] = PythonObject(version)
    info[PythonObject("has_tools")] = PythonObject(_bool_str(has_tools))
    info[PythonObject("has_resources")] = PythonObject(_bool_str(has_resources))
    info[PythonObject("has_prompts")] = PythonObject(_bool_str(has_prompts))
    info[PythonObject("has_sampling")] = PythonObject(_bool_str(has_sampling))
    info[PythonObject("has_logging")] = PythonObject(_bool_str(has_logging))
    store[PythonObject("server_info")] = info


def mcp_get_server_info() raises -> PythonObject:
    var store = _mcp_store()
    if not py_dict_contains(store, "server_info"):
        return Python.dict()
    return store[PythonObject("server_info")]


def mcp_set_handler(name: String, handler: PythonObject) raises:
    var handlers = _mcp_store().setdefault(
        PythonObject("handlers"), Python.dict()
    )
    handlers[PythonObject(name)] = handler


def mcp_call_handler(name: String, args: PythonObject) raises -> PythonObject:
    var store = _mcp_store()
    var handlers = store.get(PythonObject("handlers"), Python.dict())
    var handler = handlers[PythonObject(name)]
    return handler(args)


def mcp_get_handler(name: String) raises -> PythonObject:
    """Fetch a registered handler by key (raises KeyError if missing)."""
    var store = _mcp_store()
    var handlers = store.get(PythonObject("handlers"), Python.dict())
    return handlers[PythonObject(name)]


# ── Agent-backed tools (Agent-as-MCP-tool) ──────────────────────────────


def mcp_set_agent_tool(name: String, conf: PythonObject) raises:
    """Store an agent snapshot for an agent-backed MCP tool.

    ``nova.agent.tool.register_agent_tool`` copies the wrapped agent's
    connection config here; when a ``tools/call`` names the tool the
    dispatcher rebuilds a fresh :class:`Agent` from the snapshot and runs
    it in-process (the same snapshot-and-rebuild pattern as
    ``nova.agent.http``).
    """
    var tools = _mcp_store().setdefault(
        PythonObject("agent_tools"), Python.dict()
    )
    tools[PythonObject(name)] = conf


def mcp_get_agent_tool(name: String) raises -> PythonObject:
    """Return the agent snapshot for an agent-backed tool, else ``None``."""
    var store = _mcp_store()
    var tools = store.get(PythonObject("agent_tools"), Python.dict())
    return tools.get(PythonObject(name))


def mcp_set_resources(resources_json: String) raises:
    var store = _mcp_store()
    store[PythonObject("resources")] = PythonObject(resources_json)


def mcp_get_resources_json() raises -> String:
    var store = _mcp_store()
    return String(store.get(PythonObject("resources"), PythonObject("[]")))


def mcp_set_prompts(prompts_json: String) raises:
    var store = _mcp_store()
    store[PythonObject("prompts")] = PythonObject(prompts_json)


def mcp_get_prompts_json() raises -> String:
    var store = _mcp_store()
    return String(store.get(PythonObject("prompts"), PythonObject("[]")))


def mcp_set_resource_templates_json(templates_json: String) raises:
    var store = _mcp_store()
    store[PythonObject("resource_templates")] = PythonObject(templates_json)


def mcp_get_resource_templates_json() raises -> String:
    var store = _mcp_store()
    return String(store.get(PythonObject("resource_templates"), PythonObject("[]")))

def mcp_set_timeout_ms(ms: Int) raises:
    var store = _mcp_store()
    store[PythonObject("tool_timeout_ms")] = PythonObject(ms)


def mcp_get_timeout_ms() raises -> Int:
    var store = _mcp_store()
    return Int(py=store.get(PythonObject("tool_timeout_ms"), PythonObject(0)))


def mcp_set_lookup(lookup: PythonObject) raises:
    """Store the uri/name → handler-name mapping (resources + prompts)."""
    var store = _mcp_store()
    store[PythonObject("lookup")] = lookup


def mcp_get_lookup(key: String) raises -> String:
    """Resolve a resource uri or prompt name to its handler name."""
    var store = _mcp_store()
    var mapping = store.get(PythonObject("lookup"), Python.dict())
    return String(mapping.get(PythonObject(key), PythonObject("")))


def mcp_lookup_resolve(uri: String) raises -> String:
    """Resolve *uri* to a handler name, exact match first.

    When no exact key matches, the longest registered key that is a
    prefix of *uri* is used — this is what lets template resources
    (e.g. the built-in ``file://`` provider) serve any ``file:///...``
    read request.  Returns "" when nothing matches.
    """
    var store = _mcp_store()
    var mapping = store.get(PythonObject("lookup"), Python.dict())
    if py_dict_contains(mapping, uri):
        return String(mapping[PythonObject(uri)])
    var best = _lookup_best_key(mapping, uri)
    if not best:
        return String("")
    return String(mapping[PythonObject(best.value())])


def _lookup_best_key(mapping: PythonObject, uri: String) raises -> Optional[String]:
    """Longest key of *mapping* that is a prefix of *uri*.

    The dict is walked in place with ``PyDict_Next``, so no key list is
    built and no Python comprehension is compiled per lookup.  Equal
    lengths resolve to the later-registered key — the old
    ``sorted(..., key=len)[-1]`` was stable, so it kept insertion order
    and took the last one.  Non-text keys are skipped, which is why the
    result is an ``Optional`` rather than ``""``: an empty-string key is
    a legal match.
    """
    var pos = stack_allocation[8, UInt8]()
    var key = stack_allocation[8, UInt8]()
    var value = stack_allocation[8, UInt8]()
    var size = stack_allocation[8, UInt8]()
    _zero_slot(pos)
    var best: String = ""
    var found = False
    while _dict_next(mapping, pos, key, value) != 0:
        _zero_slot(size)
        var ptr = external_call["PyUnicode_AsUTF8AndSize", UInt64](
            _read_u64_slot(key), size.unsafe_bitcast[NoneType]()
        )
        if ptr == 0:
            _ = external_call["PyErr_Clear", NoneType]()
            continue
        var k = _utf8_to_string(ptr, Int(_read_u64_slot(size)))
        if not uri.startswith(k):
            continue
        found = True
        if k.byte_length() >= best.byte_length():
            best = k
    if not found:
        return Optional[String]()
    return Optional[String](best)
