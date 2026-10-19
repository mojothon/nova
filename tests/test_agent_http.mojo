"""HTTP endpoint tests for the Nova Agent (src/nova/agent/http.mojo).

Spawns the same two mock servers as test_agent.mojo and drives the
``POST /agent`` route through Nova's in-process TestClient:

- ``tests/mcp_mock_server.py`` — MCP server advertising ``greet``/``add``
- ``tests/openai_mock_server.py`` — tool / direct modes

Validates:
- 503 before ``agent_init()``
- full tool-calling loop over HTTP (tool_calls=1, trace populated)
- direct-answer path after reconfiguring (tool_calls=0)
- 400 for a missing message / empty body
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http.cancel import Cancel

from nova.app import Nova
from nova.agent import Agent, agent_init, register_agent
from nova.agent.state_cell import agent_state_reset
from nova.agent.agent import _str_to_bytes
from nova.http.responses import Response
from nova.mcp.client import McpClient
from nova.testing.client import TestClient, body_text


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


def _start_mcp_server() raises:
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
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_test_mcp_port", PythonObject(port))
    _set_sys("_nova_test_mcp_proc", proc)


def _mcp_port() raises -> Int:
    var port = _get_sys("_nova_test_mcp_port")
    return Int(py=Python.int(port))


def _start_llm_server(mode: String) raises -> String:
    var key = "_nova_agent_http_llm_" + mode
    if _has_sys(key):
        var port = _get_sys(key)
        return "http://127.0.0.1:" + String(port) + "/v1"
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/openai_mock_server.py"))
    args.append(PythonObject("0"))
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
    return "http://127.0.0.1:" + port + "/v1"


def _stop_servers() raises:
    var suffixes = List[String]()
    suffixes.append("_nova_test_mcp_proc")
    suffixes.append("_nova_agent_http_llm_tool_proc")
    suffixes.append("_nova_agent_http_llm_direct_proc")
    for suffix in suffixes:
        if _has_sys(suffix):
            var proc = _get_sys(suffix)
            Python.evaluate("lambda p: p.terminate()")(proc)


def _configure(llm_url: String) raises:
    """Persist an agent bound to the shared MCP mock + *llm_url*."""
    var agent = Agent(llm_url=llm_url, model="mock-gpt", max_turns=8, timeout_ms=8_000)
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)
    agent_init(agent)


def _drain_stream(mut resp: Response) raises -> String:
    """Drain a streaming response's ``body_stream`` into one String."""
    var out = String()
    var src = resp.body_stream.take()
    var cancel = Cancel.never()
    while True:
        var maybe = src.next(cancel)
        if not maybe:
            break
        var chunk = maybe.value().copy()
        for i in range(len(chunk)):
            out += chr(Int(chunk[i]))
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_agent_http() raises:
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var llm_direct = _start_llm_server("direct")

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # 1. Not configured → 503.
    var r0 = client.post("/agent", body=_str_to_bytes('{"message":"hi"}'))
    assert_true(r0.status == 503, "unconfigured agent → 503, got " + String(r0.status))
    assert_true(body_text(r0).find("not configured") >= 0, "503 body names config")

    # 2. Full tool-calling loop over HTTP.
    _configure(llm_tool)
    var r1 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 200, "tool loop → 200, got " + String(r1.status))
    var t1 = body_text(r1)
    assert_true(t1.find('"tool_calls":1') >= 0, "one tool call: " + t1)
    assert_true(
        t1.find('"content":"The sum of 1 and 2 is 3."') >= 0, "answer echoed: " + t1
    )
    assert_true(t1.find('"tool_name":"add"') >= 0, "trace names the add tool: " + t1)
    assert_true(t1.find('"tool_result"') >= 0, "trace has a tool result: " + t1)
    assert_true(t1.find('"audit":[{"step":1,"tool_name":"add"') >= 0, "audit exposed: " + t1)
    assert_true(t1.find('"decision":"approve"') >= 0, "audit carries the decision: " + t1)
    assert_true(t1.find('"ts_ms":') >= 0, "audit carries a timestamp: " + t1)
    assert_true(t1.find('"duration_ms":') >= 0, "audit carries a duration: " + t1)

    # 3. Reconfigure to a direct-answer LLM → no tools.
    _configure(llm_direct)
    var r2 = client.post("/agent", body=_str_to_bytes('{"message":"hello"}'))
    assert_true(r2.status == 200, "direct → 200, got " + String(r2.status))
    var t2 = body_text(r2)
    assert_true(t2.find('"tool_calls":0') >= 0, "no tools: " + t2)
    assert_true(t2.find("Hello, Nova agent!") >= 0, "direct answer: " + t2)

    # 4. Missing message → 400.
    var r3 = client.post("/agent", body=_str_to_bytes("{}"))
    assert_true(r3.status == 400, "missing message → 400, got " + String(r3.status))

    # 5. Empty body → 400.
    var r4 = client.post("/agent", body=_str_to_bytes(""))
    assert_true(r4.status == 400, "empty body → 400, got " + String(r4.status))


def test_agent_http_stream() raises:
    """POST /agent/stream — SSE streaming endpoint."""
    _start_mcp_server()
    # Reset the shared in-process config store so the "not configured →
    # 503" case holds even when run after test_agent_http (same store).
    agent_state_reset()
    var llm_tool = _start_llm_server("tool")
    var llm_direct = _start_llm_server("direct")

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # 1. Not configured → 503.
    var r0 = client.post("/agent/stream", body=_str_to_bytes('{"message":"hi"}'))
    assert_true(r0.status == 503, "unconfigured stream → 503, got " + String(r0.status))

    # 2. Tool-calling loop streamed over SSE.
    _configure(llm_tool)
    var r1 = client.post("/agent/stream", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 200, "tool stream → 200, got " + String(r1.status))
    var ct = String(r1.headers.get("Content-Type"))
    assert_true("text/event-stream" in ct, "should be SSE: " + ct)
    var sse1 = _drain_stream(r1)
    assert_true(
        sse1.find("data: Hello from ") >= 0, "first delta forwarded: " + sse1
    )
    assert_true(
        sse1.find("data: reaming mock!") >= 0, "second delta forwarded: " + sse1
    )
    assert_true(sse1.find("event: done") >= 0, "done event present: " + sse1)
    assert_true(sse1.find('"tool_calls":1') >= 0, "done carries result: " + sse1)
    assert_true(
        sse1.find('"content":"Hello from streaming mock!"') >= 0,
        "done carries final answer: " + sse1,
    )
    assert_true(sse1.find("event: error") < 0, "no error event: " + sse1)

    # 3. Direct mode streams deltas (no tools).
    _configure(llm_direct)
    var r2 = client.post("/agent/stream", body=_str_to_bytes('{"message":"hello"}'))
    assert_true(r2.status == 200, "direct stream → 200, got " + String(r2.status))
    var sse2 = _drain_stream(r2)
    assert_true(sse2.find("data: Hello from ") >= 0, "direct delta: " + sse2)
    assert_true(sse2.find("event: done") >= 0, "direct done: " + sse2)
    assert_true(sse2.find('"tool_calls":0') >= 0, "direct no tools: " + sse2)

    # 4. Missing message → 400.
    var r3 = client.post("/agent/stream", body=_str_to_bytes("{}"))
    assert_true(r3.status == 400, "missing message → 400, got " + String(r3.status))

    # 5. Empty body → 400.
    var r4 = client.post("/agent/stream", body=_str_to_bytes(""))
    assert_true(r4.status == 400, "empty body → 400, got " + String(r4.status))


def test_agent_http_stream_error() raises:
    """A failing run yields one ``event: error`` frame instead of ``done``.

    Only reached on the ``except`` arm, which appends to the *same*
    subscriber queue as the success path: get the key or the frame prefix
    wrong there and the error frame turns into an empty tail — a client
    then sees a stream that just stops, with no reason.
    """
    _start_mcp_server()
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    # Port 1 refuses connections on every platform that reserves it, so
    # the run fails fast instead of waiting out the 8 s timeout.
    _configure("http://127.0.0.1:1/v1")
    var r = client.post("/agent/stream", body=_str_to_bytes('{"message":"hello"}'))
    assert_true(r.status == 200, "failed run still answers 200, got " + String(r.status))
    var sse = _drain_stream(r)
    assert_true(sse.find("event: error") >= 0, "error event present: " + sse)
    assert_true(sse.find('"error":') >= 0, "error event carries a message: " + sse)
    assert_true(sse.find("event: done") < 0, "no done event on failure: " + sse)


def main() raises:
    try:
        test_agent_http()
        print("test_agent_http: PASS (5 cases)")
    except e:
        _stop_servers()
        print("test_agent_http: FAIL — " + String(e))
        raise Error("test_agent_http FAILED")
    try:
        test_agent_http_stream()
        print("test_agent_http_stream: PASS (5 cases)")
    except e:
        _stop_servers()
        print("test_agent_http_stream: FAIL — " + String(e))
        raise Error("test_agent_http_stream FAILED")
    try:
        test_agent_http_stream_error()
        print("test_agent_http_stream_error: PASS (1 case)")
    except e:
        _stop_servers()
        print("test_agent_http_stream_error: FAIL — " + String(e))
        raise Error("test_agent_http_stream_error FAILED")
    _stop_servers()
