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

from std.python import Python, PythonObject

from nova.core.rand import random_hex
from nova.app import Nova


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


def _db_connect(db_path: String) raises -> PythonObject:
    """Open a sqlite3 connection to *db_path* (creates the file if needed)."""
    var sqlite = Python.import_module("sqlite3")
    return Python.evaluate("lambda m,p: m.connect(p)")(sqlite, PythonObject(db_path))


def _db_exec(conn: PythonObject, sql: String, params: PythonObject) raises:
    """Execute a parameterized statement on *conn*."""
    _ = Python.evaluate("lambda c,s,p: c.execute(s, p)")(conn, PythonObject(sql), params)


def _db_commit_close(conn: PythonObject) raises:
    """Commit and close a connection (safe on read-only connections)."""
    _ = Python.evaluate("lambda c: c.commit()")(conn)
    _ = Python.evaluate("lambda c: c.close()")(conn)


def _py_dumps(obj: PythonObject) raises -> String:
    """Serialize a Python object to a JSON string."""
    var py_json = Python.import_module("json")
    return String(Python.evaluate("lambda j,o: j.dumps(o)")(py_json, obj))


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
        self.handler = Python.evaluate("lambda: None")()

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


struct Task(Copyable, ImplicitlyCopyable):
    """An A2A task with lifecycle tracking."""
    var id: String
    var status: String
    var history: PythonObject  # Python list of status/event dicts
    var artifacts: PythonObject  # Python list of artifact dicts
    var context_id: String
    var created_at: String

    def __init__(out self, task_id: String = "") raises:
        self.id = task_id
        self.status = "submitted"
        self.history = Python.list()
        self.artifacts = Python.list()
        self.context_id = ""
        self.created_at = String(Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )())

    def to_py(self) raises -> PythonObject:
        """Full task representation as Python dict."""
        var d = Python.dict()
        _ = d.__setitem__("id", value=PythonObject(self.id))
        _ = d.__setitem__("status", value=PythonObject(self.status))
        _ = d.__setitem__("contextId", value=PythonObject(self.context_id))
        _ = d.__setitem__("createdAt", value=PythonObject(self.created_at))
        _ = d.__setitem__("history", value=self.history)
        _ = d.__setitem__("artifacts", value=self.artifacts)
        return d

    def to_status_py(self) raises -> PythonObject:
        """Minimal task representation (for status events)."""
        var d = Python.dict()
        _ = d.__setitem__("id", value=PythonObject(self.id))
        _ = d.__setitem__("status", value=PythonObject(self.status))
        return d


# ── A2A Agent ────────────────────────────────────────────────────────


struct A2AAgent(Copyable, ImplicitlyCopyable):
    """An A2A agent that can receive/send messages and manage tasks.

    Provides Agent Card generation, task lifecycle, skill dispatch,
    and SSE event streaming.
    """

    var card: AgentCard
    var tasks: PythonObject  # Python dict: task_id → Task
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
        self.tasks = Python.dict()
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
        var has_handlers = Int(py=Python.int(
            Python.evaluate("lambda s: int('skill_handlers' in s)")(self._store)
        ))
        if has_handlers == 0:
            _ = self._store.__setitem__(PythonObject("skill_handlers"), value=Python.dict())
        var h2 = Python.evaluate("lambda s: s['skill_handlers']")(self._store)
        _ = h2.__setitem__(PythonObject(skill_id), value=handler)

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
        _ = self.tasks.__setitem__(PythonObject(task_id), value=task.to_py())
        self._persist_task(task.to_py())
        self._emit_event("task:created", task.to_status_py())
        return task_id

    def update_task_status(mut self, task_id: String, status: String) raises:
        """Update the status of an existing task."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var task_py = get(self.tasks, PythonObject(task_id))
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(task_py)
        ))
        if is_none != 0:
            raise Error("Task not found: " + task_id)

        # Update status in the stored dict
        _ = task_py.__setitem__("status", value=PythonObject(status))
        _ = self.tasks.__setitem__(PythonObject(task_id), value=task_py)

        # Add history entry
        var hist_entry = Python.dict()
        _ = hist_entry.__setitem__("status", value=PythonObject(status))
        _ = hist_entry.__setitem__("timestamp", value=Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )())
        _ = task_py["history"].append(hist_entry)

        self._persist_task(task_py)
        self._emit_event("task:status", Python.dict().copy())
        var ev = Python.dict()
        _ = ev.__setitem__("id", value=PythonObject(task_id))
        _ = ev.__setitem__("status", value=PythonObject(status))
        self._emit_event("task:status", ev)

    def get_task(mut self, task_id: String) raises -> PythonObject:
        """Get full task data as Python dict, or None."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        return get(self.tasks, PythonObject(task_id))

    def get_task_status(mut self, task_id: String) raises -> String:
        """Get task status string."""
        var task_py = self.get_task(task_id)
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(task_py)
        ))
        if is_none != 0:
            return ""
        return String(task_py["status"])

    def list_tasks(mut self) raises -> PythonObject:
        """List all tasks as a Python list of task dicts."""
        var keys = Python.evaluate("lambda d: list(d.values())")(self.tasks)
        return keys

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
        var task_py = self.get_task(task_id)
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(task_py)
        ))
        if is_none != 0:
            raise Error("Task not found: " + task_id)

        var artifact = Python.dict()
        _ = artifact.__setitem__("name", value=PythonObject(name))
        _ = artifact.__setitem__("data", value=data)
        _ = task_py["artifacts"].append(artifact)
        self._persist_task(task_py)
        self._emit_event("task:artifact", artifact)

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

    def execute_skill(
        mut self, task_id: String, skill_id: String, params: PythonObject,
    ) raises -> PythonObject:
        """Execute a registered skill for a task.

        Returns skill result as PythonObject.
        """
        # Function-scope import keeps nova.a2a decoupled from nova.agent
        # at module load — resolved only when an agent-backed skill runs.
        from nova.agent.tool import run_agent_tool

        var task_py = self.get_task(task_id)
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(task_py)
        ))
        if is_none != 0:
            raise Error("Task not found: " + task_id)

        # Find skill
        var found_skill: PythonObject = Python.evaluate("lambda: None")()
        for i in range(len(self.card.skills)):
            var sk = self.card.skills[i]
            if String(sk["id"]) == skill_id:
                found_skill = sk
                break

        var sk_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(found_skill)
        ))
        if sk_none != 0:
            raise Error("Skill not found: " + skill_id)

        # Agent-backed skill (Agent-as-A2A-tool)?  Run the wrapped agent
        # in-process from its config snapshot (see nova.agent.tool).
        var agent_conf = Python.evaluate("lambda s, k: s.get('agent_skills', {}).get(k)")(
            self._store, PythonObject(skill_id)
        ) if Int(py=Python.int(
            Python.evaluate(
                "lambda s: int('agent_skills' in s)"
            )(self._store)
        )) != 0 else Python.evaluate("lambda: None")()
        var is_agent = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is not None)")(agent_conf)
        ))
        if is_agent != 0:
            self.update_task_status(task_id, "working")
            try:
                var reply = run_agent_tool(agent_conf, params)
                self.update_task_status(task_id, "completed")
                return PythonObject(reply)
            except:
                self.update_task_status(task_id, "failed")
                raise Error("Agent skill execution failed: " + skill_id)

        # Regular skill — handler lives in the store (to_py() drops it)
        var handler = Python.evaluate(
            "lambda s: s.get('skill_handlers', {}).get(k)"
        )(self._store, PythonObject(skill_id))
        var handler_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(handler)
        ))
        if handler_none != 0:
            raise Error("Skill handler not found: " + skill_id)

        self.update_task_status(task_id, "working")
        try:
            var result = handler(params, task_py)
            return result
        except:
            self.update_task_status(task_id, "failed")
            raise Error("Skill execution failed: " + skill_id)

    # ── Simple store (for mock/A2A context persistence) ──────────────

    def get_context(mut self, context_id: String) raises -> PythonObject:
        """Get context data from the in-memory store."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        return get(self._store, PythonObject(context_id))

    def set_context(mut self, context_id: String, data: PythonObject) raises:
        """Set context data in the in-memory store."""
        _ = self._store.__setitem__(PythonObject(context_id), value=data)

    def clear_context(mut self, context_id: String) raises:
        """Remove context data."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var existing = get(self._store, PythonObject(context_id))
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(existing)
        ))
        if is_none == 0:
            _ = self._store.__delitem__(PythonObject(context_id))

    # ── SQLite task persistence ─────────────────────────────────────
    #
    # Tasks are written through to SQLite on every mutation (create /
    # status change / artifact).  ``db_path == ""`` disables persistence
    # entirely (pure in-memory mode, the default).

    def _persist_task(mut self, task_py: PythonObject) raises:
        """Upsert one task dict into the SQLite store (no-op if disabled)."""
        if self.db_path == "":
            return
        var conn = _db_connect(self.db_path)
        _db_exec(conn, _a2a_tasks_ddl(), Python.list())
        var get = Python.evaluate("lambda d,k,dflt: d.get(k, dflt)")
        var row = Python.evaluate("lambda i,s,h,a,c,t: (i,s,h,a,c,t)")(
            task_py["id"],
            task_py["status"],
            PythonObject(_py_dumps(task_py["history"])),
            PythonObject(_py_dumps(task_py["artifacts"])),
            get(task_py, PythonObject("contextId"), PythonObject("")),
            get(task_py, PythonObject("createdAt"), PythonObject("")),
        )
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
        var rows = Python.evaluate(
            "lambda c, sel: c.execute(sel).fetchall()"
        )(conn, PythonObject(_a2a_tasks_select()))
        var n = Int(py=Python.evaluate("lambda r: len(r)")(rows))
        var py_json = Python.import_module("json")
        var loads = Python.evaluate("lambda j,s: j.loads(s)")
        for i in range(n):
            var row = Python.evaluate("lambda r,i: r[i]")(rows, PythonObject(i))
            var tid = String(row[0])
            var status = String(row[1])
            var history = loads(py_json, row[2])
            var artifacts = loads(py_json, row[3])
            var ctx = String(row[4])
            var created = String(row[5])
            var task = Python.dict()
            _ = task.__setitem__("id", value=PythonObject(tid))
            _ = task.__setitem__("status", value=PythonObject(status))
            _ = task.__setitem__("history", value=history)
            _ = task.__setitem__("artifacts", value=artifacts)
            _ = task.__setitem__("contextId", value=PythonObject(ctx))
            _ = task.__setitem__("createdAt", value=PythonObject(created))
            _ = self.tasks.__setitem__(PythonObject(tid), value=task)
        _db_commit_close(conn)
        return n

    def persisted_count(self) raises -> Int:
        """Row count in the SQLite store (0 when persistence is disabled)."""
        var conn = _db_connect(self.db_path)
        _db_exec(conn, _a2a_tasks_ddl(), Python.list())
        var row = Python.evaluate(
            "lambda c: c.execute('SELECT COUNT(*) FROM a2a_tasks').fetchone()"
        )(conn)
        var n = Int(py=Python.evaluate("lambda r: r[0]")(row))
        _db_commit_close(conn)
        return n

    def delete_task(mut self, task_id: String) raises:
        """Delete a task from memory and (if enabled) the SQLite store."""
        var get = Python.evaluate("lambda d,k: d.get(k)")
        var existing = get(self.tasks, PythonObject(task_id))
        var is_none = Int(py=Python.int(
            Python.evaluate("lambda o: int(o is None)")(existing)
        ))
        if is_none != 0:
            raise Error("Task not found: " + task_id)
        _ = self.tasks.__delitem__(PythonObject(task_id))
        if self.db_path != "":
            var conn = _db_connect(self.db_path)
            var row = Python.evaluate("lambda t: (t,)")(PythonObject(task_id))
            _db_exec(conn, "DELETE FROM a2a_tasks WHERE id=?", row)
            _db_commit_close(conn)

    def clear_tasks(mut self) raises -> Int:
        """Delete all tasks from memory and (if enabled) the store.

        Returns the number of tasks removed.
        """
        var n = Int(py=Python.evaluate("lambda d: len(d)")(self.tasks))
        var keys = Python.evaluate("lambda d: list(d.keys())")(self.tasks)
        for i in range(n):
            _ = self.tasks.__delitem__(keys[i])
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

        The agent's mutable state (card, task dict, db_path) is snapshotted
        into the module-global HTTP store (see ``nova.a2a.http``); handlers
        are module-level functions operating on that snapshot in pure
        Python, so no Mojo object is shared across requests and the surface
        is safe to mount on the shared router.
        """
        var agent_py = Python.dict()
        _ = agent_py.__setitem__("card", value=self.get_agent_card_json())
        _ = agent_py.__setitem__("tasks", value=self.tasks)
        _ = agent_py.__setitem__("db_path", value=PythonObject(self.db_path))
        from nova.a2a.http import a2a_mount
        a2a_mount(agent_py, app, path)
