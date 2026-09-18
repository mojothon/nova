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
# mounted agent's state snapshot from a module-global Python dict; no Mojo
# object crosses the request boundary, so the surface is single-threaded
# safe and cheap to reason about.  A2AAgent.mount() in types.mojo takes the
# snapshot and calls a2a_mount() below.

from std.python import Python, PythonObject
from json.value import Value
from json.prelude import dumps, loads

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http.responses import Response
from nova.http.responses import json as _json_response
from nova.http.responses import text as _text_response


# ── Module-global store ─────────────────────────────────────────────


def _a2a_store() raises -> PythonObject:
    """Global Python dict holding the mounted agent's state."""
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s: int(hasattr(s, '_nova_a2a_http'))")(
        sys
    )
    if Int(py=has) == 0:
        Python.evaluate("lambda s: s.__setattr__('_nova_a2a_http', {})")(
            sys
        )
    return Python.evaluate(
        "lambda s: s.__getattribute__('_nova_a2a_http')"
    )(sys)


def _a2a_inst() raises -> PythonObject:
    """The mounted agent state dict (``{}`` before any mount)."""
    return Python.evaluate("lambda s: s.get('instance', {})")(_a2a_store())


def _a2a_dumps(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var py_json = Python.import_module("json")
    return String(Python.evaluate("lambda j,o: j.dumps(o)")(py_json, obj))


def _a2a_now() raises -> PythonObject:
    """Current UTC-aware ISO timestamp as a Python str."""
    return Python.evaluate(
        "lambda: __import__('datetime').datetime.now().isoformat()"
    )()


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


# ── Task lifecycle helpers (pure Python dict operations) ────────────


def _a2a_new_task(tasks: PythonObject, message: String) raises -> String:
    """Create a working task in *tasks*; return its id."""
    var py_uuid = Python.import_module("uuid")
    var tid = "task-" + String(py_uuid.uuid4().hex[:12])
    var task = Python.dict()
    _ = task.__setitem__("id", value=PythonObject(tid))
    _ = task.__setitem__("status", value=PythonObject("working"))
    _ = task.__setitem__("contextId", value=PythonObject(""))
    var ts = _a2a_now()
    _ = task.__setitem__("createdAt", value=ts)
    var hist = Python.list()
    var h1 = Python.dict()
    _ = h1.__setitem__("status", value=PythonObject("submitted"))
    _ = h1.__setitem__("timestamp", value=ts)
    _ = hist.append(h1)
    var h2 = Python.dict()
    _ = h2.__setitem__("status", value=PythonObject("working"))
    _ = h2.__setitem__("timestamp", value=ts)
    _ = hist.append(h2)
    _ = task.__setitem__("history", value=hist)
    var msgs = Python.list()
    var m1 = Python.dict()
    _ = m1.__setitem__("role", value=PythonObject("user"))
    _ = m1.__setitem__("content", value=PythonObject(message))
    _ = msgs.append(m1)
    _ = task.__setitem__("messages", value=msgs)
    _ = task.__setitem__("artifacts", value=Python.list())
    _ = tasks.__setitem__(PythonObject(tid), value=task)
    return tid


def _a2a_complete(task: PythonObject, message: String) raises:
    """Mark *task* completed and attach a text artifact + agent reply."""
    var ts = _a2a_now()
    _ = task.__setitem__("status", value=PythonObject("completed"))
    var h = Python.dict()
    _ = h.__setitem__("status", value=PythonObject("completed"))
    _ = h.__setitem__("timestamp", value=ts)
    _ = task["history"].append(h)
    var art = Python.dict()
    _ = art.__setitem__("name", value=PythonObject("result"))
    var parts = Python.list()
    var p = Python.dict()
    _ = p.__setitem__("text", value=PythonObject("Result for: " + message))
    _ = parts.append(p)
    _ = art.__setitem__("parts", value=parts)
    _ = task["artifacts"].append(art)
    var rep = Python.dict()
    _ = rep.__setitem__("role", value=PythonObject("agent"))
    _ = rep.__setitem__("content", value=PythonObject("Done: " + message))
    _ = task["messages"].append(rep)


# ── Route handlers ──────────────────────────────────────────────────


def _a2a_handler_card(req: NovaRequest) raises -> Response:
    """GET {path}/card -> AgentCard JSON."""
    var inst = _a2a_inst()
    var card = Python.evaluate("lambda i: i.get('card', {})")(inst)
    return _json_response(_a2a_dumps(card), 200)


def _a2a_handler_create(req: NovaRequest) raises -> Response:
    """POST {path}/tasks with {"message": ...} -> {"task_id", "status"}."""
    var inst = _a2a_inst()
    var tasks = Python.evaluate("lambda i: i.get('tasks', {})")(inst)
    var message = "default"
    try:
        var body = loads(req.body_text())
        message = _a2a_message_from_body(body, "default")
    except:
        pass
    var tid = _a2a_new_task(tasks, message)
    var task = tasks[PythonObject(tid)]
    _a2a_complete(task, message)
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
    var inst = _a2a_inst()
    var tid = req.param("id")
    var tasks = Python.evaluate("lambda i: i.get('tasks', {})")(inst)
    var task = Python.evaluate("lambda d,k: d.get(k, None)")(tasks, PythonObject(tid))
    var is_none = Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(task)))
    if is_none != 0:
        return _json_response("{\"error\": \"task not found\"}", 404)
    return _json_response(_a2a_dumps(task), 200)


def _a2a_handler_message(req: NovaRequest) raises -> Response:
    """POST {path}/tasks/{id}/message -> echo the updated task JSON."""
    var inst = _a2a_inst()
    var tid = req.param("id")
    var tasks = Python.evaluate("lambda i: i.get('tasks', {})")(inst)
    var task = Python.evaluate("lambda d,k: d.get(k, None)")(tasks, PythonObject(tid))
    var is_none = Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(task)))
    if is_none != 0:
        return _json_response("{\"error\": \"task not found\"}", 404)
    var text_msg = "ping"
    try:
        var body = loads(req.body_text())
        text_msg = _a2a_message_from_body(body, "ping")
    except:
        pass
    var ts = _a2a_now()
    var h = Python.dict()
    _ = h.__setitem__("status", value=PythonObject("working"))
    _ = h.__setitem__("timestamp", value=ts)
    _ = task["history"].append(h)
    var m = Python.dict()
    _ = m.__setitem__("role", value=PythonObject("user"))
    _ = m.__setitem__("content", value=PythonObject(text_msg))
    _ = task["messages"].append(m)
    _a2a_complete(task, text_msg)
    return _json_response(_a2a_dumps(task), 200)


def _a2a_handler_stream(req: NovaRequest) raises -> Response:
    """GET {path}/tasks/{id}/stream -> SSE event stream.

    Replays the task's lifecycle as ``data: {...}`` events (task:created,
    task:status for every history entry, task:artifact per artifact, then
    task:completed) and closes — a single request yields the whole
    sequence, which is what A2AClient.stream_task() consumes.
    """
    var inst = _a2a_inst()
    var tid = req.param("id")
    var tasks = Python.evaluate("lambda i: i.get('tasks', {})")(inst)
    var task = Python.evaluate("lambda d,k: d.get(k, None)")(tasks, PythonObject(tid))
    var is_none = Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(task)))
    if is_none != 0:
        return _json_response("{\"error\": \"task not found\"}", 404)
    # Every frame below is wire-only: built from scratch for this request,
    # handed to nobody, and read back by no one. They are json.Values, not
    # dicts — see V2-13 in docs/plans/roadmap-v2.md. The artifact carried
    # inside one frame is the exception: it lives in Python storage, so it
    # arrives here by serialization. That boundary is V2-13's own work and
    # stays until task storage itself stops being a Python dict.
    var buf = ""
    var ev0 = loads("{}")
    ev0.set("type", Value("task:created"))
    ev0.set("taskId", Value(tid))
    buf += "data: " + dumps(ev0) + "\n\n"
    var hist = task["history"]
    for i in range(Int(py=hist.__len__())):
        var hs = hist[i]
        var ev2 = loads("{}")
        ev2.set("type", Value("task:status"))
        ev2.set("taskId", Value(tid))
        ev2.set("status", Value(String(hs["status"])))
        buf += "data: " + dumps(ev2) + "\n\n"
    var arts = task["artifacts"]
    for j in range(Int(py=arts.__len__())):
        var ev3 = loads("{}")
        ev3.set("type", Value("task:artifact"))
        ev3.set("taskId", Value(tid))
        ev3.set("artifact", loads(_a2a_dumps(arts[j])))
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
    (card/tasks/db_path keys).  Handlers operate on that snapshot, so
    later in-process mutations to the A2AAgent's task dict are visible
    to requests (same Python object).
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
