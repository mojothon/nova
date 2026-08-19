"""Unit tests for Nova Agent orchestration engine (src/nova/agent/agent.mojo).

Spawns two mock servers end to end:

- ``tests/mcp_mock_server.py`` — an MCP server advertising ``greet``/``add``
- ``tests/openai_mock_server.py`` — an OpenAI-compatible ``chat/completions``
  endpoint with configurable tool-calling behavior

Validates:
- full tool-calling loop: LLM requests a tool -> MCP executes it -> the
  result is fed back -> LLM answers
- direct answer path (no tools needed)
- tool registry (``tool_count``)
- unknown-tool error propagation
- max_turns guard
- LLM endpoint failure
"""

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject

from nova.agent import Agent, approval_prefix
from nova.agent.agent import _vendor_defaults
from nova.mcp.client import McpClient
from nova.llm.extra import ModelPricing


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_close(actual: Float64, expected: Float64, msg: String = "") raises:
    """Float64 comparison with a tiny epsilon (cost math is binary-inexact)."""
    if abs(actual - expected) > 1e-12:
        var detail = msg if msg != "" else "float not close"
        raise Error(detail + ": got " + String(actual) + " expected " + String(expected))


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


def _start_mcp_server() raises:
    """Spawn mcp_mock_server.py and record its port in sys."""
    if _has_sys("_nova_test_mcp_port"):
        return
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/mcp_mock_server.py"))
    args.append(PythonObject("0"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_test_mcp_port", PythonObject(port))
    _set_sys("_nova_test_mcp_proc", proc)


def _mcp_port() raises -> Int:
    var port = _get_sys("_nova_test_mcp_port")
    return Int(py=Python.int(port))


def _start_llm_server(mode: String, require_tools: Bool = False) raises -> String:
    """Spawn openai_mock_server.py in *mode*; return its base URL.

    With ``require_tools=True`` the mock rejects any request that omits
    the ``tools`` array (proves the agent sends the collected tool
    schemas).
    """
    var key = "_nova_agent_llm_" + mode + ("_rt" if require_tools else "")
    if _has_sys(key):
        var port = _get_sys(key)
        return "http://127.0.0.1:" + String(port) + "/v1"
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/openai_mock_server.py"))
    args.append(PythonObject("0"))
    args.append(PythonObject(mode))
    if require_tools:
        args.append(PythonObject("--require-tools"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys(key, PythonObject(port))
    _set_sys(key + "_proc", proc)
    return "http://127.0.0.1:" + port + "/v1"


def _stop_servers() raises:
    var suffixes = List[String]()
    suffixes.append("_nova_test_mcp_proc")
    suffixes.append("_nova_agent_llm_tool_proc")
    suffixes.append("_nova_agent_llm_direct_proc")
    suffixes.append("_nova_agent_llm_fail_proc")
    suffixes.append("_nova_agent_llm_unknown_proc")
    suffixes.append("_nova_agent_llm_loop_proc")
    suffixes.append("_nova_agent_llm_tool_rt_proc")
    for suffix in suffixes:
        if _has_sys(suffix):
            var proc = _get_sys(suffix)
            Python.evaluate("lambda p: p.terminate()")(proc)


def _make_agent(llm_url: String, max_turns: Int = 8) raises -> Agent:
    """Build an Agent bound to the shared MCP mock + the given LLM."""
    var agent = Agent(
        llm_url=llm_url,
        model="mock-gpt",
        max_turns=max_turns,
        timeout_ms=8_000,
    )
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)
    return agent^


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_tool_count() raises:
    """Tool registry discovers tools from registered MCP clients."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    var n = agent.tool_count()
    assert_true(n == 2, "expected 2 tools (greet, add), got " + String(n))


def test_run_tool_call_loop() raises:
    """Full loop: LLM requests add(1,2) -> MCP executes -> LLM answers."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    var result = agent.run("What is 1 + 2?")
    assert_true(
        result.content == "The sum of 1 and 2 is 3.",
        "final content: '" + result.content + "'",
    )
    assert_true(result.turns == 2, "two LLM round trips, got " + String(result.turns))
    assert_true(
        result.tool_calls == 1,
        "one tool call, got " + String(result.tool_calls),
    )
    assert_true(len(result.trace) == 1, "one trace entry")
    assert_true(result.trace[0].tool_name == "add", "trace tool name")
    var trace_args = result.trace[0].tool_args
    assert_true(trace_args.find("1") >= 0, "trace args include a=1")
    assert_true(trace_args.find("2") >= 0, "trace args include b=2")
    var trace_out = result.trace[0].tool_result
    assert_true(trace_out.find("3") >= 0, "trace result is the sum")


def test_run_direct_answer() raises:
    """LLM answers directly without any tool call."""
    var llm_url = _start_llm_server("direct")
    var agent = _make_agent(llm_url)
    var result = agent.run("Hi!")
    assert_true(
        result.content == "Hello, Nova agent!",
        "direct content: '" + result.content + "'",
    )
    assert_true(result.turns == 1, "one round trip, got " + String(result.turns))
    assert_true(result.tool_calls == 0, "no tool calls")
    assert_true(len(result.trace) == 0, "empty trace")
    # Mock reports usage 12/6 per call; unknown model -> zero cost.
    assert_true(
        result.prompt_tokens == 12, "prompt tokens: " + String(result.prompt_tokens)
    )
    assert_true(
        result.completion_tokens == 6,
        "completion tokens: " + String(result.completion_tokens),
    )
    assert_close(result.cost, 0.0, "unknown model costs nothing")
    assert_true(agent.ledger.call_count() == 1, "one ledger entry")


def test_run_cost_accounting() raises:
    """Token usage and USD cost are recorded per run and in the ledger."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    var pricing = List[ModelPricing]()
    pricing.append(
        ModelPricing(model="mock-gpt", input_per_mtok=1.0, output_per_mtok=2.0)
    )
    agent.set_pricing(pricing)

    var result = agent.run("What is 1 + 2?")
    assert_true(result.turns == 2, "two round trips, got " + String(result.turns))
    # Two calls, mock reports 12 prompt + 6 completion each.
    assert_true(
        result.prompt_tokens == 24, "run prompt tokens: " + String(result.prompt_tokens)
    )
    assert_true(
        result.completion_tokens == 12,
        "run completion tokens: " + String(result.completion_tokens),
    )
    # (24 * 1.0 + 12 * 2.0) / 1e6 = 48e-6
    var expected = (24.0 * 1.0 + 12.0 * 2.0) / 1_000_000.0
    assert_close(result.cost, expected, "run cost")
    assert_true(
        agent.ledger.call_count() == 2, "ledger has two entries"
    )
    assert_true(agent.ledger.total_prompt_tokens() == 24, "ledger prompt total")
    assert_true(agent.ledger.total_completion_tokens() == 12, "ledger completion total")
    assert_close(agent.ledger.total_cost(), expected, "ledger cost total")
    var summary = agent.ledger_summary()
    assert_true(summary.find("mock-gpt") >= 0, "summary names the model: " + summary)
    assert_true(summary.find("0.000048") >= 0, "summary shows the cost: " + summary)


def test_approval_wait_pauses() raises:
    """A \"wait\" approval decision pauses the run before the tool call."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    agent.approval = Python.evaluate("lambda name, args, cid: 'wait'")
    var raised = False
    try:
        _ = agent.run("What is 1 + 2?")
    except e:
        raised = True
        var msg = String(e)
        assert_true(
            msg.find(approval_prefix()) >= 0, "error carries the pause prefix: " + msg
        )
        assert_true(msg.find("add") >= 0, "pause payload names the tool: " + msg)
    assert_true(raised, "run() should pause on a 'wait' approval")
    assert_true(len(agent.audit_log) == 1, "paused call is audited")
    assert_true(agent.audit_log[0].decision == "wait", "audit records the pause")
    assert_true(not agent.audit_log[0].ok, "paused call was not executed")


def test_approval_reject_feeds_back() raises:
    """A \"reject\" approval skips the tool and tells the LLM it was refused."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    agent.approval = Python.evaluate("lambda name, args, cid: 'reject'")
    var result = agent.run("What is 1 + 2?")
    assert_true(result.tool_calls == 0, "no tool invoked after rejection")
    assert_true(len(result.trace) == 1, "one trace entry for the refused call")
    assert_true(
        result.trace[0].tool_result.find("rejected") >= 0,
        "trace records the rejection: " + result.trace[0].tool_result,
    )
    # The mock LLM saw the role=\"tool\" message and answered.
    assert_true(
        result.content.find("sum") >= 0, "LLM adapted after rejection: " + result.content
    )


def test_run_unknown_tool_raises() raises:
    """LLM requests a tool no MCP client provides -> Error."""
    var llm_url = _start_llm_server("unknown")
    var agent = _make_agent(llm_url)
    var raised = False
    try:
        _ = agent.run("Do something")
    except e:
        raised = True
        var msg = String(e)
        assert_true(msg.find("ghost_tool") >= 0, "error names the tool: " + msg)
    assert_true(raised, "run() should raise for unknown tool")


def test_run_max_turns_raises() raises:
    """LLM keeps calling tools; agent stops at max_turns."""
    var llm_url = _start_llm_server("loop")
    var agent = _make_agent(llm_url, max_turns=3)
    var raised = False
    try:
        _ = agent.run("Keep going")
    except e:
        raised = True
        var msg = String(e)
        assert_true(msg.find("max_turns") >= 0, "error mentions max_turns: " + msg)
    assert_true(raised, "run() should raise after max_turns")


def test_llm_unreachable_raises() raises:
    """Unreachable LLM endpoint -> Error from the HTTP layer."""
    var agent = _make_agent("http://127.0.0.1:1/v1")
    var raised = False
    try:
        _ = agent.run("Ping")
    except e:
        raised = True
    assert_true(raised, "run() should raise when the LLM is unreachable")


def test_run_fallback_to_backup() raises:
    """Primary endpoint fails; the run transparently uses the backup."""
    var primary = _start_llm_server("fail")
    var backup = _start_llm_server("direct")
    var agent = Agent(
        llm_url=primary,
        backup_llm_url=backup,
        model="mock-gpt",
        max_turns=8,
        timeout_ms=8_000,
    )
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)

    var result = agent.run("Hi!")
    assert_true(
        result.content == "Hello, Nova agent!",
        "backup content: '" + result.content + "'",
    )
    assert_true(result.turns == 1, "backup answered first round trip")
    assert_true(
        result.fallbacks == 1, "one failover this run, got " + String(result.fallbacks)
    )
    assert_true(agent.fallback_count == 1, "lifetime failover count")

    var result2 = agent.run("Hi again!")
    assert_true(
        agent.fallback_count == 2,
        "failover count accumulates: " + String(agent.fallback_count),
    )
    assert_true(result2.fallbacks == 1, "second run fell back once")


def test_run_primary_failure_raises() raises:
    """Primary endpoint 500s and no backup is configured -> Error."""
    var primary = _start_llm_server("fail")
    var agent = _make_agent(primary)
    var raised = False
    try:
        _ = agent.run("Ping")
    except e:
        raised = True
        var msg = String(e)
        assert_true(msg.find("500") >= 0, "error carries the HTTP status: " + msg)
    assert_true(raised, "run() should raise when the primary fails without a backup")


def test_run_tool_audit() raises:
    """Every tool call lands in the lifetime audit log with timing/decision."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    var result = agent.run("What is 1 + 2?")
    assert_true(result.tool_calls == 1, "tool invoked")
    assert_true(len(result.audit) == 1, "one audit entry this run")
    assert_true(result.audit[0].tool_name == "add", "audit names the tool")
    assert_true(result.audit[0].ok, "audit marks the call successful")
    assert_true(
        result.audit[0].decision == "approve", "audit records the approval decision"
    )
    assert_true(result.audit[0].ts_ms > 0, "audit timestamps the call")
    assert_true(result.audit[0].duration_ms >= 0, "audit measures duration")
    assert_true(len(agent.audit_log) == 1, "lifetime audit log has the call")

    var result2 = agent.run("What is 2 + 3?")
    assert_true(len(agent.audit_log) == 2, "audit log accumulates across runs")
    assert_true(len(result2.audit) == 1, "second run's snapshot is per-run only")
    assert_true(result2.audit[0].tool_name == "add", "second run audited the tool")


def test_run_reject_audit() raises:
    """Rejected calls are audited too (ok=false, decision=reject)."""
    var llm_url = _start_llm_server("tool")
    var agent = _make_agent(llm_url)
    agent.approval = Python.evaluate("lambda name, args, cid: 'reject'")
    var result = agent.run("What is 1 + 2?")
    assert_true(result.tool_calls == 0, "no invocation after rejection")
    assert_true(len(result.audit) == 1, "rejected call is still audited")
    assert_true(result.audit[0].decision == "reject", "audit records reject")
    assert_true(not result.audit[0].ok, "audit marks the call not executed")
    assert_true(
        result.audit[0].tool_result.find("rejected") >= 0,
        "audit carries the rejection payload",
    )
    assert_true(len(agent.audit_log) == 1, "rejection accumulated in the audit log")


def test_run_sends_tools_schema() raises:
    """The LLM request carries the collected MCP tools schema.

    The mock is started with ``--require-tools``: any request without a
    ``tools`` array gets a 400, so a passing run proves the agent sent
    the function-calling schemas through the unified provider channel.
    """
    var llm_url = _start_llm_server("tool", require_tools=True)
    var agent = _make_agent(llm_url)
    var result = agent.run("What is 1 + 2?")
    assert_true(result.tool_calls == 1, "tool invoked under require_tools")
    assert_true(result.content != "", "final answer reached under require_tools")


def test_vendor_defaults() raises:
    """Preset vendor configs carry the expected endpoint, env and model."""
    var o = _vendor_defaults("ollama")
    assert_true(o.base_url == "http://localhost:11434/v1", "ollama base url")
    assert_true(o.env_var == "", "ollama needs no key env")
    assert_true(o.default_model == "llama3.1", "ollama default model")
    var d = _vendor_defaults("deepseek")
    assert_true(d.base_url == "https://api.deepseek.com", "deepseek base url")
    assert_true(d.env_var == "DEEPSEEK_API_KEY", "deepseek key env")
    assert_true(d.default_model == "deepseek-chat", "deepseek default model")
    var q = _vendor_defaults("qwen")
    assert_true(q.default_model == "qwen-plus", "qwen default model")
    var g = _vendor_defaults("gemini")
    assert_true(g.default_model == "gemini-2.0-flash", "gemini default model")
    var m = _vendor_defaults("mistral")
    assert_true(m.default_model == "mistral-large-latest", "mistral default model")
    var raised = False
    try:
        _ = _vendor_defaults("nope")
    except:
        raised = True
    assert_true(raised, "unknown vendor raises")


def test_run_vendor_ollama() raises:
    """Vendor preset fills blank config; an explicit llm_url still wins.

    The agent is built with ``llm_vendor="ollama"`` but an explicit
    ``llm_url`` pointing at the mock, and the placeholder model
    ``"gpt-4o"`` (which triggers the vendor's default, ``llama3.1``).
    A passing tool loop proves the vendor path resolves endpoint + model
    and talks to the mock over the unified provider channel.
    """
    var llm_url = _start_llm_server("tool")
    var agent = Agent(
        llm_url=llm_url,
        llm_vendor="ollama",
        model="gpt-4o",
        max_turns=8,
        timeout_ms=8_000,
    )
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)
    var result = agent.run("What is 1 + 2?")
    assert_true(result.tool_calls == 1, "tool invoked via vendor preset")
    assert_true(result.content != "", "final answer via vendor preset")


def test_run_stream_tool() raises:
    """Streaming run reassembles split tool_calls and forwards deltas.

    The mock streams the tool call as split fragments (id/type, name,
    arguments in pieces) on the first round trip, then streams the
    final answer.  ``run_stream`` must reassemble the fragments, drive
    the tool loop through the MCP client, and forward every text delta
    to ``on_delta``.
    """
    var llm_url = _start_llm_server("tool")
    var agent = Agent(
        llm_url=llm_url,
        model="gpt-4o",
        max_turns=8,
        timeout_ms=8_000,
    )
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)

    var deltas = Python.evaluate("lambda: []")()
    var on_delta = Python.evaluate("lambda acc: (lambda d: acc.append(d))")(deltas)

    var result = agent.run_stream(
        "What is 1 + 2?", Optional[PythonObject](on_delta)
    )
    assert_true(result.tool_calls == 1, "tool invoked via streaming")
    assert_true(
        result.content == "Hello from streaming mock!",
        "final answer via streaming: " + result.content,
    )
    var n = Int(py=Python.evaluate("lambda acc: len(acc)")(deltas))
    assert_true(n >= 2, "deltas forwarded: " + String(n))
    var joined = String(Python.evaluate("lambda acc: ''.join(acc)")(deltas))
    assert_true(
        joined == "Hello from streaming mock!",
        "deltas carry stream text: " + joined,
    )


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def main() raises:
    _start_mcp_server()

    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_tool_count")
    tests.append("test_run_tool_call_loop")
    tests.append("test_run_direct_answer")
    tests.append("test_run_cost_accounting")
    tests.append("test_approval_wait_pauses")
    tests.append("test_approval_reject_feeds_back")
    tests.append("test_run_unknown_tool_raises")
    tests.append("test_run_max_turns_raises")
    tests.append("test_llm_unreachable_raises")
    tests.append("test_run_fallback_to_backup")
    tests.append("test_run_primary_failure_raises")
    tests.append("test_run_tool_audit")
    tests.append("test_run_reject_audit")
    tests.append("test_run_sends_tools_schema")
    tests.append("test_vendor_defaults")
    tests.append("test_run_vendor_ollama")
    tests.append("test_run_stream_tool")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_tool_count":
                test_tool_count()
            elif name == "test_run_tool_call_loop":
                test_run_tool_call_loop()
            elif name == "test_run_direct_answer":
                test_run_direct_answer()
            elif name == "test_run_cost_accounting":
                test_run_cost_accounting()
            elif name == "test_approval_wait_pauses":
                test_approval_wait_pauses()
            elif name == "test_approval_reject_feeds_back":
                test_approval_reject_feeds_back()
            elif name == "test_run_unknown_tool_raises":
                test_run_unknown_tool_raises()
            elif name == "test_run_max_turns_raises":
                test_run_max_turns_raises()
            elif name == "test_llm_unreachable_raises":
                test_llm_unreachable_raises()
            elif name == "test_run_fallback_to_backup":
                test_run_fallback_to_backup()
            elif name == "test_run_primary_failure_raises":
                test_run_primary_failure_raises()
            elif name == "test_run_tool_audit":
                test_run_tool_audit()
            elif name == "test_run_reject_audit":
                test_run_reject_audit()
            elif name == "test_run_sends_tools_schema":
                test_run_sends_tools_schema()
            elif name == "test_vendor_defaults":
                test_vendor_defaults()
            elif name == "test_run_vendor_ollama":
                test_run_vendor_ollama()
            elif name == "test_run_stream_tool":
                test_run_stream_tool()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    _stop_servers()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
