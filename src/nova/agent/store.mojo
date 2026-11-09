"""SQLite persistence for agent runs, approvals, and SSE event history.

Durability layer for the Human-in-the-loop surface: approvals survive
process restarts, every ``POST /agent`` run is recorded as a task, and
published SSE events can be replayed to a fresh subscriber after a
restart.

The layer is a thin wrapper over Python's ``sqlite3`` (the same strategy
as ``nova.orm.sqlite``): ``AgentPersistence`` opens the connection and
ensures the schema, then module-level ``persist_*`` helpers run the
individual statements.  ``nova.agent.http`` keeps one shared connection
in ``sys._nova_agent['persist_conn']`` and passes it to every helper.

Schema::

    agent_approvals(approval_id PK, message, tool_name, tool_args,
                    tool_call_id, task_id, status, decided, created_at)
    agent_tasks(task_id PK, message, status, approval_id, content,
                error, created_at, updated_at)
    agent_events(seq PK, event, created_at)

Quick start::

    from nova.agent.store import AgentPersistence, persist_upsert_approval

    var p = AgentPersistence("/tmp/nova-agent.db")
    persist_upsert_approval(p.conn, "appr-abc", "hi", "add", "{}", "c1",
                            "task-x", "pending", "no")
"""

from std.python import Python, PythonObject

from nova.core.datetime import now_local_isoformat_naive


def _now_iso() raises -> String:
    """Return the current time as an ISO-8601 string (local tz)."""
    return now_local_isoformat_naive()


def _params(items: PythonObject) raises -> PythonObject:
    """Return *items* unchanged (alias for call-site clarity)."""
    return items


struct AgentPersistence(Movable):
    """SQLite-backed persistence for agent approvals/tasks/events.

    Args:
        db_path: Filesystem path of the SQLite database.  The parent
            directory must exist; the file is created on first use.
    """

    var db_path: String
    var conn: PythonObject

    def __init__(out self, db_path: String) raises:
        self.db_path = db_path
        var sqlite3 = Python.import_module("sqlite3")
        var conn = sqlite3.connect(db_path, timeout=5.0, isolation_level=None)
        try:
            _ = conn.execute("PRAGMA journal_mode=WAL")
            self.conn = conn
            self._ensure_schema()
        except e:
            # Schema failure (disk full, locked db) used to leak the just-
            # opened connection: nobody else closes it, and the next retry
            # opens another one.
            _ = conn.close()
            raise e

    def __init__(out self, *, deinit move: Self):
        self.db_path = move.db_path
        self.conn = move.conn

    def _ensure_schema(mut self) raises:
        """Create the three tables if they do not already exist."""
        _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS agent_approvals ("
            "approval_id TEXT PRIMARY KEY,"
            "message TEXT NOT NULL,"
            "tool_name TEXT NOT NULL,"
            "tool_args TEXT NOT NULL,"
            "tool_call_id TEXT NOT NULL,"
            "task_id TEXT NOT NULL DEFAULT '',"
            "status TEXT NOT NULL,"
            "decided TEXT NOT NULL,"
            "created_at TEXT NOT NULL)"
        )
        _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS agent_tasks ("
            "task_id TEXT PRIMARY KEY,"
            "message TEXT NOT NULL,"
            "status TEXT NOT NULL,"
            "approval_id TEXT NOT NULL DEFAULT '',"
            "content TEXT NOT NULL DEFAULT '',"
            "error TEXT NOT NULL DEFAULT '',"
            "created_at TEXT NOT NULL,"
            "updated_at TEXT NOT NULL)"
        )
        _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS agent_events ("
            "seq INTEGER PRIMARY KEY AUTOINCREMENT,"
            "event TEXT NOT NULL,"
            "created_at TEXT NOT NULL)"
        )
        _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS agent_pipeline_runs ("
            "run_id TEXT PRIMARY KEY,"
            "name TEXT NOT NULL,"
            "input TEXT NOT NULL,"
            "status TEXT NOT NULL,"
            "output TEXT NOT NULL DEFAULT '',"
            "error TEXT NOT NULL DEFAULT '',"
            "created_at TEXT NOT NULL,"
            "updated_at TEXT NOT NULL)"
        )
        _ = self.conn.execute(
            "CREATE TABLE IF NOT EXISTS agent_sessions ("
            "session_id TEXT PRIMARY KEY,"
            "title TEXT NOT NULL DEFAULT '',"
            "messages TEXT NOT NULL,"
            "token_budget INTEGER NOT NULL DEFAULT 0,"
            "created_at TEXT NOT NULL,"
            "updated_at TEXT NOT NULL)"
        )

    def close(mut self):
        """Close the underlying SQLite connection.

        Covenant: idempotent (Python ``sqlite3`` tolerates repeated
        ``close()``) and never raises.  Ownership: this object owns its
        ``conn`` exclusively (``Movable``, not copyable).  Call
        ``close()`` explicitly once the persistence layer is done —
        automatic close-on-destroy is unsafe under Mojo move semantics
        (a moved-from source can outlive the destination and
        double-close).
        """
        try:
            _ = self.conn.close()
        except:
            pass


# ══════════════════════════════════════════════════════════════════════════════
# Approvals
# ══════════════════════════════════════════════════════════════════════════════


def _approval_cols() -> String:
    """Column list for the agent_approvals table (SQL snippet)."""
    return (
        "approval_id, message, tool_name, tool_args, tool_call_id, "
        "task_id, status, decided, created_at"
    )


def persist_upsert_approval(
    conn: PythonObject,
    approval_id: String,
    message: String,
    tool_name: String,
    tool_args: String,
    tool_call_id: String,
    task_id: String,
    status: String,
    decided: String,
) raises:
    """Insert or replace one approval row (created_at refreshed)."""
    var sql = (
        "INSERT OR REPLACE INTO agent_approvals ("
        + _approval_cols()
        + ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
    )
    var params = Python.list()
    params.append(PythonObject(approval_id))
    params.append(PythonObject(message))
    params.append(PythonObject(tool_name))
    params.append(PythonObject(tool_args))
    params.append(PythonObject(tool_call_id))
    params.append(PythonObject(task_id))
    params.append(PythonObject(status))
    params.append(PythonObject(decided))
    params.append(PythonObject(_now_iso()))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_update_approval(
    conn: PythonObject,
    approval_id: String,
    status: String,
    decided: String,
) raises:
    """Update an approval's status/decided (approve/reject/complete/fail)."""
    var sql = (
        "UPDATE agent_approvals SET status = ?, decided = ? "
        "WHERE approval_id = ?"
    )
    var params = Python.list()
    params.append(PythonObject(status))
    params.append(PythonObject(decided))
    params.append(PythonObject(approval_id))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def _approval_row_to_dict(row: PythonObject) raises -> PythonObject:
    """Convert one approval tuple row to a dict (or Python None).

    ``fetchone()`` yields ``None`` when nothing matched, so the two cases
    have to be told apart; ``sqlite3`` hands rows back as tuples, so
    ``isinstance`` does it in one builtins call.
    """
    var builtins = Python.import_module("builtins")
    if Int(py=Python.int(builtins.isinstance(row, builtins.tuple))) == 0:
        return PythonObject(None)

    var d = Python.dict()
    _ = d.__setitem__("approval_id", value=row.__getitem__(Python.int(0)))
    _ = d.__setitem__("message", value=row.__getitem__(Python.int(1)))
    _ = d.__setitem__("tool_name", value=row.__getitem__(Python.int(2)))
    _ = d.__setitem__("tool_args", value=row.__getitem__(Python.int(3)))
    _ = d.__setitem__("tool_call_id", value=row.__getitem__(Python.int(4)))
    _ = d.__setitem__("task_id", value=row.__getitem__(Python.int(5)))
    _ = d.__setitem__("status", value=row.__getitem__(Python.int(6)))
    _ = d.__setitem__("decided", value=row.__getitem__(Python.int(7)))
    _ = d.__setitem__("created_at", value=row.__getitem__(Python.int(8)))
    return d


def persist_load_approval(
    conn: PythonObject, approval_id: String
) raises -> PythonObject:
    """Return one approval as a dict, or Python None if unknown."""
    var sql = "SELECT " + _approval_cols() + " FROM agent_approvals WHERE approval_id = ?"
    var params = Python.list()
    params.append(PythonObject(approval_id))
    var cursor = conn.execute(sql, _params(params))
    var row = cursor.fetchone()
    return _approval_row_to_dict(row)


def persist_load_pending(conn: PythonObject) raises -> PythonObject:
    """Return all ``pending``/``approved`` approvals as a list of dicts."""
    var sql = (
        "SELECT " + _approval_cols()
        + " FROM agent_approvals WHERE status IN ('pending', 'approved')"
        + " ORDER BY created_at"
    )
    var cursor = conn.execute(sql, Python.list())
    var rows = cursor.fetchall()
    var out = Python.list()
    var n = Int(py=Python.int(rows.__len__()))
    for i in range(n):
        _ = out.append(_approval_row_to_dict(rows.__getitem__(Python.int(i))))
    return out


# ══════════════════════════════════════════════════════════════════════════════
# Tasks
# ══════════════════════════════════════════════════════════════════════════════


def _task_cols() -> String:
    """Column list for the agent_tasks table (SQL snippet)."""
    return (
        "task_id, message, status, approval_id, content, error, "
        "created_at, updated_at"
    )


def persist_save_task(
    conn: PythonObject,
    task_id: String,
    message: String,
    status: String,
    approval_id: String,
    content: String,
    error: String,
) raises:
    """Insert or replace one task row (created_at/updated_at = now)."""
    var sql = (
        "INSERT OR REPLACE INTO agent_tasks ("
        + _task_cols()
        + ") VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
    )
    var now = _now_iso()
    var params = Python.list()
    params.append(PythonObject(task_id))
    params.append(PythonObject(message))
    params.append(PythonObject(status))
    params.append(PythonObject(approval_id))
    params.append(PythonObject(content))
    params.append(PythonObject(error))
    params.append(PythonObject(now))
    params.append(PythonObject(now))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_update_task(
    conn: PythonObject,
    task_id: String,
    status: String,
    content: String,
    error: String,
) raises:
    """Update a task's status/content/error and bump updated_at."""
    var sql = (
        "UPDATE agent_tasks SET status = ?, content = ?, error = ?, "
        "updated_at = ? WHERE task_id = ?"
    )
    var params = Python.list()
    params.append(PythonObject(status))
    params.append(PythonObject(content))
    params.append(PythonObject(error))
    params.append(PythonObject(_now_iso()))
    params.append(PythonObject(task_id))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_link_task_approval(
    conn: PythonObject,
    task_id: String,
    approval_id: String,
) raises:
    """Link a task to its approval and bump updated_at.

    Called when a run pauses: the task was recorded as ``running``, then
    the approval is minted and this helper records which approval the
    task is waiting on (visible via ``GET /agent/tasks/{id}``).
    """
    var sql = "UPDATE agent_tasks SET approval_id = ?, updated_at = ? WHERE task_id = ?"
    var params = Python.list()
    params.append(PythonObject(approval_id))
    params.append(PythonObject(_now_iso()))
    params.append(PythonObject(task_id))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def _task_row_to_dict(row: PythonObject) raises -> PythonObject:
    """Convert one task tuple row to a dict (or Python None)."""
    var builtins = Python.import_module("builtins")
    if Int(py=Python.int(builtins.isinstance(row, builtins.tuple))) == 0:
        return PythonObject(None)

    var d = Python.dict()
    _ = d.__setitem__("task_id", value=row.__getitem__(Python.int(0)))
    _ = d.__setitem__("message", value=row.__getitem__(Python.int(1)))
    _ = d.__setitem__("status", value=row.__getitem__(Python.int(2)))
    _ = d.__setitem__("approval_id", value=row.__getitem__(Python.int(3)))
    _ = d.__setitem__("content", value=row.__getitem__(Python.int(4)))
    _ = d.__setitem__("error", value=row.__getitem__(Python.int(5)))
    _ = d.__setitem__("created_at", value=row.__getitem__(Python.int(6)))
    _ = d.__setitem__("updated_at", value=row.__getitem__(Python.int(7)))
    return d


def persist_load_task(
    conn: PythonObject, task_id: String
) raises -> PythonObject:
    """Return one task as a dict, or Python None if unknown."""
    var sql = "SELECT " + _task_cols() + " FROM agent_tasks WHERE task_id = ?"
    var params = Python.list()
    params.append(PythonObject(task_id))
    var cursor = conn.execute(sql, _params(params))
    var row = cursor.fetchone()
    return _task_row_to_dict(row)


def persist_list_tasks(conn: PythonObject, limit: Int) raises -> PythonObject:
    """Return up to *limit* tasks, newest first, as a list of dicts."""
    var sql = (
        "SELECT " + _task_cols()
        + " FROM agent_tasks ORDER BY created_at DESC LIMIT ?"
    )
    var params = Python.list()
    params.append(PythonObject(String(limit)))
    var cursor = conn.execute(sql, _params(params))
    var rows = cursor.fetchall()
    var out = Python.list()
    var n = Int(py=Python.int(rows.__len__()))
    for i in range(n):
        _ = out.append(_task_row_to_dict(rows.__getitem__(Python.int(i))))
    return out


# ══════════════════════════════════════════════════════════════════════════════
# SSE events
# ══════════════════════════════════════════════════════════════════════════════


def persist_append_event(conn: PythonObject, frame: String) raises:
    """Append one already-formatted SSE frame to the event history."""
    var sql = "INSERT INTO agent_events (event, created_at) VALUES (?, ?)"
    var params = Python.list()
    params.append(PythonObject(frame))
    params.append(PythonObject(_now_iso()))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_load_events(
    conn: PythonObject, limit: Int = 0
) raises -> PythonObject:
    """Return persisted event frames in publish order (list of str).

    With *limit* > 0, only the **newest** *limit* frames are loaded —
    the window a subscriber replay can actually use, since the
    subscriber queue drops anything older than its ``maxlen`` anyway.
    Callers pass their queue capacity (``SSE_SUBSCRIBER_QUEUE_MAX``);
    ``limit <= 0`` keeps the old whole-table behaviour for callers that
    genuinely want every frame.
    """
    var rows: PythonObject
    if limit > 0:
        var sql = "SELECT event FROM agent_events ORDER BY seq DESC LIMIT ?"
        var params = Python.list()
        params.append(PythonObject(limit))
        rows = conn.execute(sql, _params(params)).fetchall()
    else:
        rows = conn.execute(
            "SELECT event FROM agent_events ORDER BY seq", Python.list()
        ).fetchall()
    var out = Python.list()
    var n = Int(py=Python.int(rows.__len__()))
    for i in range(n):
        var idx = i
        if limit > 0:
            # DESC read: walk it backwards so publish order is preserved.
            idx = n - 1 - i
        _ = out.append(
            rows.__getitem__(Python.int(idx)).__getitem__(Python.int(0))
        )
    return out


# ══════════════════════════════════════════════════════════════════════════════
# Pipeline runs
# ══════════════════════════════════════════════════════════════════════════════


def _pipeline_run_cols() -> String:
    """Column list for the agent_pipeline_runs table (SQL snippet)."""
    return "run_id, name, input, status, output, error, created_at, updated_at"


def _pipeline_run_row_to_dict(row: PythonObject) raises -> PythonObject:
    """Convert one pipeline-run tuple row to a dict (or Python None)."""
    var builtins = Python.import_module("builtins")
    if Int(py=Python.int(builtins.isinstance(row, builtins.tuple))) == 0:
        return PythonObject(None)

    var d = Python.dict()
    _ = d.__setitem__("run_id", value=row.__getitem__(Python.int(0)))
    _ = d.__setitem__("name", value=row.__getitem__(Python.int(1)))
    _ = d.__setitem__("input", value=row.__getitem__(Python.int(2)))
    _ = d.__setitem__("status", value=row.__getitem__(Python.int(3)))
    _ = d.__setitem__("output", value=row.__getitem__(Python.int(4)))
    _ = d.__setitem__("error", value=row.__getitem__(Python.int(5)))
    _ = d.__setitem__("created_at", value=row.__getitem__(Python.int(6)))
    _ = d.__setitem__("updated_at", value=row.__getitem__(Python.int(7)))
    return d


def persist_save_pipeline_run(
    conn: PythonObject,
    run_id: String,
    name: String,
    input: String,
    created_at: String,
) raises:
    """Insert a new pipeline run in ``running`` state."""
    var sql = (
        "INSERT INTO agent_pipeline_runs (run_id, name, input, status, "
        "output, error, created_at, updated_at) VALUES (?, ?, ?, 'running', "
        "'', '', ?, ?)"
    )
    var params = Python.list()
    params.append(PythonObject(run_id))
    params.append(PythonObject(name))
    params.append(PythonObject(input))
    params.append(PythonObject(created_at))
    params.append(PythonObject(created_at))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_update_pipeline_run(
    conn: PythonObject,
    run_id: String,
    status: String,
    output: String,
    error: String,
    updated_at: String,
) raises:
    """Update a pipeline run's terminal state (completed / failed)."""
    var sql = (
        "UPDATE agent_pipeline_runs SET status = ?, output = ?, error = ?, "
        "updated_at = ? WHERE run_id = ?"
    )
    var params = Python.list()
    params.append(PythonObject(status))
    params.append(PythonObject(output))
    params.append(PythonObject(error))
    params.append(PythonObject(updated_at))
    params.append(PythonObject(run_id))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def persist_load_pipeline_run(
    conn: PythonObject, run_id: String
) raises -> PythonObject:
    """Return one pipeline run as a dict, or Python None if unknown."""
    var sql = (
        "SELECT " + _pipeline_run_cols()
        + " FROM agent_pipeline_runs WHERE run_id = ?"
    )
    var params = Python.list()
    params.append(PythonObject(run_id))
    var cursor = conn.execute(sql, _params(params))
    var row = cursor.fetchone()
    return _pipeline_run_row_to_dict(row)


def persist_list_pipeline_runs(
    conn: PythonObject, name: String, limit: Int
) raises -> PythonObject:
    """Return up to *limit* runs of pipeline *name*, newest first."""
    var sql = (
        "SELECT " + _pipeline_run_cols()
        + " FROM agent_pipeline_runs WHERE name = ? "
        + "ORDER BY created_at DESC LIMIT ?"
    )
    var params = Python.list()
    params.append(PythonObject(name))
    params.append(PythonObject(String(limit)))
    var cursor = conn.execute(sql, _params(params))
    var rows = cursor.fetchall()
    var out = Python.list()
    var n = Int(py=Python.int(rows.__len__()))
    for i in range(n):
        _ = out.append(_pipeline_run_row_to_dict(rows.__getitem__(Python.int(i))))
    return out


# ══════════════════════════════════════════════════════════════════════════════
# Sessions (multi-turn history + compaction)
# ══════════════════════════════════════════════════════════════════════════════


def persist_save_session(
    conn: PythonObject,
    session_id: String,
    title: String,
    messages: String,
    token_budget: Int,
    created_at: String,
) raises:
    """Upsert one agent session (full message history as JSON text)."""
    var now = _now_iso()
    var sql = (
        "INSERT INTO agent_sessions (session_id, title, messages, "
        "token_budget, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?) "
        "ON CONFLICT(session_id) DO UPDATE SET title = excluded.title, "
        "messages = excluded.messages, token_budget = excluded.token_budget, "
        "updated_at = excluded.updated_at"
    )
    var params = Python.list()
    params.append(PythonObject(session_id))
    params.append(PythonObject(title))
    params.append(PythonObject(messages))
    params.append(PythonObject(String(token_budget)))
    params.append(PythonObject(created_at))
    params.append(PythonObject(now))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor


def _session_row_to_dict(row: PythonObject) raises -> PythonObject:
    """Convert one session tuple row to a dict (or Python None)."""
    var builtins = Python.import_module("builtins")
    if Int(py=Python.int(builtins.isinstance(row, builtins.tuple))) == 0:
        return PythonObject(None)

    var d = Python.dict()
    _ = d.__setitem__("session_id", value=row.__getitem__(Python.int(0)))
    _ = d.__setitem__("title", value=row.__getitem__(Python.int(1)))
    _ = d.__setitem__("messages", value=row.__getitem__(Python.int(2)))
    _ = d.__setitem__("token_budget", value=row.__getitem__(Python.int(3)))
    _ = d.__setitem__("created_at", value=row.__getitem__(Python.int(4)))
    _ = d.__setitem__("updated_at", value=row.__getitem__(Python.int(5)))
    return d


def persist_load_session(
    conn: PythonObject, session_id: String
) raises -> PythonObject:
    """Return one session as a dict, or Python None if unknown."""
    var sql = (
        "SELECT session_id, title, messages, token_budget, created_at, "
        "updated_at FROM agent_sessions WHERE session_id = ?"
    )
    var params = Python.list()
    params.append(PythonObject(session_id))
    var cursor = conn.execute(sql, _params(params))
    var row = cursor.fetchone()
    return _session_row_to_dict(row)


def persist_list_sessions(conn: PythonObject, limit: Int) raises -> PythonObject:
    """Return up to *limit* sessions, newest first, as a list of dicts."""
    var sql = (
        "SELECT session_id, title, messages, token_budget, created_at, "
        "updated_at FROM agent_sessions ORDER BY updated_at DESC LIMIT ?"
    )
    var params = Python.list()
    params.append(PythonObject(String(limit)))
    var cursor = conn.execute(sql, _params(params))
    var rows = cursor.fetchall()
    var out = Python.list()
    var n = Int(py=Python.int(rows.__len__()))
    for i in range(n):
        _ = out.append(_session_row_to_dict(rows.__getitem__(Python.int(i))))
    return out


def persist_delete_session(conn: PythonObject, session_id: String) raises:
    """Delete one session row (idempotent)."""
    var sql = "DELETE FROM agent_sessions WHERE session_id = ?"
    var params = Python.list()
    params.append(PythonObject(session_id))
    var cursor = conn.execute(sql, _params(params))
    _ = cursor
