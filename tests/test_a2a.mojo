# ── A2A (Agent-to-Agent) tests ───────────────────────────────────────
# Tests for AgentCard, Task lifecycle, skill management, SSE events,
# and context store.

from std.python import Python, PythonObject
from json.prelude import dumps, loads

from nova.a2a import (
    A2AAgent,
    AgentCard,
    Task,
    TaskStatus,
    Skill,
)


# ── Helpers ─────────────────────────────────────────────────────────


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)

def _assert_equal_int(a: Int, b: Int, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)

def _assert_equal_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)

def _is_none(obj: PythonObject) raises -> Bool:
    return Int(py=Python.int(
        Python.evaluate("lambda o: int(o is None)")(obj)
    )) != 0


def _py_dumps(obj: PythonObject) raises -> String:
    """Serialize a Python object with Python's own json (spacing differs)."""
    return String(Python.import_module("json").dumps(obj))


# ── Tests: TaskStatus ───────────────────────────────────────────────


def test_task_status_values() raises:
    _assert_equal_str(TaskStatus.submitted().value, "submitted", "submitted")
    _assert_equal_str(TaskStatus.working().value, "working", "working")
    _assert_equal_str(TaskStatus.completed().value, "completed", "completed")
    _assert_equal_str(TaskStatus.failed().value, "failed", "failed")
    _assert_equal_str(TaskStatus.cancelled().value, "cancelled", "cancelled")
    _assert_equal_str(TaskStatus.input_required().value, "input-required", "input-required")
    _assert_equal_str(TaskStatus.rejected().value, "rejected", "rejected")
    _assert_equal_str(TaskStatus.auth_required().value, "auth-required", "auth-required")
    print("[OK] test_task_status_values passed")


# ── Tests: AgentCard ────────────────────────────────────────────────


def test_agent_card_create() raises:
    var card = AgentCard(name="nova-agent", url="http://localhost/a2a")
    _assert_equal_str(card.name, "nova-agent", "card name")
    _assert_equal_str(card.url, "http://localhost/a2a", "card url")
    _assert_equal_str(card.version, "1.0.0", "card version")
    _assert_equal_int(len(card.skills), 0, "no skills")
    print("[OK] test_agent_card_create passed")


def test_agent_card_to_json() raises:
    var card = AgentCard(name="test", url="http://localhost/a2a")
    card.description = "A test agent"
    var json_py = card.to_json_py()
    _assert_equal_str(String(json_py["name"]), "test", "json name")
    _assert_equal_str(String(json_py["url"]), "http://localhost/a2a", "json url")
    _assert_equal_str(String(json_py["description"]), "A test agent", "json desc")
    _assert_equal_str(String(json_py["protocolVersion"]), "0.3.0", "protocol version")
    print("[OK] test_agent_card_to_json passed")


# ── Tests: Task ─────────────────────────────────────────────────────


def test_task_create() raises:
    var task = Task(task_id="task-001")
    _assert_equal_str(task.id, "task-001", "task id")
    _assert_equal_str(task.status, "submitted", "initial status")
    _assert_equal_int(len(task.history), 0, "empty history")
    _assert_equal_int(len(task.messages), 0, "empty messages")
    _assert_equal_int(len(task.artifacts), 0, "empty artifacts")
    _assert_true(task.created_at.byte_length() > 0, "has created_at")
    print("[OK] test_task_create passed")


def test_task_to_py() raises:
    var task = Task(task_id="task-001")
    var py = task.to_py()
    _assert_equal_str(String(py["id"]), "task-001", "py id")
    _assert_equal_str(String(py["status"]), "submitted", "py status")
    print("[OK] test_task_to_py passed")


def test_task_to_status_py() raises:
    var task = Task(task_id="task-001")
    var py = task.to_status_py()
    _assert_equal_str(String(py["id"]), "task-001", "status id")
    _assert_equal_str(String(py["status"]), "submitted", "status status")
    print("[OK] test_task_to_status_py passed")


# ── Tests: A2AAgent ─────────────────────────────────────────────────


def test_agent_create() raises:
    var agent = A2AAgent(
        name="nova", url="http://localhost/a2a",
        description="Nova A2A agent",
    )
    _assert_equal_str(agent.card.name, "nova", "agent name")
    _assert_equal_str(agent.card.description, "Nova A2A agent", "agent desc")
    _assert_equal_int(agent.tasks.len(), 0, "no tasks yet")
    print("[OK] test_agent_create passed")


def test_agent_add_skill() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var handler = Python.evaluate("lambda p,t: {'result': 'ok'}")
    agent.add_skill("search", "Search", handler, "Search docs")
    _assert_equal_int(len(agent.card.skills), 1, "1 skill")
    _assert_equal_str(
        String(agent.card.skills[0]["id"]), "search", "skill id",
    )
    _assert_equal_str(
        String(agent.card.skills[0]["name"]), "Search", "skill name",
    )
    print("[OK] test_agent_add_skill passed")


def test_agent_card_json() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var json_py = agent.get_agent_card_json()
    _assert_equal_str(String(json_py["name"]), "nova", "card json name")
    _assert_equal_str(String(json_py["protocolVersion"]), "0.3.0", "proto version")
    print("[OK] test_agent_card_json passed")


# ── Tests: Task lifecycle ──────────────────────────────────────────


def test_task_lifecycle() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")

    # Create task
    var tid = agent.create_task()
    _assert_true(tid.byte_length() > 0, "task id non-empty")

    # Check initial status
    var status = agent.get_task_status(tid)
    _assert_equal_str(status, "submitted", "initial submitted")

    # Update to working
    agent.update_task_status(tid, "working")
    status = agent.get_task_status(tid)
    _assert_equal_str(status, "working", "now working")

    # Update to completed
    agent.update_task_status(tid, "completed")
    status = agent.get_task_status(tid)
    _assert_equal_str(status, "completed", "now completed")

    # Verify task data
    var task = agent.get_task(tid)
    _assert_equal_str(task.id, tid, "task carries its id")
    _assert_true(len(task.history) >= 2, "has history entries")

    print("[OK] test_task_lifecycle passed")


def test_list_tasks() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    _ = agent.create_task()
    _ = agent.create_task()
    _ = agent.create_task()

    var tasks = agent.list_tasks()
    _assert_equal_int(len(tasks), 3, "3 tasks")
    print("[OK] test_list_tasks passed")


def test_task_store_is_mojo() raises:
    """The store is a Mojo cell now, not a Python dict on ``sys`` (V2-13).

    Two things the dict gave are still true — a copy of the agent
    shares one store, and one renderer produces both the document and
    the dict a listener sees.  One thing is no longer true:
    ``get_task`` hands back a copy, so writing to what you got cannot
    move the stored task.  Until 2.0 it returned the stored dict
    itself, which meant every caller was mutating shared state.
    """
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var tid = agent.create_task()

    var twin = agent
    _assert_equal_int(twin.tasks.len(), 1, "a copy shares one store")
    _ = twin.create_task()
    _assert_equal_int(agent.tasks.len(), 2, "a task created by the copy is visible")

    var detached = agent.get_task(tid)
    detached.status = "failed"
    _assert_equal_str(
        agent.get_task_status(tid), "submitted", "the stored task is untouched",
    )

    var rendered = agent.get_task(tid)
    _assert_equal_str(
        dumps(loads(_py_dumps(rendered.to_py()))), rendered.to_json(),
        "one renderer: the dict a listener sees is the served document",
    )
    print("[OK] test_task_store_is_mojo passed")


def test_cancel_task() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var tid = agent.create_task()
    agent.update_task_status(tid, "working")
    agent.cancel_task(tid)
    var status = agent.get_task_status(tid)
    _assert_equal_str(status, "cancelled", "cancelled")
    print("[OK] test_cancel_task passed")


# ── Tests: Artifacts ────────────────────────────────────────────────


def test_add_artifact() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var tid = agent.create_task()

    var data = Python.dict()
    _ = data.__setitem__("content", value=PythonObject("Hello World"))
    agent.add_artifact(tid, "result.txt", data)

    var with_artifact = agent.get_task(tid)
    var artifacts = with_artifact.artifacts.copy()
    _assert_equal_int(len(artifacts), 1, "1 artifact")
    _assert_equal_str(
        String(artifacts[0]["name"].string_value()), "result.txt",
        "artifact name",
    )
    _assert_equal_str(
        String(artifacts[0]["data"]["content"].string_value()), "Hello World",
        "artifact data",
    )
    print("[OK] test_add_artifact passed")


# ── Tests: SSE events ────────────────────────────────────────────────


def test_sse_events() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")

    var events = Python.list()

    # Use Python evaluate to build callable that Python list mutates
    var callback = Python.evaluate(
        "lambda events_list: ("
        "   lambda event_type, data: events_list.append((event_type, data))"
        ")"
    )(events)

    agent.on_event(callback)
    _ = agent.create_task()

    # At least 1 event should have been emitted (task:created)
    _assert_true(len(events) >= 1, "events emitted")
    print("[OK] test_sse_events passed")


# ── Tests: Context store ────────────────────────────────────────────


def test_execute_skill_handler() raises:
    """``execute_skill`` dispatches to the handler registered for a skill.

    The handler lookup read an unbound global name, so which callable a
    skill resolved to depended on what Python happened to have bound
    last — and nothing covered the path, so it never showed up.
    """
    var agent = A2AAgent("nova", "http://localhost/a2a")
    agent.add_skill(
        "echo", "Echo", Python.evaluate("lambda p, t: p.get('q', '')"),
        description="Echo the query",
    )

    var params = Python.dict()
    params[PythonObject("q")] = PythonObject("ping")

    var tid = agent.create_task()
    var result = agent.execute_skill(tid, "echo", params)
    _assert_equal_str(String(result), "ping", "handler result round-trips")
    _assert_equal_str(agent.get_task_status(tid), "completed",
                      "a returning skill completes the task")

    var boom_tid = agent.create_task()
    agent.add_skill("boom", "Boom", Python.evaluate("lambda p, t: 1/0"))
    var raised = False
    try:
        _ = agent.execute_skill(boom_tid, "boom", params)
    except:
        raised = True
    _assert_true(raised, "a raising handler surfaces an error")
    _assert_equal_str(agent.get_task_status(boom_tid), "failed",
                      "a raising handler marks the task failed")

    var unknown = False
    try:
        _ = agent.execute_skill(tid, "nope", params)
    except:
        unknown = True
    _assert_true(unknown, "an unregistered skill id is rejected")

    print("[OK] test_execute_skill_handler passed")


def test_execute_skill_terminal_status() raises:
    """A skill that returns leaves ``completed``; one that asks for more stands.

    Only the agent-backed branch closed the task it was running; a plain
    handler skipped that step, so the task sat in ``working`` with no way
    for a client to tell a finished skill from a hung one.  A handler is
    still allowed to pick its own status — ``input-required`` to ask for
    another round-trip — and that choice is not overwritten.
    """
    var agent = A2AAgent("nova", "http://localhost/a2a")
    agent.add_skill("echo", "Echo", Python.evaluate("lambda p, t: p.get('q', '')"))
    # The handler writes a status onto the task dict it is handed, and
    # that choice is carried back — which is how it moves the task
    # somewhere other than completed.  (Until 2.0 it got the stored dict
    # itself, so its writes landed in our state directly.)
    agent.add_skill(
        "ask",
        "Ask",
        Python.evaluate(
            "lambda p, t: t.update({'status': 'input-required'}) or 'more input'"
        ),
    )

    var params = Python.dict()
    params[PythonObject("q")] = PythonObject("ping")

    var done = agent.create_task()
    _ = agent.execute_skill(done, "echo", params)
    _assert_equal_str(agent.get_task_status(done), "completed",
                      "a returning skill completes the task")
    var finished = agent.get_task(done)
    var hist = finished.history.copy()
    _assert_equal_str(
        String(hist[len(hist) - 1]["status"].string_value()),
        "completed",
        "completed is the last history entry",
    )

    var pending = agent.create_task()
    _ = agent.execute_skill(pending, "ask", params)
    _assert_equal_str(agent.get_task_status(pending), "input-required",
                      "a handler asking for input is not completed")

    print("[OK] test_execute_skill_terminal_status passed")


def test_context_store() raises:
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")

    var data = Python.dict()
    _ = data.__setitem__("key", value=PythonObject("value"))
    agent.set_context("ctx-1", data)

    var retrieved = agent.get_context("ctx-1")
    _assert_true(not _is_none(retrieved), "context exists")
    _assert_equal_str(String(retrieved["key"]), "value", "context value")

    agent.clear_context("ctx-1")
    _assert_true(_is_none(agent.get_context("ctx-1")), "context cleared")
    print("[OK] test_context_store passed")


# ── Tests: SQLite persistence ───────────────────────────────────────


def _rm_db(db: String) raises:
    var py_os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda o,p: o.path.exists(p) and o.remove(p)"
    )(py_os, PythonObject(db))


def test_persistence_reload() raises:
    """Tasks survive a restart via the SQLite store (db_path)."""
    var db = "/tmp/nova_a2a_test_reload.db"
    _rm_db(db)

    var agent = A2AAgent(
        name="nova", url="http://localhost/a2a", db_path=db,
    )
    var tid = agent.create_task()
    agent.update_task_status(tid, "working")
    agent.update_task_status(tid, "completed")
    var data = Python.dict()
    _ = data.__setitem__("content", value=PythonObject("result text"))
    agent.add_artifact(tid, "out.txt", data)

    # Simulate a restart: fresh agent on the same db file
    var agent2 = A2AAgent(name="nova", url="http://localhost/a2a", db_path=db)
    _assert_equal_int(agent2.tasks.len(), 1, "task restored")
    _assert_equal_str(agent2.get_task_status(tid), "completed", "status restored")
    var restored = agent2.get_task(tid)
    _assert_equal_int(len(restored.history), 2, "history restored")
    _assert_equal_int(len(restored.artifacts), 1, "artifact restored")
    _assert_equal_str(
        String(restored.artifacts[0]["name"].string_value()), "out.txt",
        "artifact name",
    )
    _assert_equal_str(
        String(restored.artifacts[0]["data"]["content"].string_value()),
        "result text", "artifact data",
    )

    _rm_db(db)
    print("[OK] test_persistence_reload passed")


def test_persistence_delete() raises:
    """Delete removes a task from memory and the SQLite store."""
    var db = "/tmp/nova_a2a_test_delete.db"
    _rm_db(db)

    var agent = A2AAgent(name="nova", url="http://localhost/a2a", db_path=db)
    var tid = agent.create_task()
    _assert_equal_int(agent.persisted_count(), 1, "1 row persisted")

    agent.delete_task(tid)
    _assert_equal_int(agent.tasks.len(), 0, "memory empty after delete")
    _assert_equal_int(agent.persisted_count(), 0, "store empty after delete")

    _rm_db(db)
    print("[OK] test_persistence_delete passed")


def test_persistence_clear() raises:
    """Clear wipes memory and the SQLite store."""
    var db = "/tmp/nova_a2a_test_clear.db"
    _rm_db(db)

    var agent = A2AAgent(name="nova", url="http://localhost/a2a", db_path=db)
    _ = agent.create_task()
    _ = agent.create_task()
    _assert_equal_int(agent.persisted_count(), 2, "2 rows persisted")

    var n = agent.clear_tasks()
    _assert_equal_int(n, 2, "removed 2 tasks")
    _assert_equal_int(agent.tasks.len(), 0, "memory empty after clear")
    _assert_equal_int(agent.persisted_count(), 0, "store empty after clear")

    _rm_db(db)
    print("[OK] test_persistence_clear passed")


def test_status_value_and_task_ids() raises:
    """``Task.to_status_value`` / ``TaskTable.task_ids`` had no caller.

    Every wire path renders tasks through ``to_value``/``to_json``,
    and id enumeration goes through ``order`` directly — these two
    public API members never executed.  ``to_status_value`` is the
    "minimal representation" contract (id + status only — no
    history/messages/artifacts keys), and ``task_ids`` is the
    insertion-order view the store's dict used to give for free.
    """
    var task = Task(task_id="task-042")
    task.status = "working"
    _ = task.record_history("working")
    var sv = task.to_status_value()
    _assert_equal_str(String(sv["id"].string_value()), "task-042",
        "the status value carries the id")
    _assert_equal_str(String(sv["status"].string_value()), "working",
        "the status value carries the current status")
    _assert_equal_int(len(sv.object_keys()), 2,
        "minimal: exactly id and status, nothing else")

    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var a = agent.create_task()
    var b = agent.create_task()
    var ids = agent.tasks.task_ids()
    _assert_equal_int(len(ids), 2, "both ids enumerate")
    _assert_equal_str(ids[0], a, "insertion order: the first id first")
    _assert_equal_str(ids[1], b, "insertion order: the second id second")
    _ = agent.tasks.remove(a)
    _assert_equal_str(agent.tasks.task_ids()[0], b,
        "removal compacts the order list")
    print("[OK] test_status_value_and_task_ids passed")

def test_a2a_error_messages() raises:
    """Ghost lookups and terminal cancels name their fault."""
    var agent = A2AAgent(name="nova", url="http://localhost/a2a")
    var caught = False
    var msg = ""
    try:
        _ = agent.get_task("ghost")
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Task not found: "),
                 "get_task names the missing task: " + msg)
    caught = False
    try:
        agent.cancel_task("ghost")
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Task not found: "),
                 "cancel_task names the missing task: " + msg)
    caught = False
    try:
        agent.delete_task("ghost")
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Task not found: "),
                 "delete_task names the missing task: " + msg)
    var tid = agent.create_task()
    _assert_true(tid.startswith("task-"), "task ids carry the prefix")
    agent.update_task_status(tid, "completed")
    caught = False
    try:
        agent.cancel_task(tid)
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Cannot cancel task in terminal state: "),
                 "a terminal task refuses cancel: " + msg)
    var t2 = agent.create_task()
    caught = False
    try:
        _ = agent.execute_skill(t2, "ghost-skill", Python.dict())
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Skill not found: "),
                 "execute_skill names the missing skill: " + msg)
    caught = False
    try:
        _ = agent.execute_skill("ghost-task", "any-skill", Python.dict())
    except e:
        caught = True
        msg = String(e)
    _assert_true(caught and msg.startswith("Task not found: "),
                 "execute_skill names the missing task: " + msg)


def main() raises:
    test_a2a_error_messages()
    print("=== A2A Tests ===")
    print()
    test_task_status_values()
    test_agent_card_create()
    test_agent_card_to_json()
    test_status_value_and_task_ids()
    test_task_create()
    test_task_to_py()
    test_task_to_status_py()
    test_agent_create()
    test_agent_add_skill()
    test_agent_card_json()
    test_task_lifecycle()
    test_list_tasks()
    test_task_store_is_mojo()
    test_cancel_task()
    test_add_artifact()
    test_sse_events()
    test_execute_skill_handler()
    test_execute_skill_terminal_status()
    test_context_store()
    test_persistence_reload()
    test_persistence_delete()
    test_persistence_clear()
    print()
    print("-" * 60)
    print("ALL A2A TESTS PASSED (21/21)")
