"""MCP Client — consume external MCP servers from Nova.

Implements the client side of the Model Context Protocol (2024-11-05)
over the Streamable HTTP transport, using Flare's native ``HttpClient``
(no Python ``urllib`` dependency).  Enables a Nova application to:

- connect to a remote MCP server and negotiate protocol version
- discover the server's tools, resources, and prompts
- call tools with JSON arguments and read resources

This is the building block for the Agent orchestration layer:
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

Architecture debt #4 cleanup: the wire helpers and the SSE notification
subscription moved out of this file into the sibling modules
:mod:`nova.mcp.wire` and :mod:`nova.mcp.sse`.  This module keeps the
``McpClient`` struct and re-exports the SSE types so the public import
surface (``from nova.mcp.client import McpClient, McpNotification,
McpNotificationStream``) is unchanged.
"""

from std.collections import List
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from flare.tcp import TcpStream
from flare.http import HttpDownload

from nova.http.client import HttpClient
from nova.http.request import Request, Method

from nova.mcp.types import (
    McpTool,
    McpResource,
    McpPrompt,
    ToolInputSchema,
    ToolInputProperty,
    JsonSchema,
    MCP_PROTO_VERSION,
    MCP_INITIALIZE,
    MCP_INITIALIZED,
    MCP_TOOLS_LIST,
    MCP_TOOLS_CALL,
    MCP_RESOURCES_LIST,
    MCP_RESOURCES_READ,
    MCP_PROMPTS_LIST,
    MCP_PROMPTS_GET,
    MCP_PING,
    MCP_SAMPLING_CREATE_MESSAGE,
)

from nova.mcp.wire import (
    _str_to_bytes,
    _extract_sse_data,
    _object_has,
    _parse_input_schema,
)

from nova.mcp.sse import (
    _split_base_url,
    McpNotification,
    McpNotificationStream,
)


struct McpClient(Movable, Copyable):
    """A client connection to one remote MCP server.

    Thread/connection model: each RPC opens its own ``HttpClient``.
    With ``use_pool=False`` (default) the client is one-shot
    (``connection: close``) — ideal for low-rate LLM-driven tool calls
    where the per-call dial cost is negligible.  With ``use_pool=True``
    each RPC uses a keep-alive-pooled ``HttpClient`` (flare
    ``with_pool``), which keeps the TCP connection warm for cleartext
    ``http://`` servers across the request lifecycle.

    Note: flare's ``HttpClient`` is Move-only and its ``ClientPool`` is
    single-owner, so a pooled connection cannot currently be *shared*
    across RPCs by one client instance.  The server-side SSE subscriber
    pool (``mcp_notify`` / ``mcp_handler_get``) is the connection pool
    with real cross-session reuse.
    """

    var base_url: String
    var client_name: String
    var client_version: String
    var timeout_ms: Int
    var use_pool: Bool
    var server_name: String
    var server_version: String
    var has_tools: Bool
    var has_resources: Bool
    var has_prompts: Bool
    var session_id: String
    var connected: Bool
    var next_id: Int
    var bearer_token: String

    def __init__(
        out self,
        base_url: String,
        client_name: String = "nova-mcp-client",
        client_version: String = "1.0.0",
        timeout_ms: Int = 10_000,
        use_pool: Bool = False,
    ):
        """Create a client bound to *base_url* (e.g. ``http://h:p/mcp``).

        Args:
            base_url: MCP server endpoint.
            client_name: Client name sent in ``initialize``.
            client_version: Client version sent in ``initialize``.
            timeout_ms: Per-RPC HTTP timeout in milliseconds.
            use_pool: Use a keep-alive-pooled ``HttpClient`` per RPC
                instead of a one-shot connection.

        Does not touch the network — call ``connect()`` first.
        """
        self.base_url = base_url
        self.client_name = client_name
        self.client_version = client_version
        self.timeout_ms = timeout_ms
        self.use_pool = use_pool
        self.server_name = ""
        self.server_version = ""
        self.has_tools = False
        self.has_resources = False
        self.has_prompts = False
        self.session_id = ""
        self.connected = False
        self.next_id = 0
        self.bearer_token = ""

    def with_bearer(mut self, token: String) raises -> McpClient:
        """Attach a ``Bearer`` access token to every RPC (OAuth client).

        Returns ``self`` for chaining (copies — the caller keeps using
        its own instance).
        """
        var copy = McpClient(
            base_url=self.base_url,
            client_name=self.client_name,
            client_version=self.client_version,
            timeout_ms=self.timeout_ms,
            use_pool=self.use_pool,
        )
        copy.server_name = self.server_name
        copy.server_version = self.server_version
        copy.has_tools = self.has_tools
        copy.has_resources = self.has_resources
        copy.has_prompts = self.has_prompts
        copy.session_id = self.session_id
        copy.connected = self.connected
        copy.next_id = self.next_id
        copy.bearer_token = token
        return copy^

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
        """Reset the client to the disconnected state.

        Covenant: idempotent (safe to call any time) and never raises.
        Ownership: this client owns no socket — every RPC opens its own
        ``HttpClient`` (see struct docstring).  ``close()`` only clears
        the session bookkeeping.
        """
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

        Each tool's ``inputSchema`` is best-effort parsed into a flat
        :class:`ToolInputSchema` (non-flat documents degrade to an empty
        schema); the raw ``outputSchema`` (if any) is preserved verbatim
        in ``output_schema`` so callers can validate tool results.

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
            var input_schema = ToolInputSchema()
            var output_schema = JsonSchema()
            try:
                if _object_has(t, "inputSchema"):
                    input_schema = _parse_input_schema(t["inputSchema"])
            except:
                pass
            try:
                if _object_has(t, "outputSchema"):
                    output_schema = JsonSchema(dumps(t["outputSchema"]))
            except:
                pass
            tools.append(McpTool(
                name=name,
                description=desc,
                input_schema=input_schema,
                output_schema=output_schema,
            ))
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

    # ── prompts ────────────────────────────────────────────────────────────

    def list_prompts(mut self) raises -> List[McpPrompt]:
        """Return the prompt templates advertised by the server (``prompts/list``).

        Each prompt's ``arguments`` are parsed into :class:`ToolInputProperty`
        items (name/description); entries without a ``name`` are skipped.
        """
        self._require_connected()
        var result = self._rpc(MCP_PROMPTS_LIST, "{}")
        var items = result["prompts"].array_items()
        var prompts = List[McpPrompt]()
        for i in range(len(items)):
            var p = items[i].copy()
            var name = p["name"].string_value()
            if name == "":
                continue
            var desc = ""
            try:
                desc = p["description"].string_value()
            except:
                pass
            var args = List[ToolInputProperty]()
            try:
                var arg_items = p["arguments"].array_items()
                for j in range(len(arg_items)):
                    var a = arg_items[j].copy()
                    var aname = ""
                    var adesc = ""
                    try:
                        aname = a["name"].string_value()
                    except:
                        pass
                    try:
                        adesc = a["description"].string_value()
                    except:
                        pass
                    args.append(ToolInputProperty(
                        name=aname, type_name="string",
                        description=adesc, required=False,
                    ))
            except:
                pass
            prompts.append(McpPrompt(
                name=name, description=desc, arguments=args,
            ))
        return prompts^

    def get_prompt(mut self, name: String, arguments_json: String = "{}") raises -> String:
        """Render a prompt template and return its messages JSON (``prompts/get``).

        Args:
            name: Prompt name as advertised by ``list_prompts``.
            arguments_json: JSON object string of template arguments.

        Returns:
            The ``messages`` array as a JSON string
            (``[{"role": ..., "content": ...}]``).
        """
        self._require_connected()
        var params = '{"name":"' + name + '","arguments":' + arguments_json + "}"
        var result = self._rpc(MCP_PROMPTS_GET, params)
        return dumps(result["messages"])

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

    # ── SSE notification subscription ──────────────────────────────────────

    def open_notification_stream(
        mut self, recv_timeout_ms: Int = 500
    ) raises -> McpNotificationStream:
        """Open a persistent SSE subscription to the MCP server.

        Uses the ``MCP-Session-Id`` negotiated by ``connect()``, so the
        stream receives server-initiated notifications (``mcp_notify``
        broadcasts) and requests such as ``sampling/createMessage``.
        Consume frames with :meth:`McpNotificationStream.next`; a
        ``None`` return means "no data within the receive window" — the
        stream stays alive and the caller retries.

        Args:
            recv_timeout_ms: Socket receive timeout per ``next()``.
        """
        self._require_connected()
        var parts = _split_base_url(self.base_url)
        var host = String(parts[0])
        var port = UInt16(parts[1])
        var path = String(parts[2])
        var stream = TcpStream.connect(host, port, self.timeout_ms)
        stream.set_recv_timeout(recv_timeout_ms)
        var wire = "GET " + path + " HTTP/1.1\r\n"
        wire += "Host: " + host + ":" + String(Int(port)) + "\r\n"
        wire += "Accept: text/event-stream\r\n"
        wire += "MCP-Protocol-Version: " + MCP_PROTO_VERSION + "\r\n"
        if self.session_id != "":
            wire += "MCP-Session-Id: " + self.session_id + "\r\n"
        if self.bearer_token != "":
            wire += "Authorization: Bearer " + self.bearer_token + "\r\n"
        wire += "Connection: keep-alive\r\n"
        wire += "\r\n"
        stream.write_all(_str_to_bytes(wire))
        var dl = HttpDownload[TcpStream](stream^)
        if dl.status != 200:
            raise Error(
                "MCP SSE subscription rejected: HTTP " + String(dl.status)
            )
        return McpNotificationStream(dl^)

    def reply_to_sampling(mut self, request_id: Int, result_json: String) raises:
        """Answer a server-initiated ``sampling/createMessage`` request.

        The server delivered the request over SSE (see
        :meth:`open_notification_stream`); this POSTs the JSON-RPC
        *response* back to the MCP endpoint so the server can collect it
        via ``mcp_poll_sampling_result``.
        """
        self._require_connected()
        var body = (
            '{"jsonrpc":"2.0","id":' + String(request_id)
            + ',"result":' + result_json + "}"
        )
        _ = self._post(body)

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

    def _new_client(mut self) raises -> HttpClient:
        """Build the per-RPC Flare client.

        ``HttpClient`` is Move-only and ``with_pool`` moves ``self``
        in/out, so the pooled variant is produced here instead of being
        reassigned at the call site.  The pool lives for the lifetime of
        this client — with redirects enabled that is one logical request.
        """
        var http = HttpClient(timeout_ms=self.timeout_ms)
        if self.use_pool:
            return http^.with_pool()
        return http^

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
        if self.bearer_token != "":
            req.headers.set("Authorization", "Bearer " + self.bearer_token)
        req.body = _str_to_bytes(body)

        var http = self._new_client()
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
