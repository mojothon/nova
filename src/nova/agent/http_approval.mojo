# ── Agent — approval gate: pause/resume + approve/reject/status (internal) ──
# Human-in-the-loop: paused tool calls, the approval store helpers and
# the ``_build_agent``/``_install_approval`` construction helpers shared
# with the main agent handlers.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List, Optional
from std.memory import Pointer
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response

from nova.agent.agent import Agent, AgentResult, approval_prefix
from nova.mcp.client import McpClient
from nova.a2a.client import A2AClient
from nova.agent.state_cell import AgentStateCell
from nova.agent.store import (
    AgentPersistence,
    persist_upsert_approval,
    persist_update_approval,
    persist_load_approval,
    persist_load_pending,
    persist_save_task,
    persist_update_task,
    persist_link_task_approval,
    persist_load_task,
    persist_list_tasks,
    persist_append_event,
    persist_load_events,
)
from nova.agent.state_cell import ApprovalEntry, ApprovalGate
from nova.agent.http_state import (
    _approval_get,
    _approval_has,
    _approval_id_for_message,
    _approval_set_field,
    agent_cell,
    _get_int,
    _get_str,
    _is_configured,
    _is_none,
    _persist_conn,
)
from nova.agent.http_events import _emit_approval_event


# ══════════════════════════════════════════════════════════════════════════════
# Agent construction
# ══════════════════════════════════════════════════════════════════════════════


def _build_agent(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin]
) raises -> Agent:
    """Rebuild a fresh ``Agent`` from the persisted config."""
    var agent = Agent(
        llm_url=_get_str(cell, "llm_url"),
        api_key=_get_str(cell, "api_key"),
        model=_get_str(cell, "model"),
        system_prompt=_get_str(cell, "system_prompt"),
        max_turns=_get_int(cell, "max_turns", 8),
        timeout_ms=_get_int(cell, "timeout_ms", 30_000),
    )
    var urls = cell[].obj_get("mcp_urls")
    var n = Int(py=Python.int(urls.__len__()))
    for i in range(n):
        var url = String(urls.__getitem__(PythonObject(i)))
        agent.add_mcp(McpClient(url))
    var peer_list = cell[].obj_get("peers")
    var pn = Int(py=Python.int(peer_list.__len__()))
    for i in range(pn):
        var pname = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("name"), PythonObject("")
            )
        )
        var purl = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("url"), PythonObject("")
            )
        )
        var pdesc = String(
            peer_list.__getitem__(PythonObject(i)).get(
                PythonObject("description"), PythonObject("")
            )
        )
        if pname != "" and purl != "":
            agent.add_peer(pname, A2AClient(purl), pdesc)
    return agent^


def _install_approval(
    mut agent: Agent, cell: Pointer[AgentStateCell, MutUntrackedOrigin]
):
    """Gate tool calls behind recorded human-approval decisions.

    The gate used to be a Python lambda closed over the store dict and
    called once per tool call — the hottest Python call in the agent
    loop.  It is a Mojo :class:`ApprovalGate` holding the cell's address
    now, so the engine decides "approve"/"wait" without CPython.
    """
    agent.approval_gate = ApprovalGate(cell, True)


def agent_approve_handler(req: NovaRequest) raises -> Response:
    """Approve a paused tool call and resume the run (replay).

    ``200 {status:"completed", approval_id, content, turns, tool_calls,
    trace}`` on success; ``404`` for an unknown approval id; ``409`` if
    the approval was already decided; ``502`` if the resumed run fails
    or the replay diverges.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var approval_id = req.param("approval_id")
    var entry = _approval_get(approval_id)
    if not _approval_has(approval_id):
        return nova_json('{"error":"unknown approval_id"}', 404)
    var status = entry.status
    if status != "pending":
        return nova_json('{"error":"approval already decided (' + status + ')"}', 409)

    # Record the human decision, then replay the run with it applied.
    _approval_set_field(approval_id, "decided", "yes")
    _approval_set_field(approval_id, "status", "approved")
    _emit_approval_event(
        "approval.approved",
        approval_id,
        tool_name=entry.field("tool_name"),
        tool_args=entry.field("tool_args"),
    )
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_update_approval(persist_conn, approval_id, "approved", "yes")
    var message = entry.field("message")
    var cell = agent_cell()
    var agent = _build_agent(cell)
    _install_approval(agent, cell)
    try:
        var result = agent.run(message)
        _approval_set_field(approval_id, "status", "completed")
        if not _is_none(persist_conn):
            persist_update_approval(persist_conn, approval_id, "completed", "yes")
            var tsk = entry.field("task_id")
            if tsk != "":
                persist_update_task(persist_conn, tsk, "completed", result.content, "")
        _emit_approval_event("approval.completed", approval_id, content=result.content)
        return nova_json(
            _completed_json(approval_id, result, entry.field("task_id")), 200
        )
    except e:
        _approval_set_field(approval_id, "status", "failed")
        if not _is_none(persist_conn):
            persist_update_approval(persist_conn, approval_id, "failed", "yes")
            var tsk2 = entry.field("task_id")
            if tsk2 != "":
                persist_update_task(persist_conn, tsk2, "failed", "", String(e))
        _emit_approval_event("approval.failed", approval_id, error=String(e))
        return nova_json('{"error":"' + String(e) + '"}', 502)


def agent_reject_handler(req: NovaRequest) raises -> Response:
    """Reject a paused tool call — the tool is never invoked.

    ``200 {status:"rejected", approval_id, tool}``; ``404`` for an
    unknown approval id; ``409`` if the approval was already decided.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var approval_id = req.param("approval_id")
    var entry = _approval_get(approval_id)
    if not _approval_has(approval_id):
        return nova_json('{"error":"unknown approval_id"}', 404)
    var status = entry.status
    if status != "pending":
        return nova_json('{"error":"approval already decided (' + status + ')"}', 409)

    _approval_set_field(approval_id, "decided", "yes")
    _approval_set_field(approval_id, "status", "rejected")
    _emit_approval_event(
        "approval.rejected",
        approval_id,
        tool_name=entry.field("tool_name"),
        tool_args=entry.field("tool_args"),
    )
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_update_approval(persist_conn, approval_id, "rejected", "yes")
        var tsk = entry.field("task_id")
        if tsk != "":
            persist_update_task(persist_conn, tsk, "rejected", "", "")
    return nova_json(_rejected_json(approval_id, entry), 200)


def agent_status_handler(req: NovaRequest) raises -> Response:
    """Poll an approval's state: ``200 {status, approval_id, tool}``.

    Status is one of ``pending`` / ``approved`` / ``rejected`` /
    ``completed`` / ``failed``; ``404`` for an unknown approval id.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var approval_id = req.param("approval_id")
    var entry = _approval_get(approval_id)
    if not _approval_has(approval_id):
        return nova_json('{"error":"unknown approval_id"}', 404)

    var obj = loads("{}")
    obj.set("status", Value(entry.status))
    obj.set("approval_id", Value(approval_id))
    var tool = loads("{}")
    tool.set("name", Value(entry.field("tool_name")))
    obj.set("tool", tool)
    return nova_json(dumps(obj), 200)


# ══════════════════════════════════════════════════════════════════════════════
# Approval store helpers
# ══════════════════════════════════════════════════════════════════════════════


def _new_approval_id() raises -> String:
    return "appr-" + random_hex(6)


def _pause_for_approval(message: String, em: String, task_id: String) raises -> Response:
    """Build the ``202`` response for a run that paused on a tool call.

    Creates the pending approval entry keyed by a fresh id (linked to
    *task_id*, the run that paused).  If an entry for the same message
    already exists, the run is a replay that diverged (the recorded
    approval was for a different tool) — answer ``502`` instead of
    minting a second approval.
    """
    var cell = agent_cell()
    var existing = _approval_id_for_message(message)
    if existing != "":
        return nova_json(
            '{"error":"agent diverged during approval replay"}', 502
        )

    var prefix_len = approval_prefix().byte_length()
    var payload = loads(String(em[byte = prefix_len : em.byte_length()]))
    var approval_id = _new_approval_id()
    var entry = ApprovalEntry()
    entry.message = message
    entry.tool_name = payload["name"].string_value()
    entry.tool_args = payload["arguments"].string_value()
    entry.tool_call_id = payload["id"].string_value()
    entry.task_id = task_id
    entry.status = "pending"
    entry.decided = "no"
    cell[].approval_put(approval_id, entry)
    # Persist the pending approval + flip the run to awaiting_approval.
    var conn = _persist_conn()
    if not _is_none(conn):
        persist_upsert_approval(
            conn,
            approval_id,
            message,
            entry.field("tool_name"),
            entry.field("tool_args"),
            entry.field("tool_call_id"),
            task_id,
            "pending",
            "no",
        )
        persist_update_task(conn, task_id, "awaiting_approval", "", "")
        persist_link_task_approval(conn, task_id, approval_id)
    _notify_on_pause(
        approval_id,
        entry.field("tool_name"),
        entry.field("tool_args"),
    )
    _emit_approval_event(
        "approval.paused",
        approval_id,
        tool_name=entry.field("tool_name"),
        tool_args=entry.field("tool_args"),
    )
    return nova_json(_awaiting_json(approval_id, entry, task_id), 202)


def _notify_on_pause(
    approval_id: String, tool_name: String, tool_args: String
) raises:
    """Fire the configured ``on_pause`` callback, best effort.

    The callback receives ``(approval_id, tool_name, tool_args)``.
    Exceptions raised inside the callback are swallowed so the ``202``
    response is never affected.
    """
    var on_pause = agent_cell()[].obj_get("on_pause")
    var b = Python.import_module("builtins")
    var is_none = Int(
        py=Python.int(b.id(on_pause) == b.id(Python.none()))
    )
    if is_none != 0:
        return
    try:
        var discard = on_pause(
            PythonObject(approval_id),
            PythonObject(tool_name),
            PythonObject(tool_args),
        )
        _ = discard  # suppress unused-result warning
    except:
        pass


# ══════════════════════════════════════════════════════════════════════════════
# Serialization
# ══════════════════════════════════════════════════════════════════════════════


def _result_to_json(result: AgentResult, task_id: String) raises -> String:
    """Serialize an ``AgentResult`` as JSON (with the run's task id).

    Includes the run's token usage and USD cost (``cost_usd`` is a
    fixed-point string, e.g. ``"0.000048"``, to avoid float artifacts),
    the failover count, and the tool-call audit trail (timestamps,
    durations, success flags and approval decisions).
    """
    var obj = loads("{}")
    obj.set("content", Value(result.content))
    obj.set("turns", Value(result.turns))
    obj.set("tool_calls", Value(result.tool_calls))
    obj.set("task_id", Value(task_id))
    obj.set("prompt_tokens", Value(result.prompt_tokens))
    obj.set("completion_tokens", Value(result.completion_tokens))
    obj.set("fallbacks", Value(result.fallbacks))
    var cost_str = String(
        Python.import_module("builtins").format(
            PythonObject(result.cost), PythonObject(".6f")
        )
    )
    obj.set("cost_usd", Value(cost_str))
    var trace = loads("[]")
    for i in range(len(result.trace)):
        var t = result.trace[i].copy()
        var t_obj = loads("{}")
        t_obj.set("step", Value(t.step))
        t_obj.set("tool_name", Value(t.tool_name))
        t_obj.set("tool_args", Value(t.tool_args))
        t_obj.set("tool_result", Value(t.tool_result))
        trace.append(t_obj)
    obj.set("trace", trace)
    var audit = loads("[]")
    for i in range(len(result.audit)):
        var a = result.audit[i].copy()
        var a_obj = loads("{}")
        a_obj.set("step", Value(a.step))
        a_obj.set("tool_name", Value(a.tool_name))
        a_obj.set("tool_args", Value(a.tool_args))
        a_obj.set("tool_result", Value(a.tool_result))
        a_obj.set("ts_ms", Value(a.ts_ms))
        a_obj.set("duration_ms", Value(a.duration_ms))
        a_obj.set("ok", Value(a.ok))
        a_obj.set("decision", Value(a.decision))
        audit.append(a_obj)
    obj.set("audit", audit)
    return dumps(obj)


def _awaiting_json(
    approval_id: String, entry: ApprovalEntry, task_id: String
) raises -> String:
    var obj = loads("{}")
    obj.set("status", Value("awaiting_approval"))
    obj.set("approval_id", Value(approval_id))
    obj.set("task_id", Value(task_id))
    var tool = loads("{}")
    tool.set("name", Value(entry.field("tool_name")))
    tool.set("arguments", Value(entry.field("tool_args")))
    obj.set("tool", tool)
    return dumps(obj)


def _completed_json(
    approval_id: String, result: AgentResult, task_id: String
) raises -> String:
    var obj = loads(_result_to_json(result, task_id))
    obj.set("status", Value("completed"))
    obj.set("approval_id", Value(approval_id))
    return dumps(obj)


def _task_json(row: PythonObject) raises -> String:
    """Serialize a persisted task row (dict) as JSON, omitting empties."""
    var obj = loads("{}")
    obj.set("task_id", Value(String(row["task_id"])))
    obj.set("message", Value(String(row["message"])))
    obj.set("status", Value(String(row["status"])))
    obj.set("created_at", Value(String(row["created_at"])))
    obj.set("updated_at", Value(String(row["updated_at"])))
    if String(row["approval_id"]) != "":
        obj.set("approval_id", Value(String(row["approval_id"])))
    if String(row["content"]) != "":
        obj.set("content", Value(String(row["content"])))
    if String(row["error"]) != "":
        obj.set("error", Value(String(row["error"])))
    return dumps(obj)


def _rejected_json(approval_id: String, entry: ApprovalEntry) raises -> String:
    var obj = loads("{}")
    obj.set("status", Value("rejected"))
    obj.set("approval_id", Value(approval_id))
    var tool = loads("{}")
    tool.set("name", Value(entry.field("tool_name")))
    tool.set("arguments", Value(entry.field("tool_args")))
    obj.set("tool", tool)
    return dumps(obj)
