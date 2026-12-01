"""MCP (Model Context Protocol) support for Nova.

Built-in JSON-RPC 2.0 dispatcher with tool registration for the
MCP Streamable HTTP transport (2025 spec).

Quick start::

    from nova.mcp import (
        mcp_init_server, mcp_handler, mcp_handler_get,
        McpServer, McpServerInfo, McpServerCapabilities,
        McpTool, ToolInputSchema, ToolInputProperty,
    )

    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("MyTools", "1.0"), caps)

    # Define handler as a Python function
    var py = Python.import_module("builtins")
    var greet = Python.evaluate(
        "lambda args: [{'type': 'text', 'text': 'Hello, ' + args.get('name', 'World') + '!'}]"
    )

    var schema = ToolInputSchema()
    schema.add_property(ToolInputProperty(
        name="name", type_name="string",
        description="Name to greet", required=True,
    ))

    server.register_tool(
        McpTool(name="greet", description="Greet a user",
                input_schema=schema, handler_name="greet"),
        greet,
    )

    mcp_init_server(server^)
    app.post("/mcp", mcp_handler)
    app.get("/mcp", mcp_handler_get)
"""

from nova.mcp.types import (
    JsonRpcRequest,
    JsonRpcResponse,
    JsonRpcErrorResponse,
    McpServerInfo,
    McpServerCapabilities,
    ToolInputProperty,
    ToolInputSchema,
    JsonSchema,
    McpTool,
    McpResource,
    McpResourceTemplate,
    McpPrompt,
    build_text_content,
    build_tool_result,
    try_get_string,
    try_get_int,
    try_get_value,
    mcp_set_tools,
    mcp_get_tools_json,
    mcp_set_resource_templates_json,
    mcp_get_resource_templates_json,
    mcp_set_server_info,
    mcp_get_server_info,
    mcp_set_handler,
    mcp_call_handler,
)

from nova.mcp.server import (
    McpServer,
    mcp_init_server,
    mcp_handler,
    mcp_handler_get,
    mcp_set_rate_limit,
    mcp_rate_limit_reset,
    mcp_mount,
    mcp_notify,
    mcp_request_sampling,
    mcp_poll_sampling_result,
)

# nova.mcp.oauth is safe to re-export since ``nova.app`` no longer imports
# ``nova.mcp.server`` (MCP mounts via the :func:`mcp_mount` extension seam),
# so pulling it into this package ``__init__`` cannot create a cycle.
from nova.mcp.oauth import (
    mount_oauth,
    mcp_set_oauth_required,
    mcp_set_oauth_authorizer,
    mcp_set_oauth_require_identity,
    mcp_oauth_require_identity,
    mcp_oauth_subject,
    mcp_oauth_scope,
    mcp_oauth_required,
    mcp_oauth_check_auth,
    pkce_pair,
    pkce_challenge,
    pkce_verifier,
    oauth_exchange_code,
)

from nova.mcp.resources import (
    file_resource_handler,
    sqlite_resource_handler,
    http_resource_handler,
    register_builtin_resources,
)

from nova.mcp.client import (
    McpClient,
    McpNotification,
    McpNotificationStream,
)
