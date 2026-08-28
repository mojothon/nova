# ── Agent — HTTP state + SQLite persistence helpers (internal) ──────────
# ``sys._nova_agent`` store accessors and the SQLite persistence wiring
# shared by every ``/agent`` HTTP handler.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.python import Python, PythonObject
from json.prelude import loads, dumps
from nova.core.rand import random_hex
from nova.agent.store import AgentPersistence, persist_load_pending


# ══════════════════════════════════════════════════════════════════════════════
# Config store (sys._nova_agent)
# ══════════════════════════════════════════════════════════════════════════════


def _agent_store() raises -> PythonObject:
    """Get or create the agent config store in ``sys._nova_agent``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_agent'))")(sys)
    if Int(py=has_it) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_agent', {})")(sys)
    return Python.evaluate("lambda s: s._nova_agent")(sys)


def _approval_store() raises -> PythonObject:
    """Get or create the approval store in ``sys._nova_agent_approvals``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_agent_approvals'))")(
        sys
    )
    if Int(py=has_it) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_agent_approvals', {})")(sys)
    return Python.evaluate("lambda s: s._nova_agent_approvals")(sys)


def _set(store: PythonObject, key: String, value: PythonObject) raises:
    Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject(key), value
    )


def _get_str(store: PythonObject, key: String) raises -> String:
    var v = Python.evaluate("lambda d, k: d.get(k, '')")(store, PythonObject(key))
    return String(v)


def _get_int(store: PythonObject, key: String, default: Int) raises -> Int:
    var v = Python.evaluate("lambda d, k, dv: int(d.get(k, dv))")(
        store, PythonObject(key), PythonObject(String(default))
    )
    return Int(py=v)


def _is_configured() raises -> Bool:
    var store = _agent_store()
    var has = Python.evaluate("lambda d: int('llm_url' in d)")(store)
    return Int(py=has) == 1


# ══════════════════════════════════════════════════════════════════════════════
# SQLite persistence (approvals / tasks / SSE history)
# ══════════════════════════════════════════════════════════════════════════════


def _db_path() raises -> String:
    """Return the configured SQLite db path ('' when persistence is off)."""
    return _get_str(_agent_store(), "db_path")


def _persist_conn() raises -> PythonObject:
    """Return the shared SQLite connection, or Python None.

    The connection is created once from ``db_path`` (schema ensured) and
    cached in ``sys._nova_agent['persist_conn']``; handlers share one
    WAL-mode connection so approvals/tasks/events stay consistent.
    """
    var store = _agent_store()
    var db = _get_str(store, "db_path")
    if db == "":
        return Python.evaluate("lambda: None")()
    var conn = Python.evaluate("lambda d: d.get('persist_conn')")(store)
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(conn))
    )
    if is_none != 0:
        var p = AgentPersistence(db)
        _set(store, "persist_conn", p.conn.copy())
        return p.conn.copy()
    return conn


def _new_task_id() raises -> String:
    """Mint a fresh task id (``task-<12 hex chars>``) via native CSPRNG."""
    return "task-" + random_hex(6)


def _is_none(v: PythonObject) raises -> Bool:
    return Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(v))) != 0


def _entry_get_str(entry: PythonObject, key: String) raises -> String:
    return String(Python.evaluate("lambda e, k: e.get(k, '')")(
        entry, PythonObject(key)
    ))


def _entry_set(entry: PythonObject, key: String, value: PythonObject) raises:
    Python.evaluate("lambda e, k, v: e.__setitem__(k, v)")(
        entry, PythonObject(key), value
    )


def _entry_status(entry: PythonObject) raises -> String:
    return _entry_get_str(entry, "status")


def _entry_id_for_message(store: PythonObject, message: String) raises -> String:
    """Return the id of an *in-flight* approval entry carrying *message*.

    Only ``pending``/``approved`` entries count — an entry in a terminal
    state (``completed``/``rejected``/``failed``) belongs to an earlier
    run of the same message and must not block a fresh one.
    """
    var found = Python.evaluate(
        "lambda d, m: next("
        "(k for k, v in d.items() if v.get('message') == m "
        " and v.get('status') in ('pending', 'approved')), '')"
    )(store, PythonObject(message))
    var found_str = String(found)
    if found_str == "":
        # With persistence an in-flight approval may live only on disk
        # (recovered lazily after a restart) — check there too.
        var conn = _persist_conn()
        if not _is_none(conn):
            var pending = persist_load_pending(conn)
            var fid = Python.evaluate(
                "lambda rs, m: next("
                "(r['approval_id'] for r in rs if r['message'] == m), '')"
            )(pending, PythonObject(message))
            return String(fid)
    return found_str


