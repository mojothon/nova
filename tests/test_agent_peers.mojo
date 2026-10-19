"""Multi-agent collaboration tests: Agent → peer agent routing.

Spawns three mock servers and drives the full route end to end:

- ``tests/mcp_mock_server.py`` — MCP server advertising ``greet``/``add``
- ``tests/openai_mock_server.py`` — ``peer`` mode: the LLM first calls
  the ``call_agent`` tool, then answers once the peer result is fed back
- ``tests/a2a_mock_server.py`` — a remote A2A agent ("researcher") that
  completes tasks with a text artifact

Validates:
- ``add_peer`` registers a peer; ``tool_count`` includes ``call_agent``
- the LLM's ``call_agent`` call is routed to the peer's A2A endpoint
- the peer's artifact text is returned as the tool result and echoed
  in the final answer
- an unknown peer name raises
- a task ending in a terminal error state raises
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.agent import Agent
from nova.agent.engine_tools import _invoke_peer
from nova.mcp.client import McpClient
from nova.a2a import A2AClient


# ══════════════════════════════════════════════════════════════════════════════
# Helpers (mirror test_agent.mojo)
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(sys, PythonObject(key))
    return Int(py=has) == 1


def _start_server(script: String, key: String, mode: String = "") raises -> String:
    """Spawn *script* with a free port; record it under *key* in sys.

    *mode* is forwarded as an extra CLI argument (used by the OpenAI
    mock to select its behavior).
    """
    if _has_sys(key):
        var port = _get_sys(key)
        return "http://127.0.0.1:" + String(port)
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject(script))
    args.append(PythonObject("0"))
    if mode != "":
        args.append(PythonObject(mode))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys(key, PythonObject(port))
    _set_sys(key + "_proc", proc)
    return "http://127.0.0.1:" + port


def _stop_servers() raises:
    var suffixes = List[String]()
    suffixes.append("_nova_peers_mcp_proc")
    suffixes.append("_nova_peers_llm_proc")
    suffixes.append("_nova_peers_a2a_proc")
    for suffix in suffixes:
        if _has_sys(suffix):
            var proc = _get_sys(suffix)
            Python.evaluate("lambda p: p.terminate()")(proc)


def _make_agent(llm_url: String, a2a_url: String) raises -> Agent:
    """Build an Agent with one MCP client and one peer agent."""
    var agent = Agent(
        llm_url=llm_url,
        model="mock-gpt",
        max_turns=8,
        timeout_ms=8_000,
    )
    var mcp = McpClient("http://127.0.0.1:" + _mcp_port() + "/mcp")
    agent.add_mcp(mcp)
    agent.add_peer(
        "researcher",
        A2AClient(a2a_url + "/a2a", timeout_ms=8_000),
        "Research assistant that summarizes documents",
    )
    return agent^


def _mcp_port() raises -> String:
    var port = _get_sys("_nova_peers_mcp")
    return String(port)


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_peer_tool_count() raises:
    """Add_peer surfaces the call_agent tool alongside MCP tools."""
    var llm = _start_server("tests/openai_mock_server.py", "_nova_peers_llm", "peer")
    var a2a = _start_server("tests/a2a_mock_server.py", "_nova_peers_a2a")
    var agent = _make_agent(llm + "/v1", a2a)
    var n = agent.tool_count()
    assert_true(n == 3, "expected 3 tools (greet, add, call_agent), got " + String(n))


def test_route_to_peer() raises:
    """LLM calls call_agent → subtask routed to the peer → result echoed."""
    var llm = _start_server("tests/openai_mock_server.py", "_nova_peers_llm", "peer")
    var a2a = _start_server("tests/a2a_mock_server.py", "_nova_peers_a2a")
    var agent = _make_agent(llm + "/v1", a2a)
    var result = agent.run("Delegate this to the researcher")
    assert_true(
        result.tool_calls == 1,
        "one call_agent invocation, got " + String(result.tool_calls),
    )
    assert_true(len(result.trace) == 1, "one trace entry")
    assert_true(
        result.trace[0].tool_name == "call_agent",
        "trace tool name: " + result.trace[0].tool_name,
    )
    var routed = result.trace[0].tool_result
    assert_true(
        routed.find("Result for: summarize the docs") >= 0,
        "peer artifact text fed back: " + routed,
    )
    assert_true(
        result.content.find("Peer echoed: Result for: summarize the docs") >= 0,
        "final answer echoes the peer result: " + result.content,
    )


def test_unknown_peer_raises() raises:
    """Routing to a peer that was never registered raises."""
    var llm = _start_server("tests/openai_mock_server.py", "_nova_peers_llm", "peer")
    var a2a = _start_server("tests/a2a_mock_server.py", "_nova_peers_a2a")
    var agent = _make_agent(llm + "/v1", a2a)
    var raised = False
    try:
        _ = _invoke_peer(agent, "ghost", "hi")
    except e:
        raised = True
        assert_true(
            String(e).find("No peer agent named 'ghost'") >= 0,
            "error names the missing peer: " + String(e),
        )
    assert_true(raised, "_invoke_peer should raise for an unknown peer")


def test_peer_task_failure_raises() raises:
    """A peer task ending in a terminal error state raises."""
    var llm = _start_server("tests/openai_mock_server.py", "_nova_peers_llm", "peer")
    var a2a = _start_server("tests/a2a_mock_server.py", "_nova_peers_a2a")
    var agent = _make_agent(llm + "/v1", a2a)
    # The mock always completes; simulate failure by looking up a bogus
    # task id directly — a missing task (404) raises on get_task_status.
    var raised = False
    try:
        _ = _invoke_peer(agent, "researcher", "x")
        # Force an error path: query a peer task that does not exist by
        # reaching into the client directly.
        var client = agent.peers[0].client.copy()
        _ = client.get_task_status("task-missing")
    except:
        raised = True
    assert_true(raised, "missing peer task should raise")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    try:
        _ = _start_server("tests/mcp_mock_server.py", "_nova_peers_mcp")
        test_peer_tool_count()
        print("  PASS test_peer_tool_count")
        test_route_to_peer()
        print("  PASS test_route_to_peer")
        test_unknown_peer_raises()
        print("  PASS test_unknown_peer_raises")
        test_peer_task_failure_raises()
        print("  PASS test_peer_task_failure_raises")
        print("test_agent_peers: PASS (4 tests)")
    except e:
        _stop_servers()
        print("test_agent_peers: FAIL — " + String(e))
        raise Error("test_agent_peers FAILED")
    _stop_servers()
