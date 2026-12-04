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
from std.memory import ArcPointer
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from flare.tcp import TcpStream
from flare.http import HttpDownload, Response

from nova.http.client import (
    ClientConfig, RetryPolicy, Timeout, request, request_pooled,
)
from nova.http.keepalive import KeepAliveConn
from nova.http.request import Method

from nova.mcp.types import (
    MCP_DEFAULT_TIMEOUT_MS,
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


def _count_blob_blocks(blocks: List[Value]) raises -> Int:
    """How many ``resources/read`` content blocks carry no ``text`` field.

    Those are binary payloads (``blob``, base64) that the string return
    cannot represent. Split out so the count is assertable — the drop
    used to be a blank line indistinguishable from an empty resource.
    """
    var dropped = 0
    for i in range(len(blocks)):
        var block = blocks[i].copy()
        var has_text = True
        try:
            var _ = block["text"].string_value()
        except:
            has_text = False
        if not has_text:
            dropped += 1
    return dropped


def _join_resource_text(blocks: List[Value], uri: String) raises -> String:
    """Join ``resources/read`` contents, one line per block, in order.

    Block positions are preserved (binary blocks keep their blank line),
    and any binary blocks are reported on stderr once per read — a silent
    ``blob`` used to read exactly like a resource with empty text.
    """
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
    var dropped = _count_blob_blocks(blocks)
    if dropped > 0:
        Python.import_module("sys").stderr.write(
            "nova.mcp.client: resource '"
            + uri
            + "' returned "
            + String(dropped)
            + " binary block(s); read_resource rendered blank line(s)\n"
        )
    return out^


def _skipped_types(blocks: List[Value]) raises -> List[String]:
    """The ``type`` of every non-text block in a tools/call result.

    Split out of :func:`_join_tool_text` so the "what got dropped" fact
    is a testable value instead of a stderr line nobody asserts on.
    Untyped blocks report ``"?"``.
    """
    var skipped = List[String]()
    for i in range(len(blocks)):
        var block = blocks[i].copy()
        var btype = ""
        try:
            btype = block["type"].string_value()
        except:
            pass
        if btype != "text":
            skipped.append(btype if btype != "" else "?")
    return skipped^


def _join_tool_text(blocks: List[Value], tool_name: String) raises -> String:
    """Join the ``text`` blocks of a ``tools/call`` result, newline-separated.

    Non-text blocks (images, embedded resources) have no place in the
    string return, so they are skipped — but never silently: the skipped
    types are reported on stderr once per call. Before this, a text-only
    consumer saw the text blocks and had no way to learn the payload
    also carried an image (the docstring said "skipped", nothing said
    "how many").
    """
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
    var skipped = _skipped_types(blocks)
    if len(skipped) > 0:
        var kinds = ""
        for i in range(len(skipped)):
            if i > 0:
                kinds += ", "
            kinds += skipped[i]
        Python.import_module("sys").stderr.write(
            "nova.mcp.client: tool '"
            + tool_name
            + "' returned "
            + String(len(skipped))
            + " non-text block(s) ("
            + kinds
            + "); call_tool_text dropped them\n"
        )
    var out = ""
    for i in range(len(parts)):
        if i > 0:
            out += "\n"
        out += parts[i]
    return out^


struct McpClient(Movable, Copyable):
    """A client connection to one remote MCP server.

    Thread/connection model: with ``use_pool=False`` (default) each RPC
    opens its own one-shot request socket (``Connection: close``) —
    ideal for low-rate LLM-driven tool calls where the per-call dial
    cost is negligible.  With ``use_pool=True`` the client owns one
    keep-alive connection (nova's own ``KeepAliveConn``) for its
    lifetime: RPCs reuse a single warm TCP connection to cleartext
    ``http://`` servers.  Copies never share the pool — every copy
    builds its own transport — and one instance is single-threaded, so
    concurrent callers should use separate instances.

    The server-side SSE subscriber pool (``mcp_notify`` /
    ``mcp_handler_get``) is the connection pool with real cross-session
    reuse.
    """

    var base_url: String
    var client_name: String
    var client_version: String
    var timeout_ms: Int
    var use_pool: Bool
    var retry: RetryPolicy
    var server_name: String
    var server_version: String
    var has_tools: Bool
    var has_resources: Bool
    var has_prompts: Bool
    var session_id: String
    var connected: Bool
    var next_id: Int
    var bearer_token: String
    var _pooled: ArcPointer[KeepAliveConn]
    var _pool_ready: Bool
    var _tools_cache: List[McpTool]
    var _tools_cached: Bool

    def __init__(
        out self,
        base_url: String,
        client_name: String = "nova-mcp-client",
        client_version: String = "1.0.0",
        timeout_ms: Int = MCP_DEFAULT_TIMEOUT_MS,
        use_pool: Bool = False,
        retry: RetryPolicy = RetryPolicy(),
    ):
        """Create a client bound to *base_url* (e.g. ``http://h:p/mcp``).

        Args:
            base_url: MCP server endpoint.
            client_name: Client name sent in ``initialize``.
            client_version: Client version sent in ``initialize``.
            timeout_ms: Per-RPC HTTP timeout in milliseconds.
            use_pool: Use one keep-alive connection held for
                the client's lifetime (RPCs reuse a warm connection)
                instead of a one-shot connection per RPC.  The pooled
                transport is allocated lazily on the first RPC.
            retry: Retry policy for the RPC's HTTP exchange.  Defaults to
                ``RetryPolicy()`` — no retries, which is what every
                version before this did.  Note that an RPC **is** a POST,
                so a policy only retries it with
                ``retry_non_idempotent = True``: this client does not flip
                that for you, because ``tools/call`` can have side
                effects and repeating one is the caller's call.

        Does not touch the network — call ``connect()`` first.
        """
        self.base_url = base_url
        self.client_name = client_name
        self.client_version = client_version
        self.timeout_ms = timeout_ms
        self.use_pool = use_pool
        self.retry = retry.copy()
        self.server_name = ""
        self.server_version = ""
        self.has_tools = False
        self.has_resources = False
        self.has_prompts = False
        self.session_id = ""
        self.connected = False
        self.next_id = 0
        self.bearer_token = ""
        self._pooled = ArcPointer[KeepAliveConn](
            KeepAliveConn(self.base_url, self.timeout_ms)
        )
        self._pool_ready = False
        self._tools_cache = List[McpTool]()
        self._tools_cached = False

    def __init__(out self, *, copy: Self):
        """Copy constructor: each copy gets its own HTTP transport.

        The keep-alive pool is *not* shared — copies always start from a
        fresh plain ``HttpClient`` and lazily build their own pooled
        transport on the first RPC (see :meth:`_upgrade_to_pooled`), so
        an agent that copies a client for a sub-run never contends on
        the original's pooled connection.
        """
        self.base_url = copy.base_url
        self.client_name = copy.client_name
        self.client_version = copy.client_version
        self.timeout_ms = copy.timeout_ms
        self.use_pool = copy.use_pool
        self.retry = copy.retry.copy()
        self.server_name = copy.server_name
        self.server_version = copy.server_version
        self.has_tools = copy.has_tools
        self.has_resources = copy.has_resources
        self.has_prompts = copy.has_prompts
        self.session_id = copy.session_id
        self.connected = copy.connected
        self.next_id = copy.next_id
        self.bearer_token = copy.bearer_token
        self._pooled = ArcPointer[KeepAliveConn](
            KeepAliveConn(self.base_url, self.timeout_ms)
        )
        self._pool_ready = False
        # Discovery cache is not shared: a copy is a fresh client with its
        # own transport, so it re-discovers on its first list_tools.
        self._tools_cache = List[McpTool]()
        self._tools_cached = False

    def _upgrade_to_pooled(mut self) raises:
        """Build the transport's keep-alive connection.

        ``TcpStream.connect`` (which opens the socket) is the only
        raising step in transport setup, so it is deferred here — called
        from a raising context on the first pooled RPC — instead of from
        the non-raising constructors.  Since 402 轮 the connection is
        nova's own :class:`KeepAliveConn`: flare 0.4.x's ``with_pool``
        no longer reuses connections, and MCP's RPC count per session
        makes that a real per-RPC handshake cost.
        """
        var conn = KeepAliveConn(self.base_url, self.timeout_ms)
        conn.set_request_header("Content-Type", "application/json")
        conn.set_request_header("Accept", "application/json, text/event-stream")
        conn.set_request_header("MCP-Protocol-Version", MCP_PROTO_VERSION)
        self._pooled = ArcPointer[KeepAliveConn](conn^)
        self._pool_ready = True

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
        # A fresh session may advertise a different tool set.
        self._tools_cache = List[McpTool]()
        self._tools_cached = False
        self._notify(MCP_INITIALIZED, "{}")

    def close(mut self):
        """Reset the client to the disconnected state.

        Covenant: idempotent (safe to call any time) and never raises.
        Ownership: one-shot RPCs (``use_pool=False``) open their own
        ``HttpClient`` per call; a pooled client (``use_pool=True``)
        keeps one warm keep-alive connection for its lifetime, released
        when the client is destroyed (see struct docstring).  ``close()``
        only clears the session bookkeeping.
        """
        self.connected = False
        self.session_id = ""
        self.server_name = ""
        self.server_version = ""
        self.has_tools = False
        self.has_resources = False
        self.has_prompts = False
        self._tools_cache = List[McpTool]()
        self._tools_cached = False

    # ── tool discovery / invocation ────────────────────────────────────────

    def list_tools(mut self) raises -> List[McpTool]:
        """Return the tools advertised by the server (``tools/list``).

        Each tool's ``inputSchema`` is best-effort parsed into a flat
        :class:`ToolInputSchema` (non-flat documents degrade to an empty
        schema); the raw ``outputSchema`` (if any) is preserved verbatim
        in ``output_schema`` so callers can validate tool results.

        Cached for the life of the session: the agent calls this once per
        client per fan-out batch (``engine_tools.mojo``), so without a
        cache every batch opened a live discovery RPC per client before
        doing any work.  Invalidate with :meth:`refresh_tools` after a
        server-side tool change, or implicitly via ``connect`` / ``close``.

        Raises:
            Error: If not connected or the server has no tools capability.
        """
        self._require_connected()
        if self._tools_cached:
            return self._tools_cache.copy()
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
            except e:
                # Empty JsonSchema means "no schema declared → skip
                # validation"; mapping a declared-but-unparsable schema
                # onto that silently turned validation off.
                Python.import_module("sys").stderr.write(
                    "nova.mcp.client: outputSchema parse failed for tool '"
                    + name
                    + "' ("
                    + String(e)
                    + "); validation skipped\n"
                )
            tools.append(McpTool(
                name=name,
                description=desc,
                input_schema=input_schema,
                output_schema=output_schema,
            ))
        self._tools_cache = tools.copy()
        self._tools_cached = True
        return tools^

    def refresh_tools(mut self) raises -> List[McpTool]:
        """Re-query ``tools/list``, bypassing the cache.

        The cache lives as long as the session because the common cost is
        "one discovery RPC per client per batch" and the rare event is a
        server changing its tool set mid-session.  Call this after such a
        change; ``connect`` / ``close`` also drop the cache.
        """
        self._tools_cached = False
        return self.list_tools()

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

        return _join_tool_text(result["content"].array_items(), name)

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
        return _join_resource_text(result["contents"].array_items(), uri)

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

    def _policy(mut self) raises -> ClientConfig:
        """The RPC's outbound policy: url, timeout, retries, headers.

        Rebuilt per RPC because two of the headers *are* session state:
        ``MCP-Session-Id`` is whatever the server last handed back, and
        ``Authorization`` follows :meth:`set_bearer_token`.
        """
        var cfg = ClientConfig(self.base_url)
        cfg.set_timeout(Timeout.of(self.timeout_ms))
        cfg.set_retry(self.retry.copy())
        cfg.set_header("Content-Type", "application/json")
        cfg.set_header("Accept", "application/json, text/event-stream")
        cfg.set_header("MCP-Protocol-Version", MCP_PROTO_VERSION)
        if self.session_id != "":
            cfg.set_header("MCP-Session-Id", self.session_id)
        if self.bearer_token != "":
            cfg.set_header("Authorization", "Bearer " + self.bearer_token)
        return cfg^

    def _post(mut self, body: String) raises -> String:
        """POST a raw JSON-RPC payload and return the response body.

        Goes out through nova's shared outbound policy, on the keep-alive
        pool when ``use_pool`` is set — so an RPC gets the same timeout
        and retry machinery as every other provider without giving up
        connection reuse.  Default policy is no retries, which is what
        every version before this did.
        """
        var cfg = self._policy()
        if self.use_pool:
            if not self._pool_ready:
                self._upgrade_to_pooled()
            # session state rides every request: sync the two headers
            # that change over the client's lifetime onto the connection
            # (flare's HeaderMap cannot be iterated, so the connection
            # keeps its own per-request list)
            self._pooled[].set_request_header("MCP-Session-Id", self.session_id)
            if self.session_id == "":
                self._pooled[].drop_request_header("MCP-Session-Id")
            if self.bearer_token != "":
                self._pooled[].set_request_header(
                    "Authorization", "Bearer " + self.bearer_token
                )
            else:
                self._pooled[].drop_request_header("Authorization")
            return self._finish(
                request_pooled(
                    self._pooled, cfg, Method.POST, self.base_url, body
                )
            )
        return self._finish(
            request(cfg, Method.POST, self.base_url, body)
        )

    def _finish(mut self, resp: Response) raises -> String:
        """Status check and session-id capture, shared by both transports."""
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
