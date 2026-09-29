# ── A2A (Agent-to-Agent) Protocol — Google A2A support for Nova ──────
# Implements the Agent-to-Agent protocol: AgentCard, Task lifecycle
# management (8 states), and SSE streaming for task updates.
#
# Usage::
#
#     var agent = A2AAgent("nova-agent", "http://localhost:8000/a2a")
#     agent.add_skill("search", search_handler, description="Search docs")
#     agent.add_skill("summarize", summarize_handler)
#     # Mount on router: agent.mount(router, "/a2a")

from std.collections import Dict, List, Optional
from std.ffi import external_call
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject

from nova.core.datetime import now_local_isoformat_naive
from nova.core.rand import random_hex
from nova.app import Nova
from json.prelude import Value, dumps, loads
from nova.orm.sqlite_ffi import SQLiteFFIDriver


# ── SQLite persistence (A2A task store) ─────────────────────────────

def _a2a_tasks_ddl() -> String:
    return (
        "CREATE TABLE IF NOT EXISTS a2a_tasks ("
        "id TEXT PRIMARY KEY, "
        "status TEXT NOT NULL, "
        "history TEXT NOT NULL DEFAULT '[]', "
        "artifacts TEXT NOT NULL DEFAULT '[]', "
        "context_id TEXT NOT NULL DEFAULT '', "
        "created_at TEXT NOT NULL DEFAULT '')"
    )


def _a2a_tasks_upsert() -> String:
    return (
        "INSERT OR REPLACE INTO a2a_tasks "
        "(id,status,history,artifacts,context_id,created_at) "
        "VALUES (?,?,?,?,?,?)"
    )


def _a2a_tasks_select() -> String:
    return (
        "SELECT id,status,history,artifacts,context_id,created_at "
        "FROM a2a_tasks"
    )


def _db_connect(db_path: String) raises -> SQLiteFFIDriver:
    """Open a libsqlite3 connection to *db_path* (creates the file if needed).

    Goes through the FFI driver, so no Python ``sqlite3`` module is
    involved; the file is created on first write.
    """
    return SQLiteFFIDriver.connect("sqlite:///" + db_path)


def _db_exec(mut conn: SQLiteFFIDriver, sql: String, params: PythonObject) raises:
    """Execute a parameterized statement on *conn*."""
    _ = conn.execute(sql, params)


def _db_commit_close(mut conn: SQLiteFFIDriver) raises:
    """Close the connection (the FFI driver commits as it goes)."""
    conn.close()


# ── Python helpers ──────────────────────────────────────────────────────
#
# This module's task bookkeeping used to compile a lambda per call — 35
# of them, spread over task reads, skill dispatch and the SQLite round
# trip.  Attribute calls (``j.dumps``, ``d.get``, ``list(d.keys())``)
# compile nothing, and the three predicates below are single C calls.


def _py_is_none(o: PythonObject) raises -> Int32:
    """``o is None`` — one C call, no source compile."""
    return external_call["Py_IsNone", Int32](o)


def _py_len(o: PythonObject) raises -> Int:
    """``len(o)`` straight through the C sequence protocol."""
    return Int(external_call["PyObject_Size", Int](o))


def _py_contains(d: PythonObject, key: String) raises -> Int32:
    """``key in d`` — one C call.  Missing keys set no exception."""
    return external_call["PyDict_Contains", Int32](d, PythonObject(key))


def _py_tuple(items: PythonObject) raises -> PythonObject:
    """``tuple(items)`` — the SQLite drivers bind parameters positionally."""
    return Python.import_module("builtins").tuple(items)


def _now_iso() raises -> String:
    """Naive local ISO-8601 timestamp — pure Mojo, no Python crossing."""
    return now_local_isoformat_naive()


def _py_dumps(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var py_json = Python.import_module("json")
    return String(py_json.dumps(obj))


# ── Task status enum ────────────────────────────────────────────────


struct TaskStatus(Copyable, ImplicitlyCopyable):
    """A2A task status constants."""
    var value: String

    def __init__(out self):
        self.value = ""

    @staticmethod
    def submitted() raises -> Self:
        var s = Self()
        s.value = "submitted"
        return s^

    @staticmethod
    def working() -> Self:
        var s = Self()
        s.value = "working"
        return s^

    @staticmethod
    def input_required() -> Self:
        var s = Self()
        s.value = "input-required"
        return s^

    @staticmethod
    def completed() -> Self:
        var s = Self()
        s.value = "completed"
        return s^

    @staticmethod
    def failed() -> Self:
        var s = Self()
        s.value = "failed"
        return s^

    @staticmethod
    def cancelled() -> Self:
        var s = Self()
        s.value = "cancelled"
        return s^

    @staticmethod
    def rejected() -> Self:
        var s = Self()
        s.value = "rejected"
        return s^

    @staticmethod
    def auth_required() -> Self:
        var s = Self()
        s.value = "auth-required"
        return s^


# ── Skill definition ────────────────────────────────────────────────


struct Skill(Copyable, ImplicitlyCopyable):
    """A capability registered with an A2A agent."""
    var id: String
    var name: String
    var description: String
    var handler: PythonObject  # Python callable

    def __init__(out self) raises:
        self.id = ""
        self.name = ""
        self.description = ""
        self.handler = PythonObject(None)

    def to_py(self) raises -> PythonObject:
        var d = Python.dict()
        _ = d.__setitem__("id", value=PythonObject(self.id))
        _ = d.__setitem__("name", value=PythonObject(self.name))
        _ = d.__setitem__("description", value=PythonObject(self.description))
        return d


# ── Agent Card ──────────────────────────────────────────────────────


struct AgentCard(Copyable, ImplicitlyCopyable):
    """Self-description for an A2A agent (/.well-known/agent-card.json)."""

    var name: String
    var url: String
    var description: String
    var version: String
    var skills: PythonObject  # Python list of Skill dicts
    var capabilities: PythonObject  # Python dict: streaming, pushNotifications, etc.

    def __init__(out self, name: String = "", url: String = "") raises:
        self.name = name
        self.url = url
        self.description = ""
        self.version = "1.0.0"
        self.skills = Python.list()
        self.capabilities = Python.dict()
        _ = self.capabilities.__setitem__("streaming", value=Python.int(1))

    def to_json_py(self) raises -> PythonObject:
        """Return full agent card as a Python dict (JSON-serializable)."""
        var d = Python.dict()
        _ = d.__setitem__("name", value=PythonObject(self.name))
        _ = d.__setitem__("url", value=PythonObject(self.url))
        _ = d.__setitem__("description", value=PythonObject(self.description))
        _ = d.__setitem__("version", value=PythonObject(self.version))
        _ = d.__setitem__("protocolVersion", value=PythonObject("0.3.0"))
        _ = d.__setitem__("skills", value=self.skills)
        _ = d.__setitem__("capabilities", value=self.capabilities)
        _ = d.__setitem__("defaultInputModes", value=Python.list())
        var modes = Python.list()
        _ = modes.append("text")
        _ = d.__setitem__("defaultOutputModes", value=modes)
        return d


# ── Task ────────────────────────────────────────────────────────────


def _value_to_py(value: Value) raises -> PythonObject:
    """A JSON value as Python objects (for callbacks written in Python).

    Round-trips through JSON on purpose: there is exactly one renderer
    for a task, so the dict a listener receives cannot drift from the
    document the HTTP layer serves.
    """
    var py_json = Python.import_module("json")
    return py_json.loads(dumps(value))


def _py_to_value(obj: PythonObject) raises -> Value:
    """A JSON-able Python object as a ``Value`` (the inverse of the above)."""
    return loads(String(_py_dumps(obj)))


def _values_json(items: List[Value]) raises -> String:
    """Render a list of values as a single JSON array document."""
    var arr = loads("[]")
    for i in range(len(items)):
        arr.append(items[i].copy())
    return dumps(arr)


struct Task(Copyable, Movable):
    """An A2A task with lifecycle tracking.

    ``history``, ``messages`` and ``artifacts`` were Python lists until
    V2-13: every append crossed the CPython bridge, and a task you could
    copy was still two handles into someone else's dict.  They are
    ``List[Value]`` now — the entries keep the JSON shape they always
    had, because that shape is the wire.

    A task is copyable but not *implicitly* copyable: it owns three
    lists of JSON values, so handing one around copies real data.
    Callers say ``.copy()`` — which is what makes ``get_task`` a
    hand-back of a task rather than a view into the store.
    """
    var id: String
    var status: String
    var history: List[Value]
    """Status events: ``{"status": ..., "timestamp": ...}``."""
    var messages: List[Value]
    """Exchange turns: ``{"role": ..., "content": ...}``."""
    var artifacts: List[Value]
    """Results: ``{"name": ..., "data": ...}``."""
    var context_id: String
    var created_at: String

    def __init__(out self, task_id: String = "") raises:
        self.id = task_id
        self.status = "submitted"
        self.history = List[Value]()
        self.messages = List[Value]()
        self.artifacts = List[Value]()
        self.context_id = ""
        self.created_at = _now_iso()

    def to_value(self) raises -> Value:
        """Full task representation as a JSON value."""
        var root = loads("{}")
        root.set("id", Value(self.id))
        root.set("status", Value(self.status))
        root.set("contextId", Value(self.context_id))
        root.set("createdAt", Value(self.created_at))
        var hist = loads("[]")
        for i in range(len(self.history)):
            hist.append(self.history[i].copy())
        root.set("history", hist)
        var msgs = loads("[]")
        for i in range(len(self.messages)):
            msgs.append(self.messages[i].copy())
        root.set("messages", msgs)
        var arts = loads("[]")
        for i in range(len(self.artifacts)):
            arts.append(self.artifacts[i].copy())
        root.set("artifacts", arts)
        return root^

    def to_status_value(self) raises -> Value:
        """Minimal task representation (for status events)."""
        var root = loads("{}")
        root.set("id", Value(self.id))
        root.set("status", Value(self.status))
        return root^

    def to_json(self) raises -> String:
        """Full task as a compact JSON document."""
        return dumps(self.to_value())

    def record_history(mut self, status: String) raises:
        """Append a status event carrying *status* and the current time."""
        var entry = loads("{}")
        entry.set("status", Value(status))
        entry.set("timestamp", Value(_now_iso()))
        self.history.append(entry^)

    def record_message(mut self, role: String, content: String) raises:
        """Append a conversation turn from *role* carrying *content*."""
        var entry = loads("{}")
        entry.set("role", Value(role))
        entry.set("content", Value(content))
        self.messages.append(entry^)

    def to_py(self) raises -> PythonObject:
        """Full task representation as Python dict (for Python listeners).

        Rendered through JSON rather than built key by key: one
        ``json.loads`` replaces a dozen ``__setitem__`` calls, and the
        two representations cannot drift because there is one renderer.
        """
        var py_json = Python.import_module("json")
        return py_json.loads(dumps(self.to_value()))

    def to_status_py(self) raises -> PythonObject:
        """Minimal task representation (for status events)."""
        var py_json = Python.import_module("json")
        return py_json.loads(dumps(self.to_status_value()))


# ── Task storage (task_id → Task) ────────────────────────────────────


struct TaskSlots(Movable):
    """Entries plus insertion order.

    ``order`` exists because the store this replaces was a Python dict,
    which preserved insertion order and never held the same id twice.
    """
    var entries: Dict[String, Task]
    var order: List[String]

    def __init__(out self):
        self.entries = Dict[String, Task]()
        self.order = List[String]()


struct TaskTable(Copyable, ImplicitlyCopyable, Movable):
    """A2A task storage: a heap cell that copies share (V2-13).

    This was a Python dict that :meth:`A2AAgent.mount` handed to the
    HTTP layer **by reference**, so requests and the agent mutated the
    same object and neither could say who owned what.  It was also one
    dict per process, shared by every app running in it and reachable —
    and resettable — by anything that could ``import sys``.

    It belongs to the agent that allocated it now: the cell is created
    once and every copy of the agent carries the same handle, so
    copying an ``A2AAgent`` still shares one table (what the shared dict
    did), but reading it no longer touches CPython.  Like the store it
    replaces, the cell is never freed — it lives as long as the process.
    """
    var _slots: Pointer[TaskSlots, MutUntrackedOrigin]

    def __init__(out self):
        self._slots = unsafe_alloc[TaskSlots](1)
        self._slots.unsafe_write(TaskSlots())

    def __init__(out self, slots: Pointer[TaskSlots, MutUntrackedOrigin]):
        self._slots = slots

    def raw(self) -> Pointer[UInt8, MutUntrackedOrigin]:
        """Opaque handle, for modules that cannot import this one."""
        return self._slots.unsafe_bitcast[UInt8]()

    def __init__(out self, handle: Pointer[UInt8, MutUntrackedOrigin]):
        """Rebuild a table from a :meth:`raw` handle."""
        self._slots = handle.unsafe_bitcast[TaskSlots]()

    def has(self, task_id: String) -> Bool:
        """Whether *task_id* is stored right now."""
        try:
            _ = self._slots[].entries[task_id]
            return True
        except:
            return False

    def get(self, task_id: String) raises -> Task:
        """The stored task; raises for an id that is not there."""
        try:
            return self._slots[].entries[task_id].copy()
        except:
            raise Error("Task not found: " + task_id)

    def put(mut self, var task: Task):
        """Insert or replace *task*, remembering insertion order."""
        if not self.has(task.id):
            self._slots[].order.append(task.id)
        self._slots[].entries[task.id] = task^

    def remove(mut self, task_id: String) raises -> Bool:
        """Drop *task_id*; whether it was there."""
        if not self.has(task_id):
            return False
        _ = self._slots[].entries.pop(task_id)
        var kept = List[String]()
        for i in range(len(self._slots[].order)):
            if self._slots[].order[i] != task_id:
                kept.append(self._slots[].order[i])
        self._slots[].order = kept^
        return True

    def task_ids(self) -> List[String]:
        """Every stored id, in insertion order."""
        var out = List[String]()
        for i in range(len(self._slots[].order)):
            out.append(self._slots[].order[i])
        return out^

    def all(self) raises -> List[Task]:
        """Every stored task, in insertion order."""
        var out = List[Task]()
        for i in range(len(self._slots[].order)):
            out.append(self.get(self._slots[].order[i]))
        return out^

    def len(self) -> Int:
        """How many tasks are stored."""
        return len(self._slots[].order)

    def clear(mut self) -> Int:
        """Drop every task; how many there were."""
        var n = self.len()
        self._slots[].entries = Dict[String, Task]()
        self._slots[].order = List[String]()
        return n


# ── A2A Agent ────────────────────────────────────────────────────────


struct A2AAgent(Copyable, ImplicitlyCopyable):
    """An A2A agent that can receive/send messages and manage tasks.

    Provides Agent Card generation, task lifecycle, skill dispatch,
    and SSE event streaming.
    """

    var card: AgentCard
    var tasks: TaskTable
    """Tasks by id — a Mojo store since 2.0, see :class:`TaskTable`."""
    var _event_listeners: PythonObject  # Python list of SSE event callbacks
    var _store: PythonObject  # Python dict-based store (mock for MemoryStore)
    var db_path: String  # non-empty ⇒ tasks are persisted to SQLite

    def __init__(
        out self,
        name: String,
        url: String,
        description: String = "",
        db_path: String = "",
    ) raises:
        var ac = AgentCard(name=name, url=url)
        ac.description = description
        self.card = ac
        self.tasks = TaskTable()
        self._event_listeners = Python.list()
        self._store = Python.dict()
        self.db_path = db_path
        if db_path != "":
            _ = self.load_persisted_tasks()

    # ── Skill management ────────────────────────────────────────────

    def add_skill(
        mut self,
        skill_id: String,
        name: String,
        handler: PythonObject,
        description: String = "",
    ) raises:
        """Register a skill (capability) with this agent."""
        var skill = Skill()
        skill.id = skill_id
        skill.name = name
        skill.description = description
        skill.handler = handler
        _ = self.card.skills.append(skill.to_py())
        # Keep the handler alongside the card dict (to_py() drops it) so
        # execute_skill can dispatch it.
        if _py_contains(self._store, "skill_handlers") == 0:
            self._store[PythonObject("skill_handlers")] = Python.dict()
        var handlers = self._store[PythonObject("skill_handlers")]
        handlers[PythonObject(skill_id)] = handler

    # ── Agent Card ──────────────────────────────────────────────────

    def get_agent_card_json(self) raises -> PythonObject:
        """Return the agent card as Python dict."""
        return self.card.to_json_py()

    # ── Task management ─────────────────────────────────────────────

    def create_task(mut self, context_id: String = "") raises -> String:
        """Create a new task with auto-generated ID. Returns task ID."""
        var task_id = "task-" + random_hex(6)
        var task = Task(task_id=task_id)
        task.context_id = context_id
        task.status = "submitted"
        var created = task.to_status_py()
        self.tasks.put(task^)
        self._persist_task(self.tasks.get(task_id))
        self._emit_event("task:created", created)
        return task_id

    def update_task_status(mut self, task_id: String, status: String) raises:
        """Update the status of an existing task, appending a history entry."""
        var task = self.get_task(task_id)
        task.status = status
        task.record_history(status)
        self.tasks.put(task^)
        self._persist_task(self.tasks.get(task_id))

        var ev = loads("{}")
        ev.set("id", Value(task_id))
        ev.set("status", Value(status))
        self._emit_event("task:status", _value_to_py(ev))

    def get_task(mut self, task_id: String) raises -> Task:
        """The task itself; raises when *task_id* is not stored.

        Since 2.0 this is a :class:`Task` — until then it was the
        Python dict the store happened to keep, which meant callers were
        mutating shared CPython state whether they meant to or not.
        """
        return self.tasks.get(task_id)

    def get_task_status(mut self, task_id: String) raises -> String:
        """Task status string, or ``''`` when there is no such task."""
        if not self.tasks.has(task_id):
            return ""
        return self.tasks.get(task_id).status

    def list_tasks(mut self) raises -> List[Task]:
        """Every task, in the order they were created."""
        return self.tasks.all()

    def cancel_task(mut self, task_id: String) raises:
        """Cancel a task."""
        var status = self.get_task_status(task_id)
        if status == "":
            raise Error("Task not found: " + task_id)
        if status == "completed" or status == "failed" or status == "cancelled":
            raise Error("Cannot cancel task in terminal state: " + status)
        self.update_task_status(task_id, "cancelled")

    def add_artifact(mut self, task_id: String, name: String, data: PythonObject) raises:
        """Attach an artifact to a task."""
        var task = self.get_task(task_id)
        var artifact = loads("{}")
        artifact.set("name", Value(name))
        artifact.set("data", _py_to_value(data))
        var emitted = _value_to_py(artifact)
        task.artifacts.append(artifact^)
        self.tasks.put(task^)
        self._persist_task(self.tasks.get(task_id))
        self._emit_event("task:artifact", emitted)

    # ── Event system ────────────────────────────────────────────────

    def on_event(mut self, callback: PythonObject) raises:
        """Register an event listener callback. callback(event_type, data)."""
        _ = self._event_listeners.append(callback)

    def _emit_event(mut self, event_type: String, data: PythonObject) raises:
        """Emit an event to all registered listeners."""
        for i in range(len(self._event_listeners)):
            var cb = self._event_listeners[i]
            try:
                var discard = cb(PythonObject(event_type), data)
                _ = discard  # suppress unused warning
            except:
                pass

    # ── Skill execution ─────────────────────────────────────────────

    def _finish_skill(mut self, task_id: String) raises:
        """Close a skill that returned: ``working`` → ``completed``.

        A skill may pick its own status before returning — ``input-required``
        to ask the client for another round-trip, say.  Those stand; only a
        task the skill left running is promoted, so the handler keeps the
        last word.
        """
        if self.get_task_status(task_id) == "working":
            self.update_task_status(task_id, "completed")

    def _adopt_handler_status(
        mut self, task_id: String, task_py: PythonObject,
    ) raises:
        """Take the status the handler wrote onto the task it was given.

        Until 2.0 a handler received the stored Python dict, so whatever
        it wrote landed in our state immediately — ``input-required`` to
        ask for another round-trip, for instance.  It gets a rendered
        copy now, and this reads back the one field the contract lets it
        choose, writing it with no history entry, the way an in-place
        write behaved.
        """
        if _py_contains(task_py, "status") == 0:
            return
        var written = String(task_py["status"])
        if written == self.get_task_status(task_id):
            return
        var task = self.get_task(task_id)
        task.status = written
        self.tasks.put(task^)

    def execute_skill(
        mut self, task_id: String, skill_id: String, params: PythonObject,
    ) raises -> PythonObject:
        """Execute a registered skill for a task.

        Returns skill result as PythonObject.
        """
        # Function-scope import keeps nova.a2a decoupled from nova.agent
        # at module load — resolved only when an agent-backed skill runs.
        from nova.agent.tool import run_agent_tool

        if not self.tasks.has(task_id):
            raise Error("Task not found: " + task_id)

        # Find skill
        var found_skill: PythonObject = PythonObject(None)
        for i in range(len(self.card.skills)):
            var sk = self.card.skills[i]
            if String(sk["id"]) == skill_id:
                found_skill = sk
                break

        if _py_is_none(found_skill) != 0:
            raise Error("Skill not found: " + skill_id)

        # Agent-backed skill (Agent-as-A2A-tool)?  Run the wrapped agent
        # in-process from its config snapshot (see nova.agent.tool).
        var agent_conf: PythonObject = PythonObject(None)
        if _py_contains(self._store, "agent_skills") != 0:
            agent_conf = self._store[PythonObject("agent_skills")].get(
                PythonObject(skill_id)
            )
        if _py_is_none(agent_conf) == 0:
            self.update_task_status(task_id, "working")
            try:
                var reply = run_agent_tool(agent_conf, params)
                self._finish_skill(task_id)
                return PythonObject(reply)
            except:
                self.update_task_status(task_id, "failed")
                raise Error("Agent skill execution failed: " + skill_id)

        # Regular skill — handler lives in the store (to_py() drops it)
        var handler: PythonObject = PythonObject(None)
        if _py_contains(self._store, "skill_handlers") != 0:
            handler = self._store[PythonObject("skill_handlers")].get(
                PythonObject(skill_id)
            )
        if _py_is_none(handler) != 0:
            raise Error("Skill handler not found: " + skill_id)

        self.update_task_status(task_id, "working")
        # The handler sees the task as a rendered dict, not the store: it
        # used to get the live Python dict, and anything it wrote landed
        # in our state whether or not that was meant.  ``status`` is the
        # one field the agreement covers (see ``_finish_skill``), so it is
        # read back below; anything else the handler writes is its own.
        var task_py = self.get_task(task_id).to_py()
        try:
            var result = handler(params, task_py)
            self._adopt_handler_status(task_id, task_py)
            self._finish_skill(task_id)
            return result
        except:
            self.update_task_status(task_id, "failed")
            raise Error("Skill execution failed: " + skill_id)

    # ── Simple store (for mock/A2A context persistence) ──────────────

    def get_context(mut self, context_id: String) raises -> PythonObject:
        """Get context data from the in-memory store."""
        return self._store.get(PythonObject(context_id))

    def set_context(mut self, context_id: String, data: PythonObject) raises:
        """Set context data in the in-memory store."""
        _ = self._store.__setitem__(PythonObject(context_id), value=data)

    def clear_context(mut self, context_id: String) raises:
        """Remove context data."""
        var existing = self._store.get(PythonObject(context_id))
        if _py_is_none(existing) == 0:
            _ = self._store.__delitem__(PythonObject(context_id))

    # ── SQLite task persistence ─────────────────────────────────────
    #
    # Tasks are written through to SQLite on every mutation (create /
    # status change / artifact).  ``db_path == ""`` disables persistence
    # entirely (pure in-memory mode, the default).

    def _persist_task(mut self, task: Task) raises:
        """Upsert one task into the SQLite store (no-op if disabled)."""
        if self.db_path == "":
            return
        var conn = _db_connect(self.db_path)
        _db_exec(conn, _a2a_tasks_ddl(), Python.list())
        var row_items = Python.list()
        _ = row_items.append(PythonObject(task.id))
        _ = row_items.append(PythonObject(task.status))
        _ = row_items.append(PythonObject(_values_json(task.history)))
        _ = row_items.append(PythonObject(_values_json(task.artifacts)))
        _ = row_items.append(PythonObject(task.context_id))
        _ = row_items.append(PythonObject(task.created_at))
        var row = _py_tuple(row_items)
        _db_exec(conn, _a2a_tasks_upsert(), row)
        _db_commit_close(conn)

    def load_persisted_tasks(mut self) raises -> Int:
        """Reload all tasks from the SQLite store into ``self.tasks``.

        Idempotent — existing in-memory tasks with the same id are
        replaced.  Returns the number of tasks loaded.
        """
        if self.db_path == "":
            return 0
        var conn = _db_connect(self.db_path)
        _db_exec(conn, _a2a_tasks_ddl(), Python.list())
        var rows = conn.fetch_all(_a2a_tasks_select(), Python.list())
        var n = _py_len(rows)
        for i in range(n):
            var row = rows[PythonObject(i)]
            var tid = String(row[0])
            var status = String(row[1])
            var ctx = String(row[4])
            var created = String(row[5])
            var task = Task(task_id=tid)
            task.status = status
            task.context_id = ctx
            task.created_at = created
            var history = loads(String(row[2]))
            for h in range(history.array_count()):
                task.history.append(history[h].copy())
            var artifacts = loads(String(row[3]))
            for a in range(artifacts.array_count()):
                task.artifacts.append(artifacts[a].copy())
            self.tasks.put(task^)
        _db_commit_close(conn)
        return n

    def persisted_count(self) raises -> Int:
        """Row count in the SQLite store (0 when persistence is disabled)."""
        var conn = _db_connect(self.db_path)
        _db_exec(conn, _a2a_tasks_ddl(), Python.list())
        var row = conn.fetch_one(
            "SELECT COUNT(*) FROM a2a_tasks", Python.list()
        )
        var n = Int(py=row[PythonObject(0)])
        _db_commit_close(conn)
        return n

    def delete_task(mut self, task_id: String) raises:
        """Delete a task from memory and (if enabled) the SQLite store."""
        if not self.tasks.has(task_id):
            raise Error("Task not found: " + task_id)
        _ = self.tasks.remove(task_id)
        if self.db_path != "":
            var conn = _db_connect(self.db_path)
            var del_items = Python.list()
            _ = del_items.append(PythonObject(task_id))
            var row = _py_tuple(del_items)
            _db_exec(conn, "DELETE FROM a2a_tasks WHERE id=?", row)
            _db_commit_close(conn)

    def clear_tasks(mut self) raises -> Int:
        """Delete all tasks from memory and (if enabled) the store.

        Returns the number of tasks removed.
        """
        var n = self.tasks.clear()
        if self.db_path != "":
            var conn = _db_connect(self.db_path)
            _db_exec(conn, "DELETE FROM a2a_tasks", Python.list())
            _db_commit_close(conn)
        return n

    def mount(mut self, mut app: Nova, path: String = "/a2a") raises:
        """Register this agent's HTTP surface on *app* under *path*.

        Routes (the Nova A2A wire contract, mirrored by
        ``tests/a2a_mock_server.py``):

        - GET  {path}/card                -> AgentCard JSON
        - POST {path}/tasks               -> {"message": ...} -> {"task_id", "status"}
        - GET  {path}/tasks/{id}          -> full task JSON
        - POST {path}/tasks/{id}/message  -> append a message, echo task JSON
        - GET  {path}/tasks/{id}/stream   -> SSE event stream (data: lines)

        Card and db_path are snapshotted into the module-global HTTP store
        (see ``nova.a2a.http``).  The task store goes there as the *address*
        of the same cell this agent owns: handlers rebuild a
        :class:`TaskTable` from it, so a task they create is a task
        ``list_tasks()`` returns — sharing by address is what sharing the
        dict used to do, with nothing copied per request.
        """
        var agent_py = Python.dict()
        _ = agent_py.__setitem__("card", value=self.get_agent_card_json())
        _ = agent_py.__setitem__(
            "tasks_ptr", value=Python.int(Int(self.tasks.raw()))
        )
        _ = agent_py.__setitem__("db_path", value=PythonObject(self.db_path))
        from nova.a2a.http import a2a_mount
        a2a_mount(agent_py, app, path)
