# ── Agent — HTTP state + SQLite persistence helpers (internal) ──────────
# Accessors for the Mojo agent store (:mod:`nova.agent.state_cell`) and
# the SQLite persistence wiring shared by every ``/agent`` HTTP handler.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).
#
# The store itself is a Mojo cell now, not ``sys._nova_agent``; see
# :mod:`nova.agent.state_cell` for why and for what is still Python.

from std.python import Python, PythonObject

from nova.core.rand import random_hex
from nova.agent.state_cell import (
    AgentStateCell,
    ApprovalEntry,
    agent_state_global,
)
from nova.agent.store import (
    AgentPersistence,
    persist_load_approval,
    persist_load_pending,
)


# ══════════════════════════════════════════════════════════════════════════════
# The store
# ══════════════════════════════════════════════════════════════════════════════


def agent_cell() raises -> Pointer[AgentStateCell, MutUntrackedOrigin]:
    """The process-wide agent store (a Mojo cell, one per process)."""
    return agent_state_global()


def _set(cell: Pointer[AgentStateCell, MutUntrackedOrigin], key: String, value: String):
    """Write a text config value."""
    cell[].cfg_set(key, value)


def _set(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin],
    key: String,
    value: PythonObject,
):
    """Write a Python-valued slot (callback, list, connection)."""
    cell[].obj_set(key, value)


def _get_str(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin], key: String
) -> String:
    """Read a config value; missing keys read as ``''``."""
    return cell[].cfg_get(key)


def _get_int(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin], key: String, default: Int
) -> Int:
    """Read a config value as an integer."""
    return cell[].cfg_int(key, default)


def _obj_get(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin], key: String
) raises -> PythonObject:
    """Read a Python-valued slot, or ``None`` when unset."""
    return cell[].obj_get(key)


def _is_configured() raises -> Bool:
    """Whether ``agent_init`` has run (``llm_url`` is the marker)."""
    return agent_cell()[].has_cfg("llm_url")


def _is_none(v: PythonObject) raises -> Bool:
    # ``None`` is a singleton, so identity is ``id()`` equality: one builtin
    # lookup and a call instead of compiling a lambda. This is asked on every
    # request that touches the agent cell, and 79 call sites go through it.
    var b = Python.import_module("builtins")
    return Int(py=Python.int(b.id(v))) == Int(
        py=Python.int(b.id(PythonObject(None)))
    )


# ══════════════════════════════════════════════════════════════════════════════
# Approvals
# ══════════════════════════════════════════════════════════════════════════════


def _approval_has(approval_id: String) raises -> Bool:
    """Whether *approval_id* is in the store."""
    return agent_cell()[].approval_has(approval_id)


def _approval_get(approval_id: String) raises -> ApprovalEntry:
    """Return *approval_id*'s entry, or a blank one when it is unknown.

    Misses fall back to SQLite (lazy recovery after a restart) and the
    recovered row is written back into the store so the rest of the
    approval lifecycle (approve/reject/status) sees a normal entry.
    """
    var cell = agent_cell()
    if cell[].approval_has(approval_id):
        return cell[].approvals[approval_id]
    var conn = _persist_conn()
    if not _is_none(conn):
        var row = persist_load_approval(conn, approval_id)
        if not _is_none(row):
            var entry = ApprovalEntry()
            entry.message = _row_get(row, "message")
            entry.tool_name = _row_get(row, "tool_name")
            entry.tool_args = _row_get(row, "tool_args")
            entry.tool_call_id = _row_get(row, "tool_call_id")
            entry.task_id = _row_get(row, "task_id")
            entry.status = _row_get(row, "status")
            entry.decided = _row_get(row, "decided")
            cell[].approval_put(approval_id, entry)
            return entry
    return ApprovalEntry()


def _row_get(row: PythonObject, key: String) raises -> String:
    return String(
        Python.evaluate("lambda e, k: e.get(k, '')")(row, PythonObject(key))
    )


def _approval_put(approval_id: String, entry: ApprovalEntry) raises:
    """Insert or replace *approval_id*."""
    agent_cell()[].approval_put(approval_id, entry)


def _approval_set_field(
    approval_id: String, key: String, value: String
) raises:
    """Write one field of *approval_id*."""
    agent_cell()[].approval_set_field(approval_id, key, value)


def _approval_id_for_message(message: String) raises -> String:
    """Id of the *in-flight* approval carrying *message*, else ``''``.

    Only ``pending``/``approved`` entries count — an entry in a terminal
    state (``completed``/``rejected``/``failed``) belongs to an earlier
    run of the same message and must not block a fresh one.  With
    persistence an in-flight approval may live only on disk (recovered
    lazily after a restart), so SQLite is checked too.
    """
    var found = agent_cell()[].approval_id_for_message(message)
    if found != "":
        return found
    var conn = _persist_conn()
    if not _is_none(conn):
        var pending = persist_load_pending(conn)
        return String(
            Python.evaluate(
                "lambda rs, m: next("
                "(r['approval_id'] for r in rs if r['message'] == m), '')"
            )(pending, PythonObject(message))
        )
    return String("")


# ══════════════════════════════════════════════════════════════════════════════
# SQLite persistence (approvals / tasks / SSE history)
# ══════════════════════════════════════════════════════════════════════════════


def _db_path() raises -> String:
    """Return the configured SQLite db path ('' when persistence is off)."""
    return _get_str(agent_cell(), "db_path")


def _persist_conn() raises -> PythonObject:
    """Return the shared SQLite connection, or Python None.

    The connection is created once from ``db_path`` (schema ensured) and
    cached in the store's ``persist_conn`` slot; handlers share one
    WAL-mode connection so approvals/tasks/events stay consistent.
    """
    var cell = agent_cell()
    var db = _get_str(cell, "db_path")
    if db == "":
        return PythonObject(None)
    var conn = cell[].obj_get("persist_conn")
    if _is_none(conn):
        var p = AgentPersistence(db)
        cell[].obj_set("persist_conn", p.conn.copy())
        return p.conn.copy()
    return conn


def _new_task_id() raises -> String:
    """Mint a fresh task id (``task-<12 hex chars>``) via native CSPRNG."""
    return "task-" + random_hex(6)
