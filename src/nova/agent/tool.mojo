"""Agent-as-tool bridge — wrap a Mojo :class:`Agent` as an MCP tool or an
A2A skill with a one-line API.

The wrapped agent runs **in-process** via a config snapshot: the register
helpers copy the agent's connection config into the MCP store (or the A2A
agent's store) and the dispatchers rebuild a fresh :class:`Agent` per call —
the same snapshot-and-rebuild pattern as :mod:`nova.agent.http`.  Because a
Python callable cannot re-enter Mojo, the MCP/A2A dispatchers intercept
agent-backed invocations in Mojo and hand them to :func:`run_agent_tool`.

Quick start (Agent-as-MCP-tool)::

    from nova.agent import Agent
    from nova.agent.tool import register_agent_tool
    from nova.mcp import McpServer, McpServerInfo, McpServerCapabilities
    from nova.mcp import mcp_init_server, mcp_handler

    var server = McpServer(McpServerInfo("Agents", "1.0"), McpServerCapabilities(tools=True))
    var agent = Agent(llm_url="http://127.0.0.1:9000/v1")
    _ = register_agent_tool(mut server, agent^, "research", "Run a research agent")
    mcp_init_server(server^)
    app.post("/mcp", mcp_handler)

Quick start (Agent-as-A2A-skill)::

    from nova.a2a import A2AAgent
    from nova.agent.tool import register_as_a2a_skill

    var a2a = A2AAgent("worker", "http://localhost:8080/a2a")
    var agent = Agent(llm_url="http://127.0.0.1:9000/v1")
    register_as_a2a_skill(mut a2a, agent^, "research", "Run a research agent")
"""

from std.python import Python, PythonObject

from nova.mcp.server import McpServer
from nova.mcp.types import (
    McpTool,
    ToolInputProperty,
    ToolInputSchema,
    mcp_set_agent_tool,
)
from nova.mcp.client import McpClient
from nova.a2a.client import A2AClient
from nova.a2a.types import A2AAgent
from nova.agent.agent import Agent

# ── Python-dict helpers ─────────────────────────────────────────────────


def _is_none(o: PythonObject) raises -> Bool:
    # ``None`` is a singleton: ``id()`` equality, no compile — see the same
    # helper in http_state.mojo for why that matters on this path.
    var b = Python.import_module("builtins")
    return Int(py=Python.int(b.id(o))) == Int(
        py=Python.int(b.id(PythonObject(None)))
    )


def _set(d: PythonObject, key: String, value: PythonObject) raises:
    _ = d.__setitem__(PythonObject(key), value=value)


def _get_str(d: PythonObject, key: String, default: String = "") raises -> String:
    return String(d.get(PythonObject(key), PythonObject(default)))


def _get_int(d: PythonObject, key: String, default: Int = 0) raises -> Int:
    # Keep the original ``int(...)`` coercion: config coming from JSON may
    # hold these as strings, and the old lambda coerced them.
    var b = Python.import_module("builtins")
    var v = b.int(d.get(PythonObject(key), PythonObject(default)))
    return Int(py=Python.int(v))


def _get_bool(d: PythonObject, key: String, default: Bool = False) raises -> Bool:
    """Read a boolean config value, honouring the snapshot's "1"/"0" strings.

    The snapshot stores ``parallel_tools`` as ``"1"``/``"0"`` (see
    :func:`_agent_conf`), and Python's ``bool()`` on a *string* is true
    whenever it is non-empty — ``bool("0")`` is ``True`` — so a plain
    ``bool()`` coercion silently flipped every rebuilt agent's tool
    parallelism on.  Strings read by content; real JSON booleans keep
    the ``bool()`` coercion.
    """
    var b = Python.import_module("builtins")
    var v = d.get(PythonObject(key), PythonObject(default))
    if b.isinstance(v, b.str):
        var s = String(v)
        if s == "1" or s == "true" or s == "True":
            return True
        if s == "0" or s == "false" or s == "False" or s == "":
            return False
        return default
    return Bool(py=Python.int(b.bool(v)))


# ── Snapshot / rebuild ──────────────────────────────────────────────────


def _agent_conf(agent: Agent) raises -> PythonObject:
    """Copy an agent's connection config into a Python snapshot dict."""
    var conf = Python.dict()
    _set(conf, "llm_url", PythonObject(agent.llm_url))
    _set(conf, "api_key", PythonObject(agent.api_key))
    _set(conf, "model", PythonObject(agent.model))
    _set(conf, "system_prompt", PythonObject(agent.system_prompt))
    _set(conf, "max_turns", PythonObject(String(agent.max_turns)))
    _set(conf, "timeout_ms", PythonObject(String(agent.timeout_ms)))
    _set(conf, "backup_llm_url", PythonObject(agent.backup_llm_url))
    _set(conf, "backup_api_key", PythonObject(agent.backup_api_key))
    _set(conf, "llm_vendor", PythonObject(agent.llm_vendor))
    _set(conf, "parallel_tools", PythonObject("1" if agent.parallel_tools else "0"))
    var urls = Python.list()
    for i in range(len(agent.clients)):
        _ = urls.append(PythonObject(agent.clients[i].base_url))
    _set(conf, "mcp_urls", urls)
    var peers = Python.list()
    for i in range(len(agent.peers)):
        var pd = Python.dict()
        _ = pd.__setitem__("name", value=PythonObject(agent.peers[i].name))
        _ = pd.__setitem__(
            "url", value=PythonObject(agent.peers[i].client.base_url)
        )
        _ = pd.__setitem__(
            "description", value=PythonObject(agent.peers[i].description)
        )
        _ = peers.append(pd)
    _set(conf, "peers", peers)
    return conf


def _build_agent(conf: PythonObject) raises -> Agent:
    """Rebuild a fresh :class:`Agent` from a config snapshot."""
    var agent = Agent(
        llm_url=_get_str(conf, "llm_url"),
        api_key=_get_str(conf, "api_key"),
        model=_get_str(conf, "model"),
        system_prompt=_get_str(conf, "system_prompt"),
        max_turns=_get_int(conf, "max_turns", 8),
        timeout_ms=_get_int(conf, "timeout_ms", 30_000),
        backup_llm_url=_get_str(conf, "backup_llm_url"),
        backup_api_key=_get_str(conf, "backup_api_key"),
        llm_vendor=_get_str(conf, "llm_vendor"),
        parallel_tools=_get_bool(conf, "parallel_tools"),
    )
    var urls = conf.get(PythonObject("mcp_urls"), Python.list())
    var n = Int(py=Python.int(urls.__len__()))
    for i in range(n):
        var url = String(urls.__getitem__(PythonObject(i)))
        agent.add_mcp(McpClient(url))
    var peer_list = conf.get(PythonObject("peers"), Python.list())
    var pn = Int(py=Python.int(peer_list.__len__()))
    for i in range(pn):
        var pname = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("name"), PythonObject("")
            )
        )
        var purl = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("url"), PythonObject("")
            )
        )
        var pdesc = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("description"), PythonObject("")
            )
        )
        if pname != "" and purl != "":
            agent.add_peer(pname, A2AClient(purl), pdesc)
    return agent^


# ── Registration APIs ───────────────────────────────────────────────────


def register_agent_tool(
    mut server: McpServer,
    agent: Agent,
    name: String,
    description: String = "",
) raises -> McpTool:
    """Wrap *agent* as an MCP tool on *server* (Agent-as-MCP-tool).

    The agent's connection config is snapshotted; each ``tools/call``
    rebuilds a fresh agent from it and runs ``agent.run(message)`` where
    ``message`` comes from the tool argument ``{"message": ...}``.

    Returns the registered :class:`McpTool` (already present in
    ``tools/list``).
    """
    var conf = _agent_conf(agent)
    mcp_set_agent_tool(name, conf)

    var schema = ToolInputSchema()
    schema.add_property(
        ToolInputProperty(
            name="message",
            type_name="string",
            description="The user message to run the agent with",
            required=True,
        )
    )
    var tool = McpTool(
        name=name,
        description=description,
        input_schema=schema,
        handler_name=name,
    )
    # Never invoked — the dispatcher intercepts agent-backed tools before
    # reaching the Python handler path.  ``partial(next, iter([ph]))``
    # returns *ph* and swallows the call argument as ``next``'s default,
    # so no source string is compiled for a body that never runs.
    var b = Python.import_module("builtins")
    var functools = Python.import_module("functools")
    var block = Python.dict()
    _ = block.__setitem__(PythonObject("type"), value=PythonObject("text"))
    _ = block.__setitem__(PythonObject("text"), value=PythonObject(""))
    var holder = Python.list()
    _ = holder.append(block)
    var dummy = functools.partial(b.next, b.iter(holder))
    server.register_tool(tool, dummy)
    return tool^


def register_as_a2a_skill(
    mut a2a: A2AAgent,
    agent: Agent,
    skill_id: String,
    name: String = "",
    description: String = "",
) raises:
    """Wrap *agent* as an A2A skill on *a2a* (Agent-as-A2A-tool).

    The skill executes ``agent.run(params["message"])`` and returns the
    final answer text.  ``name`` defaults to ``skill_id`` when empty.
    """
    var b = Python.import_module("builtins")
    var functools = Python.import_module("functools")
    var conf = _agent_conf(agent)
    var has = Int(
        py=Python.int(a2a._store.__contains__(PythonObject("agent_skills")))
    )
    if has == 0:
        _set(a2a._store, "agent_skills", Python.dict())
    var skills2 = a2a._store.__getitem__(PythonObject("agent_skills"))
    _ = skills2.__setitem__(PythonObject(skill_id), value=conf)
    var display = name if name != "" else skill_id
    # '' .format(p, t) is always '' — a placeholder skill body that takes
    # any arguments without compiling a source string.
    var dummy = functools.partial(b.str.format, PythonObject(""))
    a2a.add_skill(skill_id, display, dummy, description)


# ── Execution bridge ────────────────────────────────────────────────────


def run_agent_tool(conf: PythonObject, args_py: PythonObject) raises -> String:
    """Run the wrapped agent for an MCP ``tools/call`` or A2A skill call.

    The tool arguments dict may carry ``message`` (MCP convention) or be a
    plain string (A2A skill params); the agent runs to completion and its
    final answer text is returned.
    """
    var b = Python.import_module("builtins")
    var msg_py: PythonObject
    if Int(py=Python.int(b.isinstance(args_py, b.dict))) != 0:
        msg_py = args_py.get(PythonObject("message"), PythonObject(""))
    else:
        msg_py = b.str(args_py)
    var message = String(msg_py)
    var agent = _build_agent(conf)
    var result = agent.run(message)
    return result.content
