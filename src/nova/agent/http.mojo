"""Agent HTTP endpoints — expose the orchestration engine over Nova routes.

The ``/agent`` surface:

- ``POST /agent`` — run the agent against a configured LLM + MCP servers.
- ``POST /agent/stream`` — run the agent, streaming LLM text deltas as
  Server-Sent Events (``data:`` frames per delta, then a ``done`` event
  carrying the full ``AgentResult``).
- ``POST /agent/{approval_id}/approve`` — approve a paused tool call.
- ``POST /agent/{approval_id}/reject`` — reject a paused tool call.
- ``GET /agent/{approval_id}`` — poll an approval's state.

Human-in-the-loop: with ``agent_init(agent, require_approval=True)`` a
tool call the LLM requests pauses the run.  ``POST /agent`` then answers
``202 {"status":"awaiting_approval", "approval_id", "tool": {...}}`` and
the caller decides via ``approve``/``reject``.  Approval resumes the run
by replaying it with the recorded decision auto-applied; rejection
answers ``200 {"status":"rejected", ...}`` without ever invoking the
tool (echoing A2A's ``rejected`` task state).

Replay semantics: resuming re-runs the agent from the original message
with the approved tool auto-approved.  With a deterministic
tool-calling LLM this reproduces the paused run exactly; if a
non-deterministic model diverges and requests a different tool, the
replay answers ``502`` instead of silently executing something else.

Quick start::

    from nova.agent import Agent, McpClient, agent_init, register_agent

    var agent = Agent(llm_url="http://127.0.0.1:9000/v1", model="gpt-4o")
    agent.add_mcp(McpClient("http://127.0.0.1:8000/mcp"))
    agent_init(agent, require_approval=True)

    var app = Nova()
    register_agent(app)

Then::

    curl -X POST http://127.0.0.1:8080/agent \\
         -H 'Content-Type: application/json' \\
         -d '{"message": "What is 1 + 2?"}'        # → 202 awaiting_approval
    curl -X POST http://127.0.0.1:8080/agent/APPROVAL_ID/approve
"""

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.http.body import ChunkSource
from nova.http.cancel import Cancel
from nova.http.response import stream_response

from nova.app import Nova
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import (
    new_subscriber_queue,
    sse_bearer_ok,
    sse_unauthorized,
)

from nova.agent.agent import Agent, AgentResult, approval_prefix
from nova.agent.pipeline import AgentPipeline
from nova.mcp.client import McpClient
from nova.a2a.client import A2AClient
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
    persist_save_pipeline_run,
    persist_update_pipeline_run,
    persist_load_pipeline_run,
    persist_list_pipeline_runs,
)


# ══════════════════════════════════════════════════════════════════════════════
# Approval event bus (SSE push — HITL proactive notification)
# ══════════════════════════════════════════════════════════════════════════════
#
# Approval lifecycle events are published to an in-process event bus
# (the Mojo agent cell's frame history + per-subscriber
# ``{"queue": [...], "closed": bool}`` dicts in
# subscriber list).  ``GET /agent/events`` is a
# live SSE stream: it registers a subscriber (replaying history) and
# the reactor's writable edges pull frames through ``AgentEventSource``.
# Publishing is best-effort — a slow/dead subscriber never affects the
# HTTP response that triggered the event.


def agent_init(
    agent: Agent,
    require_approval: Bool = False,
    on_pause: Optional[PythonObject] = None,
    db_path: String = "",
    sse_token: String = "",
) raises:
    """Persist *agent*'s configuration for the ``/agent`` handlers.

    MCP client base URLs are copied out (clients are not shareable);
    the handlers rebuild fresh clients per request.  Ints/Bools are
    stored as strings so the Python store stays JSON-serializable;
    peer agents are copied out as ``{name, url, description}`` dicts.

    Args:
        agent: The engine configuration to persist.
        require_approval: When True, tool calls pause for a human
            decision (human-in-the-loop) — see the module docstring.
        on_pause: Optional Python callable ``(approval_id, tool_name,
            tool_args) -> None`` invoked whenever a run pauses for
            approval.  Use it to push notifications (webhook, SSE,
            log, ...) instead of relying on polling alone.  Failures in
            the callback are swallowed so they never affect the ``202``
            response.
        db_path: Optional SQLite file for durable state.  When set,
            approvals survive restarts (recovered lazily from disk), every
            ``POST /agent`` run is recorded as a task (``GET
            /agent/tasks`` / ``GET /agent/tasks/{id}``), and the SSE
            event log is replayed from disk to fresh subscribers.  Leave
            empty to keep everything in memory (current behaviour).
        sse_token: When non-empty, ``GET /agent/events`` requires it as
            ``Authorization: Bearer <token>`` or ``?token=<token>``
            (browser ``EventSource`` cannot set headers); otherwise the
            endpoint answers ``401``.  Leave empty to keep the event
            stream open (current behaviour).
    """
    var cell = agent_cell()
    _set(cell, "llm_url", agent.llm_url)
    _set(cell, "api_key", agent.api_key)
    _set(cell, "model", agent.model)
    _set(cell, "system_prompt", agent.system_prompt)
    _set(cell, "max_turns", String(agent.max_turns))
    _set(cell, "timeout_ms", String(agent.timeout_ms))
    _set(cell, "require_approval", "1" if require_approval else "0")
    if on_pause:
        _set(cell, "on_pause", on_pause.value().copy())
    else:
        _set(cell, "on_pause", PythonObject(None))
    var urls = Python.list()
    for i in range(len(agent.clients)):
        urls.append(PythonObject(agent.clients[i].base_url))
    _set(cell, "mcp_urls", urls)
    var peers = Python.list()
    for i in range(len(agent.peers)):
        var pd = Python.dict()
        _ = pd.__setitem__("name", value=PythonObject(agent.peers[i].name))
        _ = pd.__setitem__("url", value=PythonObject(agent.peers[i].client.base_url))
        _ = pd.__setitem__(
            "description", value=PythonObject(agent.peers[i].description)
        )
        _ = peers.append(pd)
    _set(cell, "peers", peers)
    _set(cell, "db_path", db_path)
    _set(cell, "sse_token", sse_token)

# Route handlers
# ══════════════════════════════════════════════════════════════════════════════


def agent_handler(req: NovaRequest) raises -> Response:
    """Answer ``POST /agent`` with ``{"message": "..."}``.

    Response is ``{content, turns, tool_calls, trace}`` on success;
    ``202 {status:"awaiting_approval", approval_id, tool}`` when
    approval is required and the engine paused on a tool call;
    ``503`` if the agent was not configured with ``agent_init()``;
    ``400`` for a missing/empty ``message``; ``502`` if the agent run
    fails (LLM unreachable, unknown tool, max_turns, replay divergence).
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)

    var cell = agent_cell()

    # Parse the request body.
    var body_text = req.body_text()
    if body_text == "":
        return nova_json('{"error":"empty body"}', 400)
    var val = loads(body_text)
    var message = ""
    if val.is_object():
        try:
            message = val["message"].string_value()
        except:
            pass
    if message == "":
        return nova_json('{"error":"missing \\"message\\" field"}', 400)

    var agent = _build_agent(cell)
    var require = _get_str(cell, "require_approval")
    if require == "1":
        agent.approval_gate = ApprovalGate(cell, True)

    # Record the run as a task (SQLite when persistence is enabled).
    var task_id = _new_task_id()
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_save_task(persist_conn, task_id, message, "running", "", "", "")

    try:
        var result = agent.run(message)
        if not _is_none(persist_conn):
            persist_update_task(persist_conn, task_id, "completed", result.content, "")
        return nova_json(_result_to_json(result, task_id), 200)
    except e:
        var em = String(e)
        if require == "1" and em.find(approval_prefix()) >= 0:
            return _pause_for_approval(message, em, task_id)
        if not _is_none(persist_conn):
            persist_update_task(persist_conn, task_id, "failed", "", em)
        return nova_json('{"error":"' + em + '"}', 502)


def _sse_frame_helper() raises -> PythonObject:
    """Return ``(frames, delta) -> frames.append(<one SSE frame>)`.

    Compiled once per process and cached on ``sys``; :func:`functools.partial`
    then turns it into the per-request ``on_delta`` closure without
    compiling any source on the request path.
    """
    var sys_mod = Python.import_module("sys")
    try:
        return sys_mod._nova_sse_frame_helper
    except:
        pass
    var helper = Python.evaluate(
        "lambda f, d: f.append('data: ' + d.replace('\\n', '\\ndata: ') + '\\n\\n')"
    )
    sys_mod._nova_sse_frame_helper = helper
    return helper


def agent_stream_handler(req: NovaRequest) raises -> Response:
    """Answer ``POST /agent/stream`` — stream a run as Server-Sent Events.

    Same semantics as ``POST /agent`` (same ReAct loop, tool calls,
    ledger, audit, failover) but the response is a ``text/event-stream``
    body: one ``data:`` event per LLM content delta, followed by a
    ``done`` event whose payload is the full ``AgentResult`` JSON (the
    same shape ``POST /agent`` answers with).  On failure a single
    ``error`` event carries ``{"error": "..."}``; when approval is
    required and the engine pauses on a tool call, an
    ``approval.paused`` event carries the ``202``-style payload
    (``{status, approval_id, tool}``) and the pause is recorded exactly
    as in the JSON path.

    The whole chain is frame-by-frame: the provider yields content
    deltas, the agent forwards each delta to ``on_delta``, and the SSE
    frame is queued immediately (no buffering) — the reactor flushes it
    on the next writable edge.  ``503`` when the agent was not
    configured with ``agent_init()``; ``400`` for a missing/empty
    ``message``.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)

    var cell = agent_cell()
    var body_text = req.body_text()
    if body_text == "":
        return nova_json('{"error":"empty body"}', 400)
    var val = loads(body_text)
    var message = ""
    if val.is_object():
        try:
            message = val["message"].string_value()
        except:
            pass
    if message == "":
        return nova_json('{"error":"missing \\"message\\" field"}', 400)

    var agent = _build_agent(cell)
    var require = _get_str(cell, "require_approval")
    if require == "1":
        agent.approval_gate = ApprovalGate(cell, True)

    var task_id = _new_task_id()
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_save_task(persist_conn, task_id, message, "running", "", "", "")

    # Frame-by-frame streaming: on_delta is a Python closure that
    # appends a fully-formatted SSE frame (``data: <line>`` per content
    # line, per WHATWG §9.2.4) straight to the subscriber queue — no
    # buffering.  The channel is filled as the provider yields deltas,
    # the reactor flushes frames on every writable edge, and the stream
    # ends with a ``done`` frame + closed flag.  Approval pauses keep
    # the JSON path's semantics: the pause is recorded and broadcast,
    # then surfaced as an ``approval.paused`` SSE event instead of a
    # ``202``.
    # Bounded subscriber queue (shared shape with the events channel):
    # the drain path is ``deque.popleft``, and a plain list here would
    # crash it — which is exactly what the full-suite run caught.
    var frames = new_subscriber_queue()
    # on_delta has to be a **Python callable** (that is what run_stream
    # takes) capturing *frames*.  Compiling that closure per request costs
    # ~19 µs of pure parsing, so: compile a two-argument helper **once per
    # process** (cached on ``sys``) and bind *frames* with
    # ``functools.partial`` — ``partial(helper, frames)(d)`` is exactly
    # ``helper(frames, d)``, and no source is compiled on the request path.
    var on_delta = Python.import_module("functools").partial(
        _sse_frame_helper(), frames
    )
    var sub = Python.dict()
    _ = sub.__setitem__("queue", value=frames)
    _ = sub.__setitem__("closed", value=PythonObject(False))
    try:
        var result = agent.run_stream(
            message, Optional[PythonObject](on_delta)
        )
        if not _is_none(persist_conn):
            persist_update_task(persist_conn, task_id, "completed", result.content, "")
        _ = sub.__getitem__(PythonObject("queue")).append(
            PythonObject(
                "event: done\ndata: " + _result_to_json(result, task_id) + "\n\n"
            )
        )
    except e:
        var em = String(e)
        if require == "1" and em.find(approval_prefix()) >= 0:
            var paused = _pause_for_approval(message, em, task_id)
            _ = sub.__getitem__(PythonObject("queue")).append(
                PythonObject(
                    "event: approval.paused\ndata: "
                    + _bytes_to_str(paused.body)
                    + "\n\n"
                )
            )
        else:
            if not _is_none(persist_conn):
                persist_update_task(persist_conn, task_id, "failed", "", em)
            _ = sub.__getitem__(PythonObject("queue")).append(
                PythonObject("event: error\ndata: " + '{"error":"' + em + '"}' + "\n\n")
            )
    _ = sub.__setitem__("closed", value=PythonObject(True))
    var src = AgentEventSource(sub.copy())
    var resp = stream_response[AgentEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


def agent_task_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/tasks/{task_id}`` — poll a persisted run.

    ``200 {task_id, message, status, created_at, updated_at,
    [approval_id, content, error]}``; ``503`` when persistence is not
    configured; ``404`` for an unknown task id.  Status mirrors the run
    lifecycle: ``running`` / ``awaiting_approval`` / ``completed`` /
    ``rejected`` / ``failed``.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var task_id = req.param("task_id")
    var conn = _persist_conn()
    if _is_none(conn):
        return nova_json(
            '{"error":"task persistence not configured (agent_init db_path)"}', 503
        )
    var row = persist_load_task(conn, task_id)
    if _is_none(row):
        return nova_json('{"error":"unknown task_id"}', 404)
    return nova_json(_task_json(row), 200)


def agent_tasks_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/tasks`` — list recent persisted runs.

    Newest first (up to 20).  ``503`` when persistence is not configured.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var conn = _persist_conn()
    if _is_none(conn):
        return nova_json(
            '{"error":"task persistence not configured (agent_init db_path)"}', 503
        )
    var rows = persist_list_tasks(conn, 20)
    var arr = loads("[]")
    for i in range(len(rows)):
        arr.append(loads(_task_json(rows[i])))
    return nova_json(dumps(arr), 200)


def register_agent(mut app: Nova) raises:
    """Wire the full ``/agent`` surface on *app*.

    - ``POST /agent`` — run the agent (503 until ``agent_init()``)
    - ``POST /agent/{approval_id}/approve`` — approve a paused tool call
    - ``POST /agent/{approval_id}/reject`` — reject a paused tool call
    - ``GET /agent/{approval_id}`` — poll an approval's state
    - ``GET /agent/events`` — live SSE stream of approval events
    - ``GET /agent/tasks`` — list recent persisted runs
    - ``GET /agent/tasks/{task_id}`` — poll a persisted run's state
    """
    app.post("/agent", agent_handler)
    app.post("/agent/stream", agent_stream_handler)
    app.post("/agent/{approval_id}/approve", agent_approve_handler)
    app.post("/agent/{approval_id}/reject", agent_reject_handler)
    app.get("/agent/{approval_id}", agent_status_handler)
    app.get("/agent/events", agent_events_handler)
    app.get("/agent/tasks", agent_tasks_handler)
    app.get("/agent/tasks/{task_id}", agent_task_handler)




# Architecture debt #4 cleanup: SSE events, the approval gate and the
# pipeline HTTP surface moved to dedicated modules.  Their symbols are
# re-exported here so ``from nova.agent.http import ...`` keeps working.
from nova.agent.state_cell import ApprovalEntry, ApprovalGate
from nova.agent.http_state import (
    _approval_has,
    _approval_id_for_message,
    _approval_set_field,
    agent_cell,
    _db_path,
    _get_int,
    _get_str,
    _is_configured,
    _is_none,
    _new_task_id,
    _persist_conn,
    _set,
)
from nova.agent.http_events import (
    _bytes_to_str,
    _build_frame,
    _emit_approval_event,
    _emit_frame,
    _sse_close,
    _sse_lock,
    _sse_register,
    AgentEventSource,
    agent_events_handler,
)
from nova.agent.http_approval import (
    _approval_get,
    _awaiting_json,
    _build_agent,
    _completed_json,
    _install_approval,
    _new_approval_id,
    _notify_on_pause,
    _pause_for_approval,
    _rejected_json,
    _result_to_json,
    _task_json,
    agent_approve_handler,
    agent_reject_handler,
    agent_status_handler,
)
from nova.agent.http_pipeline import (
    pipeline_run_handler,
    pipeline_run_status_handler,
    pipeline_runs_handler,
    register_pipeline,
)
