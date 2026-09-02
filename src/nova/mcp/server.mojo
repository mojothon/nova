"""MCP Server — JSON-RPC dispatcher for Nova.

Thin facade over three one-directional implementation modules (the
former 928-line monolith, split to keep the dependency graph acyclic):

- :mod:`nova.mcp.registration` — ``McpServer`` builder and
  ``mcp_init_server`` serialization (tool/resource/prompt registration).
- :mod:`nova.mcp.session` — SSE subscriber pool, server→client
  notifications and server-initiated LLM sampling (session management).
- :mod:`nova.mcp.dispatch` — POST gateway, rate limiting, OAuth bridge
  and the JSON-RPC method router (initialize / tools / resources /
  prompts).

``mcp_mount`` (the extension seam) lives here; all other public symbols
are re-exported so ``from nova.mcp.server import ...`` keeps working.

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

from nova.app import Nova

from nova.mcp.registration import (
    McpServer,
    mcp_init_server,
)
from nova.mcp.session import (
    mcp_handler_get,
    McpEventSource,
    _mcp_subscribers,
    _try_handle_response_frame,
    mcp_notify,
    mcp_request_sampling,
    mcp_poll_sampling_result,
)
from nova.mcp.dispatch import (
    mcp_handler,
    mcp_set_rate_limit,
    mcp_rate_limit_reset,
)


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
