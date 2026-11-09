# ── A2A HTTP surface (framework-internal wiring) ─────────────────────
# Routes the A2A agent's wire contract on a Nova app:
#
#     GET  {path}/card               -> AgentCard JSON
#     POST {path}/tasks              -> {"message": ...} -> {"task_id", "status"}
#     GET  {path}/tasks/{id}         -> full task JSON
#     POST {path}/tasks/{id}/message -> append message, echo task JSON
#     GET  {path}/tasks/{id}/stream  -> SSE event stream (data: lines)
#
# Route handlers are module-level ``raises thin`` functions that read the
# mounted agent's card and db_path from a module-global Python dict; the
# task store is reached through the address of the agent's own cell, so
# handlers share it instead of copying it.  A2AAgent.mount() in types.mojo
# publishes those and calls a2a_mount() below.

from std.memory import Pointer
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import dumps, loads

from nova.a2a.types import Task, TaskTable
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.core.uuid import uuid_v4_hex
from nova.http.responses import Response
from nova.http.responses import json as _json_response
from nova.http.responses import text as _text_response


# ── Module-global store ─────────────────────────────────────────────


def _a2a_store() raises -> PythonObject:
    """Global Python dict holding the mounted agent's state."""
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    if Int(py=Python.int(b.hasattr(sys, "_nova_a2a_http"))) == 0:
        _ = sys.__setattr__("_nova_a2a_http", Python.dict())
    return sys.__getattribute__("_nova_a2a_http")


def _a2a_inst() raises -> PythonObject:
    """The mounted agent state dict (``{}`` before any mount)."""
    return _a2a_store().get(PythonObject("instance"), Python.dict())


def _a2a_dumps(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var py_json = Python.import_module("json")
    return String(py_json.dumps(obj))


def _a2a_table() raises -> TaskTable:
    """The mounted agent's task store.

    ``A2AAgent.mount`` published the address of the cell it owns, so a
    task created here is a task ``list_tasks()`` returns.  With no agent
    mounted there is no address yet and a fresh empty table stands in,
    which is what the ``{}`` snapshot used to be.
    """
    var inst = _a2a_inst()
    var address = Int(
        py=Python.int(inst.get(PythonObject("tasks_ptr"), PythonObject(0)))
    )
    if address == 0:
        var fresh = TaskTable()
        return fresh^
    return TaskTable(
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=address)
    )


def _a2a_has_key(obj: Value, key: String) raises -> Bool:
    """True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _a2a_message_from_body(body: Value, fallback: String) raises -> String:
    """Extract ``message`` from a JSON body, else *fallback*."""
    if _a2a_has_key(body, "message"):
        return String(body["message"].string_value())
    return fallback


# ── Task lifecycle helpers ──────────────────────────────────────────
#
# Every part of a task below is a ``json.Value``: the store is Mojo
# (see :class:`nova.a2a.types.TaskTable`), so a lifecycle step appends
# to a list rather than crossing into CPython.


def _a2a_new_task(mut table: TaskTable, message: String) raises -> String:
    """Create a working task carrying the user's first turn; its id."""
    var tid = "task-" + uuid_v4_hex()[byte=0:12]
    var task = Task(task_id=tid)
    task.status = "working"
    task.record_history("submitted")
    task.record_history("working")
    task.record_message("user", message)
    table.put(task^)
    return tid


def _a2a_complete(mut table: TaskTable, task_id: String, message: String) raises:
    """Mark *task_id* completed and attach a text artifact + agent reply."""
    var task = table.get(task_id)
    task.status = "completed"
    task.record_history("completed")
    var artifact = loads("{}")
    artifact.set("name", Value("result"))
    var parts = loads("[]")
    var part = loads("{}")
    part.set("text", Value("Result for: " + message))
    parts.append(part)
    artifact.set("parts", parts)
    task.artifacts.append(artifact^)
    task.record_message("agent", "Done: " + message)
    table.put(task^)


# ── Route handlers ──────────────────────────────────────────────────


def _a2a_handler_card(req: NovaRequest) raises -> Response:
    """GET {path}/card -> AgentCard JSON."""
    var inst = _a2a_inst()
    var card = inst.get(PythonObject("card"), Python.dict())
    return _json_response(_a2a_dumps(card), 200)


def _a2a_handler_create(req: NovaRequest) raises -> Response:
    """POST {path}/tasks with {"message": ...} -> {"task_id", "status"}."""
    var table = _a2a_table()
    var message = "default"
    try:
        var body = loads(req.body_text())
        message = _a2a_message_from_body(body, "default")
    except e:
        # A malformed body used to mint a "default" task and answer
        # 200 completed — the caller's JSON error vanished entirely.
        # Missing ``message`` stays lenient (see
        # :func:`_a2a_message_from_body`); an unparsable body is a
        # client bug and gets the 400 every other handler gives.
        Python.import_module("sys").stderr.write(
            "nova.a2a: malformed request body (" + String(e) + ")\n"
        )
        return _json_response('{"error": "malformed request body"}', 400)
    var tid = _a2a_new_task(table, message)
    _a2a_complete(table, tid, message)
    # Wire-only: this reply is built from scratch every request and never
    # doubles as storage, so it is a json.Value rather than a dict. See
    # V2-13 in docs/plans/roadmap-v2.md — switching the container here
    # changes no data any caller can see.
    var out = loads("{}")
    out.set("task_id", Value(tid))
    out.set("status", Value("completed"))
    return _json_response(dumps(out), 200)


def _a2a_handler_task(req: NovaRequest) raises -> Response:
    """GET {path}/tasks/{id} -> full task JSON."""
    var table = _a2a_table()
    var tid = req.param("id")
    if not table.has(tid):
        return _json_response("{\"error\": \"task not found\"}", 404)
    return _json_response(table.get(tid).to_json(), 200)


def _a2a_handler_message(req: NovaRequest) raises -> Response:
    """POST {path}/tasks/{id}/message -> echo the updated task JSON."""
    var table = _a2a_table()
    var tid = req.param("id")
    if not table.has(tid):
        return _json_response("{\"error\": \"task not found\"}", 404)
    var text_msg = "ping"
    try:
        var body = loads(req.body_text())
        text_msg = _a2a_message_from_body(body, "ping")
    except e:
        Python.import_module("sys").stderr.write(
            "nova.a2a: malformed request body (" + String(e) + ")\n"
        )
        return _json_response('{"error": "malformed request body"}', 400)
    var task = table.get(tid)
    task.record_history("working")
    task.record_message("user", text_msg)
    table.put(task^)
    _a2a_complete(table, tid, text_msg)
    return _json_response(table.get(tid).to_json(), 200)


def _a2a_handler_stream(req: NovaRequest) raises -> Response:
    """GET {path}/tasks/{id}/stream -> SSE event stream.

    Replays the task's lifecycle as ``data: {...}`` events (task:created,
    task:status for every history entry, task:artifact per artifact, then
    task:completed) and closes — a single request yields the whole
    sequence, which is what A2AClient.stream_task() consumes.
    """
    var table = _a2a_table()
    var tid = req.param("id")
    if not table.has(tid):
        return _json_response("{\"error\": \"task not found\"}", 404)
    var task = table.get(tid)
    # Every frame below is wire-only: built from scratch for this request,
    # handed to nobody, and read back by no one. They are json.Values, and
    # so is what they are built from now — see V2-13 in
    # docs/plans/roadmap-v2.md. The artifact frame used to be the one that
    # came out of Python storage by serialization; the store is Mojo, so
    # it rides along as the value it already is.
    var buf = ""
    var ev0 = loads("{}")
    ev0.set("type", Value("task:created"))
    ev0.set("taskId", Value(tid))
    buf += "data: " + dumps(ev0) + "\n\n"
    for i in range(len(task.history)):
        var ev2 = loads("{}")
        ev2.set("type", Value("task:status"))
        ev2.set("taskId", Value(tid))
        ev2.set(
            "status", Value(String(task.history[i]["status"].string_value()))
        )
        buf += "data: " + dumps(ev2) + "\n\n"
    for j in range(len(task.artifacts)):
        var ev3 = loads("{}")
        ev3.set("type", Value("task:artifact"))
        ev3.set("taskId", Value(tid))
        ev3.set("artifact", task.artifacts[j])
        buf += "data: " + dumps(ev3) + "\n\n"
    var ev4 = loads("{}")
    ev4.set("type", Value("task:completed"))
    ev4.set("taskId", Value(tid))
    buf += "data: " + dumps(ev4) + "\n\n"
    var resp = _text_response(buf, 200)
    resp.headers.set("Content-Type", "text/event-stream; charset=utf-8")
    return resp^


# ── Mounting ────────────────────────────────────────────────────────


def a2a_mount(agent_py: PythonObject, mut app: Nova, path: String) raises:
    """Register the A2A HTTP surface on *app* under *path*.

    *agent_py* is the state snapshot produced by ``A2AAgent.mount()``
    (card/tasks_ptr/db_path keys).  Handlers operate on that snapshot.
    ``tasks_ptr`` is the address of the agent's :class:`TaskTable` cell,
    so the tasks requests see are the agent's own — what sharing the
    task dict used to do, without the dict.
    """
    var store = _a2a_store()
    _ = store.__setitem__("instance", value=agent_py)
    var base = path
    if base.endswith("/"):
        base = String(base[byte=0:base.byte_length() - 1]).copy()
    app.get(base + "/card", _a2a_handler_card)
    app.post(base + "/tasks", _a2a_handler_create)
    app.get(base + "/tasks/{id}", _a2a_handler_task)
    app.post(base + "/tasks/{id}/message", _a2a_handler_message)
    app.get(base + "/tasks/{id}/stream", _a2a_handler_stream)
    # Standard discovery endpoint (protocol-fixed path, independent of
    # mount path).  Only one AgentCard can exist per origin, so the
    # most recently mounted agent wins.
    app.get("/.well-known/agent-card.json", _a2a_handler_card)
