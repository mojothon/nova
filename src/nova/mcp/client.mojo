"""MCP Client — consume external MCP servers from Nova.

Implements the client side of the Model Context Protocol (2024-11-05)
over the Streamable HTTP transport, using Flare's native ``HttpClient``
(no Python ``urllib`` dependency).  Enables a Nova application to:

- connect to a remote MCP server and negotiate protocol version
- discover the server's tools, resources, and prompts
- call tools with JSON arguments and read resources

This is the building block for the Agent orchestration layer (方向一):
a Nova-hosted agent can pull tools from arbitrary MCP servers and
present them to an LLM for tool-calling.

Quick start::

    var client = McpClient("http://127.0.0.1:8000/mcp")
    client.connect()                      # initialize handshake
    var tools = client.list_tools()       # discover tools
    var out = client.call_tool("greet", '{"name": "World"}')
    client.close()

Every remote call raises ``Error`` on HTTP failure, JSON-RPC error
responses, or transport problems.
"""

from std.collections import List, Dict, Optional
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from flare.http.client import HttpClient
from flare.http.request import Request, Method
from flare.http.headers import HeaderMap

from nova.mcp.types import (
    McpTool,
    McpResource,
    MCP_PROTO_VERSION,
    MCP_INITIALIZE,
    MCP_INITIALIZED,
    MCP_TOOLS_LIST,
    MCP_TOOLS_CALL,
    MCP_RESOURCES_LIST,
    MCP_RESOURCES_READ,
    MCP_PING,
)


# ══════════════════════════════════════════════════════════════════════════════
# Byte helpers
# ══════════════════════════════════════════════════════════════════════════════


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^


def _extract_sse_data(text: String) -> String:
    """If *text* is an SSE event stream, return the last ``data:`` payload.

    MCP servers may answer with ``text/event-stream`` even for plain
    JSON-RPC calls (the spec allows it).  Handles both a pure JSON body
    (returned unchanged) and a ``data: {...}``-style SSE frame.
    """
    if not text.startswith("data:") and not text.startswith("event:"):
        return text
    var lines = text.split("\n")
    var last_data = ""
    for i in range(len(lines)):
        var line = lines[i]
        if line.startswith("data:"):
            var payload = String(line[byte = 5:])
            if payload.startswith(" "):
                payload = String(payload[byte = 1:]).copy()
            last_data = payload
    return last_data^


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


# ══════════════════════════════════════════════════════════════════════════════
# McpClient
# ══════════════════════════════════════════════════════════════════════════════


struct McpClient(Movable, Copyable):
    """A client connection to one remote MCP server.

    Thread/connection model: each RPC opens a fresh one-shot
    ``HttpClient`` (connection: close).  MCP tool calls are low-rate
    operations (an LLM makes at most a handful per turn), so the
    per-call dial cost is negligible and we avoid connection pooling
    state entirely.
    """

    var base_url: String
    var client_name: String
    var client_version: String
    var timeout_ms: Int
    var server_name: String
    var server_version: String
    var has_tools: Bool
    var has_resources: Bool
    var has_prompts: Bool
    var session_id: String
    var connected: Bool
    var next_id: Int

    def __init__(
        out self,
        base_url: String,
        client_name: String = "nova-mcp-client",
        client_version: String = "1.0.0",
        timeout_ms: Int = 10_000,
    ):
        """Create a client bound to *base_url* (e.g. ``http://h:p/mcp``).

        Does not touch the network — call ``connect()`` first.
        """
        self.base_url = base_url
        self.client_name = client_name
        self.client_version = client_version
        self.timeout_ms = timeout_ms
        self.server_name = ""
        self.server_version = ""
        self.has_tools = False
        self.has_resources = False
        self.has_prompts = False
        self.session_id = ""
        self.connected = False
        self.next_id = 0

    # ── handshake ──────────────────────────────────────────────────────────

    def connect(mut self) raises:
        """Perform the MCP ``initialize`` handshake and cache server info.

        On success the client is marked connected and the ``initialized``
        notification is sent.  Idempotent — calling twice re-handshakes.
        """
        var params = (
            '{"protocolVersion":"' + MCP_PROTO_VERSION + '",'
            '"capabilities":{},'
            '"clientInfo":{"name":"' + self.client_name
            + '","version":"' + self.client_version + '"}}'
        )
        var result = self._rpc(MCP_INITIALIZE, params)

        var server_info = result["serverInfo"]
        self.server_name = server_info["name"].string_value()
        self.server_version = server_info["version"].string_value()

        var caps = result["capabilities"]
        self.has_tools = _object_has(caps, "tools")
        self.has_resources = _object_has(caps, "resources")
        self.has_prompts = _object_has(caps, "prompts")

        self.connected = True
        self._notify(MCP_INITIALIZED, "{}")

    def close(mut self):
        """Reset the client to the disconnected state."""
        self.connected = False
        self.session_id = ""
        self.server_name = ""
        self.server_version = ""
        self.has_tools = False
        self.has_resources = False
        self.has_prompts = False

    # ── tool discovery / invocation ────────────────────────────────────────

    def list_tools(mut self) raises -> List[McpTool]:
        """Return the tools advertised by the server (``tools/list``).

        Raises:
            Error: If not connected or the server has no tools capability.
        """
        self._require_connected()
        var result = self._rpc(MCP_TOOLS_LIST, "{}")
        var tools_val = result["tools"]
        var items = tools_val.array_items()
        var tools = List[McpTool]()
        for i in range(len(items)):
            var t = items[i].copy()
            var name = t["name"].string_value()
            var desc = ""
            try:
                desc = t["description"].string_value()
            except:
                pass
            tools.append(McpTool(name=name, description=desc))
        return tools^

    def call_tool(
        mut self,
        name: String,
        arguments_json: String = "{}",
    ) raises -> String:
        """Invoke a server tool (``tools/call``) and return joined text.

        Args:
            name: Tool name as advertised by ``list_tools``.
            arguments_json: JSON object string of tool arguments.

        Returns:
            The concatenation of all ``text`` content blocks from the
            tool result, newline-joined.  Structured (non-text) blocks
            are skipped.
        """
        self._require_connected()
        var params = '{"name":"' + name + '","arguments":' + arguments_json + "}"
        var result = self._rpc(MCP_TOOLS_CALL, params)

        var content = result["content"]
        var blocks = content.array_items()
        var parts = List[String]()
        for i in range(len(blocks)):
            var block = blocks[i].copy()
            var btype = ""
            try:
                btype = block["type"].string_value()
            except:
                pass
            if btype == "text":
                var txt = ""
                try:
                    txt = block["text"].string_value()
                except:
                    pass
                parts.append(txt)
        var out = ""
        for i in range(len(parts)):
            if i > 0:
                out += "\n"
            out += parts[i]
        return out^

    # ── resources ──────────────────────────────────────────────────────────

    def list_resources(mut self) raises -> List[McpResource]:
        """Return the resources advertised by the server."""
        self._require_connected()
        var result = self._rpc(MCP_RESOURCES_LIST, "{}")
        var items = result["resources"].array_items()
        var resources = List[McpResource]()
        for i in range(len(items)):
            var r = items[i].copy()
            var uri = r["uri"].string_value()
            var name = ""
            try:
                name = r["name"].string_value()
            except:
                pass
            var desc = ""
            try:
                desc = r["description"].string_value()
            except:
                pass
            resources.append(McpResource(uri=uri, name=name, description=desc))
        return resources^

    def read_resource(mut self, uri: String) raises -> String:
        """Read a resource by URI (``resources/read``)."""
        self._require_connected()
        var params = '{"uri":"' + uri + '"}'
        var result = self._rpc(MCP_RESOURCES_READ, params)
        var blocks = result["contents"].array_items()
        var out = ""
        for i in range(len(blocks)):
            var block = blocks[i].copy()
            var txt = ""
            try:
                txt = block["text"].string_value()
            except:
                pass
            if i > 0:
                out += "\n"
            out += txt
        return out^

    # ── ping ───────────────────────────────────────────────────────────────

    def ping(mut self) raises -> Bool:
        """Return True if the server answers ``ping`` successfully."""
        self._require_connected()
        _ = self._rpc(MCP_PING, "{}")
        return True

    # ── raw RPC (for the agent orchestration layer) ────────────────────────

    def request(mut self, method: String, params_json: String = "{}") raises -> Value:
        """Send an arbitrary MCP method and return the raw ``result`` Value.

        Advanced escape hatch — lets an agent orchestration layer reach
        MCP methods beyond the built-in helpers (``prompts/list``,
        ``logging/setLevel``, vendor extensions, ...).
        """
        self._require_connected()
        return self._rpc(method, params_json)

    # ── internal RPC machinery ─────────────────────────────────────────────

    def _require_connected(mut self) raises:
        if not self.connected:
            raise Error("McpClient is not connected; call connect() first")

    def _rpc(mut self, method: String, params_json: String) raises -> Value:
        """Send a JSON-RPC request and return the parsed ``result``.

        Raises:
            Error: On HTTP failure or a JSON-RPC error response.
        """
        self.next_id += 1
        var body = (
            '{"jsonrpc":"2.0","id":' + String(self.next_id)
            + ',"method":"' + method + '"'
        )
        if params_json != "":
            body += ',"params":' + params_json
        body += "}"

        var text_out = self._post(body)
        var json_text = _extract_sse_data(text_out)
        var val = loads(json_text)
        if val.is_object() and _object_has(val, "error"):
            var err = val["error"]
            var code = err["code"].int_value()
            var msg = err["message"].string_value()
            raise Error("MCP JSON-RPC error " + String(code) + ": " + msg)
        return val["result"]

    def _notify(mut self, method: String, params_json: String) raises:
        """Send a JSON-RPC notification (no id); response is ignored."""
        var body = '{"jsonrpc":"2.0","method":"' + method + '"'
        if params_json != "":
            body += ',"params":' + params_json
        body += "}"
        _ = self._post(body)

    def _post(mut self, body: String) raises -> String:
        """POST a raw JSON-RPC payload and return the response body.

        Handles the ``MCP-Session-Id`` request/response header pair and
        raises on non-2xx HTTP statuses.
        """
        var req = Request(method=Method.POST, url=self.base_url)
        req.headers.set("Content-Type", "application/json")
        req.headers.set("Accept", "application/json, text/event-stream")
        req.headers.set("MCP-Protocol-Version", MCP_PROTO_VERSION)
        if self.session_id != "":
            req.headers.set("MCP-Session-Id", self.session_id)
        req.body = _str_to_bytes(body)

        var http = HttpClient(timeout_ms=self.timeout_ms)
        var resp = http.send(req^)

        if not resp.ok():
            raise Error(
                "MCP HTTP " + String(resp.status) + ": " + resp.text()
            )

        # The server may issue a session id on any response; remember the
        # first one we see and echo it on subsequent requests.
        if self.session_id == "":
            var sid = resp.headers.get("MCP-Session-Id")
            if sid != "":
                self.session_id = sid
        return resp.text()
