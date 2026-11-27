"""Human-in-the-loop tests for the /agent endpoint (src/nova/agent/http.mojo).

Spawns the same two mock servers as test_agent.mojo and drives the full
approval surface through Nova's in-process TestClient:

- ``tests/mcp_mock_server.py`` — MCP server advertising ``greet``/``add``
- ``tests/openai_mock_server.py`` — tool mode (LLM asks for a tool once,
  then answers after the tool result)

Validates the approval lifecycle:

- POST /agent with require_approval → 202 awaiting_approval (tool NOT run)
- GET /agent/{id} → pending
- POST /agent/{id}/approve → 200 completed (replay with recorded decision)
- GET /agent/{id} → completed
- double decision → 409
- reject flow → 200 rejected (tool never invoked)
- unknown approval id → 404
"""

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.prelude import loads

from nova.http.cancel import Cancel, CancelCell

from nova.app import Nova
from nova.agent import Agent, agent_init, register_agent
from nova.agent.agent import _str_to_bytes
from nova.agent.http_state import agent_cell
from nova.agent.http_state import _db_path, _new_task_id, _persist_conn
from nova.agent.http_state import _is_none
from nova.agent.http_state import _approval_id_for_message
from nova.agent.store import AgentPersistence, persist_save_task, persist_upsert_approval
from nova.agent.http import (
    AgentEventSource,
    _bytes_to_str,
    _emit_frame,
    _sse_close,
    _sse_register,
)
from nova.http.sse import SSE_SUBSCRIBER_QUEUE_MAX
from nova.agent.state_cell import agent_state_reset
from nova.http.sse import new_subscriber_queue
from nova.mcp.client import McpClient
from nova.testing.client import TestClient, body_text


# ══════════════════════════════════════════════════════════════════════════════
# Helpers (mirror test_agent_http.mojo)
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
    var key = "_nova_agent_hitl_llm_" + mode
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
    suffixes.append("_nova_agent_hitl_llm_tool_proc")
    for suffix in suffixes:
        if _has_sys(suffix):
            var proc = _get_sys(suffix)
            Python.evaluate("lambda p: p.terminate()")(proc)


def _configure(llm_url: String, on_pause: Optional[PythonObject] = None) raises:
    """Persist an agent (approval required) bound to the MCP mock.

    *on_pause* (optional) forwards the pause callback to ``agent_init``.
    """
    var agent = Agent(llm_url=llm_url, model="mock-gpt", max_turns=8, timeout_ms=8_000)
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)
    if on_pause:
        agent_init(agent, require_approval=True, on_pause=on_pause)
    else:
        agent_init(agent, require_approval=True)


def _E_EMPTY_BODY() -> String:
    return '{\"error\":\"empty body\"}'


def _E_MISSING_MSG() -> String:
    return '{\"error\":\"missing '


def _E_NO_PERSIST() -> String:
    return '{\"error\":\"task persistence '


def _ERR_KEY() -> String:
    return '\"error\":\"agent not configured\"'


def _E_ENVELOPE() -> String:
    return '{\"error\":\"'


def _E_UNKNOWN_TASK() -> String:
    return '{\"error\":\"unknown task_id\"}'


def test_task_ids_carry_prefix() raises:
    """Minted task ids start with the task- prefix."""
    var tid = _new_task_id()
    assert_true(
        tid.startswith("task-"),
        "task id prefix: " + tid,
    )


def test_db_path_configures_persistence() raises:
    """A configured db_path surfaces through the state accessors."""
    var agent = Agent(
        llm_url="http://127.0.0.1:1", model="mock-gpt", max_turns=2, timeout_ms=1000,
    )
    agent_init(agent, db_path="/tmp/hitl_db_path_probe.db")
    assert_true(
        _db_path() == "/tmp/hitl_db_path_probe.db",
        "db_path surfaces verbatim: " + _db_path(),
    )
    var conn = _persist_conn()
    assert_true(
        not _is_none(conn),
        "a configured db_path opens a persist connection",
    )
    agent_state_reset()


def test_sse_token_gate() raises:
    """A configured sse_token turns tokenless /agent/events into 401."""
    _start_mcp_server()
    var llm = _start_llm_server("tool")
    var agent = Agent(
        llm_url=llm, model="mock-gpt", max_turns=2, timeout_ms=1000,
    )
    agent_init(agent, sse_token="tok-x")
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    var r = client.get("/agent/events")
    assert_true(
        r.status == 401,
        "tokenless SSE is 401, got " + String(r.status),
    )
    var r2 = client.get("/agent/events?token=tok-x")
    assert_true(
        r2.status == 200,
        "the query-token bearer passes, got " + String(r2.status),
    )
    agent_state_reset()


def test_stream_gates() raises:
    """The stream endpoint gates unconfigured/empty/missing verbatim."""
    var app0 = Nova()
    register_agent(app0)
    var client0 = TestClient.from_app(app0)
    var r = client0.post("/agent/stream", body=_str_to_bytes(""))
    assert_true(r.status == 503, "unconfigured stream → 503, got " + String(r.status))
    assert_true(
        body_text(r).find(
            _ERR_KEY(),
        ) >= 0,
        "stream 503 body: " + body_text(r),
    )

    _start_mcp_server()
    var llm = _start_llm_server("tool")
    var agent = Agent(
        llm_url=llm, model="mock-gpt", max_turns=2, timeout_ms=1000,
    )
    agent_init(agent)
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    var rb = client.post("/agent/stream", body=_str_to_bytes(""))
    assert_true(rb.status == 400, "stream empty body → 400, got " + String(rb.status))
    assert_true(
        body_text(rb).startswith(
            _E_EMPTY_BODY(),
        ),
        "stream empty body error: " + body_text(rb),
    )
    var rn = client.post("/agent/stream", body=_str_to_bytes('{"nope":1}'))
    assert_true(rn.status == 400, "stream missing message → 400, got " + String(rn.status))
    assert_true(
        body_text(rn).startswith(
            _E_MISSING_MSG(),
        ),
        "stream missing message error: " + body_text(rn),
    )
    agent_state_reset()


def test_engine_failure_is_502() raises:
    """A dead LLM endpoint surfaces a verbatim 502 error envelope."""
    var agent = Agent(
        llm_url="http://127.0.0.1:1/v1", model="x", max_turns=2, timeout_ms=500,
    )
    agent_init(agent)
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    var r = client.post("/agent", body=_str_to_bytes('{"message":"hi"}'))
    assert_true(r.status == 502, "dead LLM → 502, got " + String(r.status))
    assert_true(
        body_text(r).startswith(
            _E_ENVELOPE(),
        ),
        "502 body: " + body_text(r),
    )
    agent_state_reset()


def _json_field(text: String, key: String) raises -> String:
    var val = loads(text)
    return val[key].string_value()


def _subscribers() raises -> PythonObject:
    """Live subscriber dicts (a Mojo list on the agent cell now)."""
    var py = Python.list()
    var n_subs = len(agent_cell()[].subscribers)
    for i in range(n_subs):
        _ = py.append(agent_cell()[].subscribers[i])
    return py


def _history() raises -> PythonObject:
    """Published frames (Mojo list on the agent cell now)."""
    var py = Python.list()
    var hist = agent_cell()[].sse_history_slice()
    for i in range(len(hist)):
        _ = py.append(PythonObject(hist[i]))
    return py


def _sub_queue(i: Int) raises -> PythonObject:
    return Python.evaluate("lambda s, i: s[i]['queue']")(_subscribers(), PythonObject(i))


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_agent_hitl() raises:
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # 1. Not configured → 503 everywhere.
    var r0 = client.post("/agent", body=_str_to_bytes('{"message":"hi"}'))
    assert_true(r0.status == 503, "unconfigured agent → 503, got " + String(r0.status))
    var r0a = client.post("/agent/nope/approve")
    assert_true(r0a.status == 503, "unconfigured approve → 503, got " + String(r0a.status))
    var r0b = client.get("/agent/nope")
    assert_true(r0b.status == 503, "unconfigured status → 503, got " + String(r0b.status))
    # every 503 body names the error key verbatim (auto-str pins)
    var r0c = client.post("/agent/nope/reject")
    assert_true(r0c.status == 503, "unconfigured reject → 503, got " + String(r0c.status))
    var r0d = client.get("/agent/events")
    assert_true(r0d.status == 503, "unconfigured events → 503, got " + String(r0d.status))
    var r0e = client.get("/agent/tasks")
    assert_true(r0e.status == 503, "unconfigured tasks → 503, got " + String(r0e.status))
    var r0f = client.get("/agent/tasks/none")
    assert_true(r0f.status == 503, "unconfigured task lookup → 503, got " + String(r0f.status))
    var fifties = List[String](
        [
            body_text(r0), body_text(r0a), body_text(r0b), body_text(r0c),
            body_text(r0d), body_text(r0e), body_text(r0f),
        ]
    )
    for text in fifties:
        assert_true(
            text.find('\"error\":\"agent not configured\"') >= 0,
            "503 body names the error: " + text,
        )

    # 2. Configure with approval required, run → paused at 202.
    _configure(llm_tool)
    # 400 bodies carry their named errors verbatim
    var rb = client.post("/agent", body=_str_to_bytes(""))
    assert_true(rb.status == 400, "empty body → 400, got " + String(rb.status))
    assert_true(
        body_text(rb).startswith(
            _E_EMPTY_BODY(),
        ),
        "empty body error: " + body_text(rb),
    )
    var rn = client.post("/agent", body=_str_to_bytes('{"nope":1}'))
    assert_true(rn.status == 400, "missing message → 400, got " + String(rn.status))
    assert_true(
        body_text(rn).startswith(
            _E_MISSING_MSG(),
        ),
        "missing message error: " + body_text(rn),
    )
    # tasks endpoints without a db_path say persistence is off
    var rt = client.get("/agent/tasks")
    assert_true(rt.status == 503, "tasks without db_path → 503, got " + String(rt.status))
    assert_true(
        body_text(rt).startswith(
            _E_NO_PERSIST(),
        ),
        "no-persist error: " + body_text(rt),
    )

    var r1 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 202, "tool run → 202 awaiting, got " + String(r1.status))
    var t1 = body_text(r1)
    assert_true(t1.find("awaiting_approval") >= 0, "202 names the state: " + t1)
    assert_true(t1.find('"approval_id":"appr-') >= 0, "202 carries an approval id: " + t1)
    assert_true(t1.find('"name":"add"') >= 0, "202 names the paused tool: " + t1)
    assert_true(t1.find('"tool_calls"') < 0, "tool was not executed: " + t1)
    var aid1 = _json_field(t1, "approval_id")

    # 3. Status while pending.
    var rs = client.get("/agent/" + aid1)
    assert_true(rs.status == 200, "status → 200, got " + String(rs.status))
    var ts = body_text(rs)
    assert_true(ts.find('"status":"pending"') >= 0, "pending state: " + ts)

    # 4. Approve → replay completes the run.
    var ra = client.post("/agent/" + aid1 + "/approve")
    assert_true(ra.status == 200, "approve → 200, got " + String(ra.status))
    var ta = body_text(ra)
    assert_true(ta.find('"status":"completed"') >= 0, "completed state: " + ta)
    assert_true(ta.find('"tool_calls":1') >= 0, "one tool call on replay: " + ta)
    assert_true(
        ta.find('"content":"The sum of 1 and 2 is 3."') >= 0, "answer echoed: " + ta
    )

    # 5. Status after approval → completed.
    var rs2 = client.get("/agent/" + aid1)
    var ts2 = body_text(rs2)
    assert_true(ts2.find('"status":"completed"') >= 0, "completed after approve: " + ts2)

    # 6. Double decision → 409.
    var rdup = client.post("/agent/" + aid1 + "/approve")
    assert_true(rdup.status == 409, "re-approve → 409, got " + String(rdup.status))
    var rdup2 = client.post("/agent/" + aid1 + "/reject")
    assert_true(rdup2.status == 409, "reject after approve → 409, got " + String(rdup2.status))

    # 7. Unknown approval id → 404.
    var r404 = client.post("/agent/appr-nonexistent/approve")
    assert_true(r404.status == 404, "unknown approve → 404, got " + String(r404.status))
    var r404b = client.get("/agent/appr-nonexistent")
    var r404c = client.post("/agent/appr-nonexistent/reject")
    assert_true(
        body_text(r404c).find('\"error\":\"unknown approval_id\"') >= 0,
        "reject 404 body names the error: " + body_text(r404c),
    )
    assert_true(r404b.status == 404, "unknown status → 404, got " + String(r404b.status))
    # error responses carry their error key verbatim (auto-str pins)
    assert_true(
        body_text(r404).find('"error":"unknown approval_id"') >= 0,
        "404 body names the error: " + body_text(r404),
    )
    assert_true(
        body_text(r404b).find('"error":"unknown approval_id"') >= 0,
        "404 status body names the error: " + body_text(r404b),
    )

    # 8. Reject flow: run again → 202 → reject → 200 rejected, tool never run.
    var r2 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r2.status == 202, "second run → 202, got " + String(r2.status))
    var aid2 = _json_field(body_text(r2), "approval_id")
    var rr = client.post("/agent/" + aid2 + "/reject")
    assert_true(rr.status == 200, "reject → 200, got " + String(rr.status))
    var tr = body_text(rr)
    assert_true(tr.find('"status":"rejected"') >= 0, "rejected state: " + tr)
    assert_true(tr.find('"name":"add"') >= 0, "rejection names the tool: " + tr)
    var rs3 = client.get("/agent/" + aid2)
    var ts3 = body_text(rs3)
    assert_true(ts3.find('"status":"rejected"') >= 0, "rejected persists: " + ts3)
    var rr2 = client.post("/agent/" + aid2 + "/approve")
    assert_true(rr2.status == 409, "approve after reject → 409, got " + String(rr2.status))
    var rdup3 = client.post("/agent/" + aid2 + "/reject")
    assert_true(rdup3.status == 409, "reject after reject → 409, got " + String(rdup3.status))
    # 409 bodies name the error with the decided status (auto-str pins)
    assert_true(
        body_text(rr2).find('"error":"approval already decided') >= 0,
        "409 approve body names the error: " + body_text(rr2),
    )
    assert_true(
        body_text(rdup3).find('"error":"approval already decided') >= 0,
        "409 reject body names the error: " + body_text(rdup3),
    )


def test_agent_hitl_on_pause() raises:
    """A registered on_pause callback fires when a run pauses."""
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # Capture callback invocations (approval_id, tool_name, tool_args).
    var calls = Python.list()
    var cb = Python.evaluate(
        "lambda cl: (lambda aid, name, args: cl.append((aid, name, args)))"
    )(calls)
    _configure(llm_tool, on_pause=cb)

    var r1 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 202, "run pauses → 202, got " + String(r1.status))
    var t1 = body_text(r1)
    var aid1 = _json_field(t1, "approval_id")

    # The callback fired exactly once, with the approval context.
    assert_true(len(calls) == 1, "on_pause fired once, got " + String(len(calls)))
    var call = calls[0]
    var call_aid = String(call[0])
    var call_name = String(call[1])
    var call_args = String(call[2])
    assert_true(call_aid == aid1, "callback approval_id matches: " + call_aid)
    assert_true(call_name == "add", "callback tool name: " + call_name)
    assert_true(call_args.find("1") >= 0, "callback args include a=1: " + call_args)

    # Deciding the approval does not re-fire the callback.
    var ra = client.post("/agent/" + aid1 + "/approve")
    assert_true(ra.status == 200, "approve → 200, got " + String(ra.status))
    assert_true(len(calls) == 1, "on_pause not re-fired after approve")


def test_agent_hitl_sse_events() raises:
    """SSE approval event bus: subscribe, publish, replay, close."""
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    _configure(llm_tool)

    # Reset the event bus: earlier tests in this process already
    # published paused events (the store is process-wide).
    agent_cell()[].sse_clear()

    # 1. Subscribe → 200 + SSE content-type.  The in-process client does
    #    not drain the stream (serve() returns the Response untouched), so
    #    the subscriber stays live — and replayable — until the Response is
    #    dropped.  Retiring it earlier would break the persisted-replay
    #    handshake (test_agent_persist) and the real reactor's pull model.
    var r = client.get("/agent/events")
    assert_true(r.status == 200, "events → 200, got " + String(r.status))
    var ct = r.headers.get("Content-Type")
    assert_true(
        ct.find("text/event-stream") >= 0, "SSE content-type: " + ct
    )
    assert_true(len(_subscribers()) == 1, "one live subscriber, got " + String(len(_subscribers())))
    assert_true(len(_history()) == 0, "no history yet")

    # 2. Pause → 202; the event bus publishes a paused frame to history.
    var r1 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 202, "run pauses → 202, got " + String(r1.status))
    var aid1 = _json_field(body_text(r1), "approval_id")
    var hist = _history()
    assert_true(len(hist) == 1, "one published event, got " + String(len(hist)))
    var h0 = String(hist[0])
    assert_true(
        h0.find("event: approval.paused") >= 0, "paused frame: " + h0
    )
    assert_true(
        h0.find('"approval_id":"' + aid1) >= 0, "paused names the id: " + h0
    )
    assert_true(h0.find('"tool"') >= 0, "paused carries the tool: " + h0)

    # 3. A fresh subscriber replays the published history (handshake with
    #    non-empty history stays healthy; both subscribers stay live until
    #    their Responses are dropped).
    var r2 = client.get("/agent/events")
    assert_true(r2.status == 200, "second subscribe → 200, got " + String(r2.status))
    assert_true(len(_subscribers()) == 2, "two live subscribers, got " + String(len(_subscribers())))

    # 4. Approve → approved + completed frames are published to history.
    #    (Fan-out to live subscribers is covered unit-level in
    #    test_sse_subscriber_leak_cleanup; the in-process client cannot
    #    hold an SSE stream open.)
    var ra = client.post("/agent/" + aid1 + "/approve")
    assert_true(ra.status == 200, "approve → 200, got " + String(ra.status))
    var hist2 = _history()
    assert_true(
        len(hist2) == 3,
        "paused + approved + completed, got " + String(len(hist2)),
    )
    var h1 = String(hist2[1])
    assert_true(h1.find("event: approval.approved") >= 0, "approved frame: " + h1)
    var h2 = String(hist2[2])
    assert_true(h2.find("event: approval.completed") >= 0, "completed frame: " + h2)
    assert_true(h2.find('"content"') >= 0, "completed carries content: " + h2)

    # 5. Reject path → a rejected frame is published.
    var r3 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r3.status == 202, "reject run pauses → 202, got " + String(r3.status))
    var aid2 = _json_field(body_text(r3), "approval_id")
    var rr = client.post("/agent/" + aid2 + "/reject")
    assert_true(rr.status == 200, "reject → 200, got " + String(rr.status))
    var hist3 = _history()
    var hlast = String(hist3[len(hist3) - 1])
    assert_true(hlast.find("event: approval.rejected") >= 0, "rejected frame: " + hlast)


def test_agent_event_source() raises:
    """AgentEventSource drains queued frames, heartbeats, and closes."""
    var sub = Python.dict()
    _ = sub.__setitem__("queue", value=new_subscriber_queue())
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    var src = AgentEventSource(sub.copy())
    var cancel = Cancel.never()

    # Empty open queue → heartbeat comment line.
    var m1 = src.next(cancel)
    if not m1:
        raise Error("open source produces heartbeat")
    var hb = _bytes_to_str(m1.value().copy())
    assert_true(hb.find(": keep-alive") >= 0, "heartbeat frame: " + hb)

    # A queued frame is drained next.
    Python.evaluate(
        "lambda s: s['queue'].append('event: approval.paused\\ndata: {}\\n\\n')"
    )(sub)
    var m2 = src.next(cancel)
    if not m2:
        raise Error("queued event produces a frame")
    var ev = _bytes_to_str(m2.value().copy())
    assert_true(ev.find("event: approval.paused") >= 0, "event frame: " + ev)

    # Queue drained again → heartbeat.
    var m3 = src.next(cancel)
    if not m3:
        raise Error("drained queue heartbeats again")
    var hb2 = _bytes_to_str(m3.value().copy())
    assert_true(hb2.find(": keep-alive") >= 0, "second heartbeat: " + hb2)

    # Closed + drained → end of stream.
    Python.evaluate("lambda s: s.__setitem__('closed', True)")(sub)
    var m4 = src.next(cancel)
    if m4:
        raise Error("closed + drained should end the stream")

    # A cancelled token ends the stream even with queued frames.
    var cell = CancelCell()
    var cancelled = cell.handle()
    var m5 = src.next(cancelled)
    if m5:
        raise Error("cancelled should end the stream")


def _drop_source(sub: PythonObject) raises:
    """Hold an AgentEventSource across a call and let it fall out of scope.

    The source destructor is intentionally side-effect free (Mojo 1.0 moves
    would otherwise fire it on every transfer), so retiring the subscriber
    is an explicit step — mirroring the reactor's teardown path on client
    disconnect.
    """
    var src = AgentEventSource(sub)
    var m = src.next(Cancel.never())
    _ = m  # keep the source alive; __deinit__ fires at function exit
    _sse_close(agent_cell(), sub)


def test_sse_subscriber_leak_cleanup() raises:
    """Framework SSE-leak regression: retired subscribers leave the fan-out.

    Mirrors plinthos P1-21: the source's teardown path must retire the
    subscriber from ``sse_subscribers`` by identity (client disconnect is
    only observable via teardown, never via next()'s cancel branch), and
    publish must lazily purge closed subscribers.  With the refcount-gated
    destructor, retirement happens only when the last owner of the
    subscriber dict goes away; a dropped source still retires explicitly.
    """
    # The store is a Mojo cell now — it exists on first access, no
    # lazy-init dance on ``sys`` needed.
    var cell = agent_cell()
    cell[].sse_clear()

    # 1. A dropped AgentEventSource retires its subscriber by identity.
    var sub = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    _ = sub.__setitem__("queue", value=new_subscriber_queue())
    _sse_register(cell, sub)
    if len(_subscribers()) != 1:
        raise Error("one subscriber registered")
    _drop_source(sub)
    if len(_subscribers()) != 0:
        raise Error("subscriber retired on source drop")

    # 2. _sse_close is identity-based and idempotent (twin dicts untouched).
    var twin = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(twin)
    _ = twin.__setitem__("queue", value=new_subscriber_queue())
    Python.evaluate("lambda s: s.__setitem__('n', 1)")(twin)
    _sse_register(cell, twin)
    var sub2 = Python.evaluate("lambda t: dict(t, n=2)")(twin)  # equal-but-distinct
    _sse_register(cell, sub2)
    _sse_close(cell, sub2)
    _sse_close(cell, sub2)  # idempotent
    if len(_subscribers()) != 1:
        raise Error("close removes only the exact subscriber")
    if Int(py=Python.evaluate("lambda s: s[0]['n']")(_subscribers())) != 1:
        raise Error("twin dict survived close by identity")

    # 3. Publish fans out to open subs and purges closed ones.
    var closed_sub = Python.evaluate(
        "lambda t: dict(t, closed=True, queue=list())"
    )(twin)
    _sse_register(cell, closed_sub)
    _emit_frame("event: approval.paused\ndata: {}\n\n")
    if len(_subscribers()) != 1:
        raise Error("publish purged the closed subscriber")
    var q = Python.evaluate("lambda s: s[0]['queue']")(_subscribers())
    if len(q) != 1:
        raise Error("open subscriber received the frame")

    cell[].sse_clear()


def test_slow_subscriber_is_kicked() raises:
    """A stalled subscriber is retired at the cap, not fed forever.

    With a bounded drop-oldest queue alone, a wedged client kept its
    connection and silently lost frames forever.  The writer now retires
    a subscriber whose queue is at the cap — the same trade graphql's
    subscription path makes via ``put(timeout)``: the source drains what
    is queued and ends the stream, and an EventSource client reconnects
    and replays the persisted window.
    """
    agent_state_reset()
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    _configure(llm_tool)

    var r1 = client.get("/agent/events")
    assert_true(r1.status == 200, "subscribe → 200, got " + String(r1.status))
    var r2 = client.get("/agent/events")
    assert_true(r2.status == 200, "second subscribe → 200")
    var subs = _subscribers()
    assert_true(len(subs) == 2, "two subscribers, got " + String(len(subs)))

    # One frame past the cap: both subscribers stall and get retired.
    for i in range(SSE_SUBSCRIBER_QUEUE_MAX + 1):
        _emit_frame("event: probe\ndata: {\"i\":" + String(i) + "}\n\n")

    var cell = agent_cell()
    assert_true(
        len(cell[].subscribers) == 0,
        "stalled subscribers not retired: " + String(len(cell[].subscribers)),
    )
    var all_closed = Python.evaluate("lambda l: all(s['closed'] for s in l)")(subs)
    assert_true(
        Int(py=Python.int(all_closed)) == 1,
        "retired subscribers were not marked closed",
    )

    # The fan-out survives: a fresh subscriber is fed normally.
    var r3 = client.get("/agent/events")
    assert_true(r3.status == 200, "re-subscribe after kick → 200")
    _emit_frame("event: probe\ndata: {\"after\":true}\n\n")
    assert_true(
        len(agent_cell()[].subscribers) == 1,
        "fresh subscriber not fed after the kick",
    )




def test_stream_pause_frame() raises:
    """``/agent/stream`` pause surfaces as ``event: approval.paused``.

    The stream handler's pause branch must append the paused frame
    to the subscriber queue — NOT the generic ``event: error`` frame.
    A ``>= 0``→``> 0`` flip on the approval-prefix probe (find == 0:
    the engine raises ``NOVA_APPROVAL_REQUIRED:`` at position 0)
    falls through to the error frame and the client would see a
    failure instead of a HITL pause.
    """
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    _configure(llm_tool)
    agent_cell()[].sse_clear()

    var rs = client.post("/agent/stream", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(rs.status == 200, "stream run → 200, got " + String(rs.status))
    # The stream source is the Response's body_stream: drain it bounded
    # (the queue emits keep-alives once empty, so a plain drain never
    # terminates) and look for the paused frame.
    var src = rs.body_stream.take()
    var cancel = Cancel.never()
    var frames_text = String()
    for _ in range(200):
        var maybe = src.next(cancel)
        if not maybe:
            break
        var chunk = maybe.value().copy()
        for i in range(len(chunk)):
            frames_text += chr(Int(chunk[i]))
        if frames_text.find("event: approval.paused") >= 0:
            break
    assert_true(
        frames_text.find("event: approval.paused") >= 0,
        "stream pause frame, got: " + frames_text,
    )


def test_inflight_dedupe() raises:
    """A second run of the SAME in-flight message must be rejected.

    ``_pause_for_approval`` answers 502 (replay diverged) when
    ``_approval_id_for_message`` finds the pending id. A
    ``found != ""``→``found == ""`` flip in the lookup forgets the
    first pause and the second run mints a duplicate 202 approval.
    """
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    # drop every leftover approval from earlier tests in this
    # process - the dedupe guard sees the whole store
    agent_state_reset()
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    _configure(llm_tool)
    agent_cell()[].sse_clear()


    var r1 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(r1.status == 202, "first pause → 202, got " + String(r1.status))

    # No approve/reject in between: replaying the same message must
    # NOT mint a second approval — it is a 502, not a 202.
    var r2 = client.post("/agent", body=_str_to_bytes('{"message":"add 1 and 2"}'))
    assert_true(
        r2.status == 502,
        "replay while in-flight → 502, got " + String(r2.status) + " body=" + body_text(r2),
    )
    assert_true(
        body_text(r2).find("diverged") >= 0,
        "502 names the replay divergence: " + body_text(r2),
    )




def test_task_row_shape_survives_persistence() raises:
    """``GET /agent/tasks/{id}`` renders every non-empty field.

    ``_task_json`` omits EMPTY fields only — a flip of the
    ``!= ""`` guards to ``== ""`` silently drops ``approval_id``,
    ``content`` and ``error`` from a fully-populated row, and the
    task-poll contract (approval linkage + result/error payload)
    loses its data without any error.
    """
    var tmp = Python.import_module("tempfile")
    var os_mod = Python.import_module("os")
    var mk = tmp.mkstemp(suffix=".sqlite3")
    _ = os_mod.close(Int(py=mk[0]))
    var path = String(py=mk[1])

    var p = AgentPersistence(path)
    persist_save_task(
        p.conn,
        "task-shape",
        "add 1 and 2",
        "completed",
        "appr-shape",
        "the result body",
        "the error body",
    )
    _ = p.close()

    agent_state_reset()
    agent_cell()[].cfg_set("llm_url", "http://127.0.0.1:9/v1")
    agent_cell()[].cfg_set("db_path", path)
    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    var r = client.get("/agent/tasks/task-shape")

    var r404 = client.get("/agent/tasks/task-none")
    assert_true(
        r404.status == 404,
        "unknown task is 404, got " + String(r404.status),
    )
    assert_true(
        body_text(r404).startswith(_E_UNKNOWN_TASK()),
        "unknown task error: " + body_text(r404),
    )
    assert_true(r.status == 200, "task row polled, got " + String(r.status))
    var body = body_text(r)
    assert_true(
        body.find('"approval_id":"appr-shape"') >= 0,
        "row keeps its approval link: " + body,
    )
    assert_true(
        body.find('"content":"the result body"') >= 0,
        "row keeps its result payload",
    )
    assert_true(
        body.find('"error":"the error body"') >= 0,
        "row keeps its error payload",
    )
    _ = os_mod.unlink(path)



def test_persisted_pending_lookup() raises:
    """A persisted pending approval is found by message.

    With no in-memory entry, ``_approval_id_for_message`` falls back
    to the persisted ``pending`` rows and matches by message — a
    ``==``→``!=`` flip in that loop answers \"\" for every persisted
    approval, so the replay guard silently loses its archive.
    """
    var tmp = Python.import_module("tempfile")
    var os_mod = Python.import_module("os")
    var mk = tmp.mkstemp(suffix=".sqlite3")
    _ = os_mod.close(Int(py=mk[0]))
    var path = String(py=mk[1])

    var p = AgentPersistence(path)
    persist_upsert_approval(
        p.conn,
        "appr-persisted",
        "the unique message",
        "bash",
        "{}",
        "call-1",
        "task-1",
        "pending",
        "",
    )
    _ = p.close()

    agent_state_reset()
    agent_cell()[].cfg_set("llm_url", "http://127.0.0.1:9/v1")
    agent_cell()[].cfg_set("db_path", path)
    # nothing in memory: the lookup must reach the persisted row.
    var got = _approval_id_for_message("the unique message")
    assert_true(
        got == "appr-persisted",
        "persisted pending found by message, got " + got,
    )
    var miss = _approval_id_for_message("another message")
    assert_true(miss == "", "unrelated message answers empty")
    _ = os_mod.unlink(path)

def main() raises:
    try:
        test_task_ids_carry_prefix()
        test_stream_gates()
        test_engine_failure_is_502()
        test_sse_token_gate()
        test_db_path_configures_persistence()
        test_agent_hitl()
        print("test_agent_hitl: PASS (approval lifecycle)")
        test_agent_hitl_on_pause()
        print("test_agent_hitl: PASS (on_pause callback)")
        test_agent_hitl_sse_events()
        test_stream_pause_frame()
        test_task_row_shape_survives_persistence()
        test_persisted_pending_lookup()
        test_inflight_dedupe()
        print("test_agent_hitl: PASS (SSE approval event bus)")
        test_agent_event_source()
        print("test_agent_hitl: PASS (AgentEventSource)")
        test_sse_subscriber_leak_cleanup()
        print("test_agent_hitl: PASS (SSE leak cleanup)")
        test_slow_subscriber_is_kicked()
        print("test_agent_hitl: PASS (slow subscriber kicked)")
    except e:
        _stop_servers()
        print("test_agent_hitl: FAIL — " + String(e))
        raise Error("test_agent_hitl FAILED")
    _stop_servers()
