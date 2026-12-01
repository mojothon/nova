"""MCP server registration — builder + one-shot serialization.

``McpServer`` collects tools/resources/prompts; ``mcp_init_server``
serializes the configuration into the Python-backed ``sys._nova_mcp``
store and primes the SSE subscriber pool (``nova.mcp.session``).  The
extension seam (:func:`nova.mcp.server.mcp_mount`) and the JSON-RPC
dispatch (:mod:`nova.mcp.dispatch`) build on this module.
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import dumps

from nova.mcp.types import (
    McpServerInfo, McpServerCapabilities,
    McpTool, McpResource, McpResourceTemplate, McpPrompt,
    _new_array,
    mcp_set_resource_templates_json,
    mcp_set_tools, mcp_set_resources, mcp_set_prompts,
    mcp_set_timeout_ms, mcp_set_lookup,
    mcp_set_server_info, mcp_set_handler,
)
from nova.mcp.session import _mcp_subscribers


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
    var resource_templates: List[McpResourceTemplate]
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
        self.resource_templates = List[McpResourceTemplate]()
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

    def register_resource_template(
        mut self, template: McpResourceTemplate
    ) raises:
        """Register a URI template for ``resources/templates/list``.

        Templates are pure discovery data — no handler is bound;
        ``resources/read`` resolution stays with the concrete
        resources registered for the matching scheme.
        """
        self.capabilities.has_resources = True
        self.resource_templates.append(template.copy())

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

    var templates_arr = _new_array()
    for i in range(len(server.resource_templates)):
        templates_arr.append(server.resource_templates[i].to_value())
    mcp_set_resource_templates_json(dumps(templates_arr))

    # uri/name → handler-name lookup so resources/read and prompts/get
    # can resolve the handler from the request payload.
    var lookup = Python.dict()
    for i in range(len(server.resources)):
        var res = server.resources[i].copy()
        var rname = res.handler_name if res.handler_name != "" else res.uri
        _ = lookup.__setitem__(
            PythonObject(res.uri), value=PythonObject(rname)
        )
    for i in range(len(server.prompts)):
        var pr = server.prompts[i].copy()
        var pname = pr.handler_name if pr.handler_name != "" else pr.name
        _ = lookup.__setitem__(
            PythonObject(pr.name), value=PythonObject(pname)
        )
    mcp_set_lookup(lookup)

    mcp_set_timeout_ms(server.tool_timeout_ms)

    # Ensure the live SSE subscriber pool exists (long-lived connections).
    _ = _mcp_subscribers()
