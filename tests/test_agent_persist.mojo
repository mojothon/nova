"""SQLite persistence tests for the /agent surface (src/nova/agent).

Spawns the same two mock servers as test_agent_hitl.mojo and drives the
HTTP surface through Nova's in-process TestClient, but with
``agent_init(..., db_path=<tmp db>)`` so the HITL state is durable:

- approvals survive a simulated restart (lazy recovery from SQLite)
- every POST /agent run is recorded as a task (GET /agent/tasks)
- SSE event history is replayed to a fresh subscriber after a restart

A "restart" is simulated in-process by resetting ``sys._nova_agent`` /
``sys._nova_agent_approvals`` to empty dicts (fresh-process semantics)
and re-running ``agent_init`` against the same db file.
"""

from std.collections import List
from std.python import Python, PythonObject
from json.prelude import loads

from nova.app import Nova
from nova.agent import Agent, agent_init, register_agent
from nova.agent.store import (
    persist_delete_session,
    persist_load_session,
    AgentPersistence,
    persist_append_event,
    persist_link_task_approval,
    persist_list_sessions,
    persist_list_tasks,
    persist_load_events,
    persist_load_pending,
    persist_save_session,
    persist_save_task,
    persist_load_pipeline_run,
    persist_list_pipeline_runs,
    persist_save_pipeline_run,
    persist_update_pipeline_run,
)
from nova.agent.agent import _str_to_bytes
from nova.agent.http_state import agent_cell
from nova.agent.state_cell import agent_state_reset
from nova.mcp.client import McpClient
from nova.testing.client import TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers (mirror test_agent_hitl.mojo)
# ══════════════════════════════════════════════════════════════════════════════


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(
        sys, PythonObject(key)
    )


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(
        sys, PythonObject(key)
    )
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
    var key = "_nova_agent_persist_llm_" + mode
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
    suffixes.append("_nova_agent_persist_llm_tool_proc")
    for suffix in suffixes:
        if _has_sys(suffix):
            var proc = _get_sys(suffix)
            Python.evaluate("lambda p: p.terminate()")(proc)


def _reset_stores() raises:
    """Simulate a restart: a fresh in-process store.

    The store is one Mojo cell per process now, so "restart" is the
    cell's own reset rather than two ``sys`` dicts being replaced.
    """
    agent_state_reset()


def _subscribers() raises -> PythonObject:
    """Live subscriber dicts (a Mojo list on the agent cell now)."""
    var py = Python.list()
    var n_subs = len(agent_cell()[].subscribers)
    for i in range(n_subs):
        _ = py.append(agent_cell()[].subscribers[i])
    return py


def _remove_if_exists(path: String) raises:
    Python.evaluate(
        "lambda p: __import__('os').remove(p)"
        " if __import__('os').path.exists(p) else None"
    )(PythonObject(path))


def _build_agent(llm_url: String) raises -> Agent:
    var agent = Agent(
        llm_url=llm_url, model="mock-gpt", max_turns=8, timeout_ms=8_000
    )
    var mcp = McpClient("http://127.0.0.1:" + String(_mcp_port()) + "/mcp")
    agent.add_mcp(mcp)
    return agent^


def _json_field(text: String, key: String) raises -> String:
    var val = loads(text)
    return val[key].string_value()


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_agent_persist_approval_recovery() raises:
    """A pending approval survives a restart (lazy SQLite recovery)."""
    _reset_stores()
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var db = "/tmp/nova_persist_approval.db"
    _remove_if_exists(db)

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    agent_init(_build_agent(llm_tool), require_approval=True, db_path=db)

    # 1. Run pauses → 202 carrying both approval_id and task_id.
    var r1 = client.post(
        "/agent", body=_str_to_bytes('{"message":"add 1 and 2"}')
    )
    assert_true(r1.status == 202, "run pauses → 202, got " + String(r1.status))
    var t1 = body_text(r1)
    assert_true(
        t1.find('"task_id":"task-') >= 0, "202 carries a task_id: " + t1
    )
    var aid1 = _json_field(t1, "approval_id")

    # 2. Simulate a restart: fresh stores + re-init against the same db.
    _reset_stores()
    var app2 = Nova()
    register_agent(app2)
    var client2 = TestClient.from_app(app2)
    agent_init(_build_agent(llm_tool), require_approval=True, db_path=db)

    # 3. The approval is recovered from SQLite → poll shows pending.
    var rs = client2.get("/agent/" + aid1)
    assert_true(
        rs.status == 200, "recovered status → 200, got " + String(rs.status)
    )
    var ts = body_text(rs)
    assert_true(
        ts.find('"status":"pending"') >= 0,
        "recovered approval is pending: " + ts,
    )

    # 4. Approving the recovered approval replays and completes.
    var ra = client2.post("/agent/" + aid1 + "/approve")
    assert_true(
        ra.status == 200, "recovered approve → 200, got " + String(ra.status)
    )
    var ta = body_text(ra)
    assert_true(ta.find('"status":"completed"') >= 0, "completed: " + ta)
    assert_true(
        ta.find('"content":"The sum of 1 and 2 is 3."') >= 0,
        "answer echoed: " + ta,
    )

    # 5. Status now completed; double decision → 409.
    var rs2 = client2.get("/agent/" + aid1)
    assert_true(
        body_text(rs2).find('"status":"completed"') >= 0,
        "completed after approve",
    )
    var rd = client2.post("/agent/" + aid1 + "/approve")
    assert_true(
        rd.status == 409,
        "re-approve after recovery → 409, got " + String(rd.status),
    )


def test_agent_persist_task_records() raises:
    """Every run is recorded; GET /agent/tasks poll the lifecycle."""
    _reset_stores()
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var db = "/tmp/nova_persist_tasks.db"
    _remove_if_exists(db)

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)

    # 1. Without db_path → /agent/tasks answers 503.
    agent_init(_build_agent(llm_tool), require_approval=True)
    var rt = client.get("/agent/tasks")
    assert_true(
        rt.status == 503,
        "tasks w/o persistence → 503, got " + String(rt.status),
    )

    # 2. Configure persistence; run → 202; task recorded awaiting_approval.
    agent_init(_build_agent(llm_tool), require_approval=True, db_path=db)
    var r1 = client.post(
        "/agent", body=_str_to_bytes('{"message":"add 1 and 2"}')
    )
    assert_true(r1.status == 202, "run pauses → 202, got " + String(r1.status))
    var t1 = body_text(r1)
    var task_id = _json_field(t1, "task_id")
    var aid1 = _json_field(t1, "approval_id")
    assert_true(task_id.startswith("task-"), "task id minted: " + t1)

    # 3. GET /agent/tasks/{task_id} → awaiting_approval + approval link.
    var rt2 = client.get("/agent/tasks/" + task_id)
    assert_true(rt2.status == 200, "task → 200, got " + String(rt2.status))
    var tt = body_text(rt2)
    assert_true(tt.find('"status":"awaiting_approval"') >= 0, "awaiting: " + tt)
    assert_true(tt.find('"approval_id":"' + aid1) >= 0, "approval link: " + tt)

    # 4. Approve → the linked task completes with the answer content.
    var ra = client.post("/agent/" + aid1 + "/approve")
    assert_true(ra.status == 200, "approve → 200, got " + String(ra.status))
    var rt3 = client.get("/agent/tasks/" + task_id)
    var tt3 = body_text(rt3)
    assert_true(tt3.find('"status":"completed"') >= 0, "task completed: " + tt3)
    assert_true(
        tt3.find('"content":"The sum of 1 and 2 is 3."') >= 0,
        "task carries the answer: " + tt3,
    )

    # 5. GET /agent/tasks lists it.
    var rl = client.get("/agent/tasks")
    assert_true(rl.status == 200, "list → 200, got " + String(rl.status))
    assert_true(body_text(rl).find(task_id) >= 0, "list includes the task")

    # 6. Unknown task → 404.
    var r404 = client.get("/agent/tasks/task-nonexistent")
    assert_true(
        r404.status == 404, "unknown task → 404, got " + String(r404.status)
    )


def test_agent_persist_sse_replay() raises:
    """SSE history is replayed from SQLite after a restart."""
    _reset_stores()
    _start_mcp_server()
    var llm_tool = _start_llm_server("tool")
    var db = "/tmp/nova_persist_sse.db"
    _remove_if_exists(db)

    var app = Nova()
    register_agent(app)
    var client = TestClient.from_app(app)
    agent_init(_build_agent(llm_tool), require_approval=True, db_path=db)

    # Publish a paused event (persisted to SQLite).
    var r1 = client.post(
        "/agent", body=_str_to_bytes('{"message":"add 1 and 2"}')
    )
    assert_true(r1.status == 202, "run pauses → 202, got " + String(r1.status))
    var aid1 = _json_field(body_text(r1), "approval_id")

    # Simulate a restart: fresh stores + a fresh subscriber.
    _reset_stores()
    var app2 = Nova()
    register_agent(app2)
    var client2 = TestClient.from_app(app2)
    agent_init(_build_agent(llm_tool), require_approval=True, db_path=db)

    var r2 = client2.get("/agent/events")
    assert_true(r2.status == 200, "events → 200, got " + String(r2.status))
    var subs = _subscribers()
    assert_true(len(subs) == 1, "one subscriber, got " + String(len(subs)))
    var q0 = Python.evaluate("lambda s: s[0]['queue']")(subs)
    var n = Int(py=Python.evaluate("lambda q: len(q)")(q0))
    assert_true(n >= 1, "history replayed from SQLite, got " + String(n))
    var h0 = String(Python.evaluate("lambda q: q[0]")(q0))
    assert_true(h0.find("event: approval.paused") >= 0, "paused frame: " + h0)
    assert_true(h0.find('"approval_id":"' + aid1) >= 0, "names the id: " + h0)


def test_persist_load_events_window() raises:
    """``persist_load_events`` takes the NEWEST *limit* frames, in order.

    The subscriber replay used to ``SELECT`` the whole ``agent_events``
    table — on a long-lived agent that is every frame ever published,
    loaded into memory only for the front to be truncated by the
    subscriber queue's ``maxlen``.  The window is sized by the caller to
    the queue capacity: loading more than the queue can hold was pure
    waste, and it was the only thing between a restart and a full-table
    scan.
    """
    var store = AgentPersistence("/tmp/nova_persist_window.db")
    var conn = store.conn
    _ = conn.execute("DELETE FROM agent_events")
    for i in range(15):
        persist_append_event(conn, "frame-" + String(i))
    var everything = persist_load_events(conn)
    assert_true(
        Int(py=everything.__len__()) == 15,
        "no window must return the whole table",
    )
    # The unbounded read walks rows in publish order: the ASC query must
    # NOT be re-reversed, so the first row is the oldest frame.
    assert_true(
        String(everything.__getitem__(0)) == "frame-0",
        "no-window load preserves publish order, got head: "
        + String(everything.__getitem__(0)),
    )
    var window = persist_load_events(conn, 10)
    assert_true(Int(py=window.__len__()) == 10, "window did not cap the load")
    assert_true(
        String(window.__getitem__(0)) == "frame-5",
        "window did not drop the oldest frames",
    )
    assert_true(
        String(window.__getitem__(9)) == "frame-14",
        "window did not preserve publish order",
    )


def test_pipeline_persist_roundtrip() raises:
    """The six pipeline/approval persistence helpers, end to end.

    Zero test referenced these before; they back the run-history
    endpoint and the HITL approval linkage, and Mojo does not check
    zero-reference method bodies.
    """
    var db = "/tmp/nova_persist_pipeline_roundtrip.db"
    var rm = Python.import_module("os").remove
    try:
        _ = rm(db)
    except:
        pass
    var store = AgentPersistence(db)
    var conn = store.conn

    # save → terminal update → load
    persist_save_pipeline_run(
        conn, "run-1", "deploy", "in-1", "2026-01-01T00:00:00"
    )
    persist_update_pipeline_run(
        conn, "run-1", "completed", "out-1", "", "2026-01-01T00:01:00"
    )
    var rec = persist_load_pipeline_run(conn, "run-1")
    assert_true(
        String(rec["status"]) == "completed"
        and String(rec["output"]) == "out-1",
        "terminal update not persisted: " + String(rec),
    )

    # unknown run → None
    var missing = persist_load_pipeline_run(conn, "nope")
    assert_true(
        Int(py=Python.evaluate("lambda v: v is None")(missing)) == 1,
        "unknown run should load as None",
    )

    # list: newest first, honour the limit
    persist_save_pipeline_run(
        conn, "run-2", "deploy", "in-2", "2026-01-02T00:00:00"
    )
    var runs = persist_list_pipeline_runs(conn, "deploy", 1)
    assert_true(
        Int(py=Python.int(runs.__len__())) == 1
        and String(runs[0]["run_id"]) == "run-2",
        "list should return only the newest run",
    )

    # approval linkage: seed a task and a pending approval, link,
    # then confirm both the link and the pending listing.
    _ = conn.execute(
        (
            "INSERT INTO agent_tasks (task_id, message, status, approval_id,"
            " content, error, created_at, updated_at) VALUES ('task-9', 'hi',"
            " 'running', '', '', '', '2026-01-01T00:00:00',"
            " '2026-01-01T00:00:00')"
        ),
        Python.list(),
    )
    _ = conn.execute(
        (
            "INSERT INTO agent_approvals (approval_id, message, tool_name,"
            " tool_args, tool_call_id, task_id, status, decided, created_at)"
            " VALUES ('ap-1', 'run x', 'bash', '{}', 'call-1', 'task-9',"
            " 'pending', '', '2026-01-01T00:00:00')"
        ),
        Python.list(),
    )
    persist_link_task_approval(conn, "task-9", "ap-1")
    var linked = conn.execute(
        (
            "SELECT approval_id, updated_at FROM agent_tasks WHERE task_id ="
            " 'task-9'"
        ),
        Python.list(),
    ).fetchone()
    assert_true(
        String(linked[0]) == "ap-1"
        and String(linked[1]) != "2026-01-01T00:00:00",
        "link should set approval_id and bump updated_at",
    )
    var pending = persist_load_pending(conn)
    var pending_ids = Python.evaluate(
        'lambda l: [r["approval_id"] for r in l]'
    )(pending)
    assert_true(
        Int(py=Python.evaluate('lambda l: "ap-1" in l')(pending_ids)) == 1,
        "pending approval missing from persist_load_pending",
    )
    _ = conn.close()
    try:
        _ = rm(db)
    except:
        pass


def test_persist_list_order_and_limit() raises:
    """The persist_list_tasks / persist_list_sessions pair: newest first, limit held.

    Both list functions promise ``ORDER BY ... DESC LIMIT``, and neither
    was ever tested directly: tasks went through the HTTP handler (one
    task, a limit big enough to be irrelevant) and sessions through a
    single-row ``list(10)``.  A dropped ``DESC`` silently returns the
    oldest row first; a dropped ``LIMIT`` returns the whole table.  The
    upsert paths must also bump ``updated_at`` — otherwise a re-saved
    older session never resurfaces at the top of the list.
    """
    var store = AgentPersistence("/tmp/nova_persist_list.db")
    var conn = store.conn
    _ = conn.execute("DELETE FROM agent_tasks")
    _ = conn.execute("DELETE FROM agent_sessions")

    # 1. tasks: newest first, limit held.
    persist_save_task(conn, "task-1", "m1", "running", "", "", "")
    persist_save_task(conn, "task-2", "m2", "running", "", "", "")
    var one = persist_list_tasks(conn, 1)
    assert_true(Int(py=one.__len__()) == 1, "limit must cap the task list")
    assert_true(
        String(one.__getitem__(0)["task_id"]) == "task-2",
        "the newest task must come first",
    )
    var both = persist_list_tasks(conn, 10)
    assert_true(Int(py=both.__len__()) == 2, "no limit truncation")
    assert_true(
        String(both.__getitem__(1)["task_id"]) == "task-1",
        "the older task must come second",
    )

    # 2. sessions: ordering by updated_at, limit held, upsert bumps it.
    var t0 = String(
        Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
    )
    persist_save_session(conn, "s-old", "old", "[]", 100, t0)
    persist_save_session(conn, "s-new", "new", "[]", 100, t0)
    var s1 = persist_list_sessions(conn, 1)
    assert_true(Int(py=s1.__len__()) == 1, "limit must cap the session list")
    assert_true(
        String(s1.__getitem__(0)["session_id"]) == "s-new",
        "the most recently updated session must come first",
    )
    # re-save the older one: its updated_at bumps, so it resurfaces on top.
    persist_save_session(conn, "s-old", "old-2", "[]", 100, t0)
    var s2 = persist_list_sessions(conn, 1)
    assert_true(
        String(s2.__getitem__(0)["session_id"]) == "s-old",
        "an upsert must bump updated_at and resurface the row",
    )
    assert_true(
        String(s2.__getitem__(0)["title"]) == "old-2",
        "the upsert must carry the new column values",
    )
    store.close()


def test_persist_delete_session_roundtrip() raises:
    """A deleted session disappears from the store."""
    var p = AgentPersistence("/tmp/nova-mut-persist.db")
    var t0 = String(
        Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()",
        )(),
    )
    persist_save_session(p.conn, "sess-del", "del", "[]", 100, t0)
    persist_delete_session(p.conn, "sess-del")
    var loaded = persist_load_session(p.conn, "sess-del")
    assert_true(
        Int(py=Python.evaluate("lambda o: int(o is None)")(loaded)) == 1,
        "a deleted session must not reload",
    )


def main() raises:
    test_persist_delete_session_roundtrip()
    try:
        test_persist_load_events_window()
        print("test_agent_persist: PASS (load window)")
        test_agent_persist_approval_recovery()
        print("test_agent_persist: PASS (approval restart recovery)")
        test_agent_persist_task_records()
        print("test_agent_persist: PASS (task records + /agent/tasks)")
        test_agent_persist_sse_replay()
        test_pipeline_persist_roundtrip()
        test_persist_list_order_and_limit()
        print("test_agent_persist: PASS (pipeline persist roundtrip)")
        print("test_agent_persist: PASS (SSE history replay)")
    except e:
        _stop_servers()
        print("test_agent_persist: FAIL — " + String(e))
        raise Error("test_agent_persist FAILED")
    _stop_servers()
