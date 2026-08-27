"""Agent HTTP endpoints — expose the orchestration engine over Nova routes.

方向一 (Agent protocol stack) 第三/四阶段.  The ``/agent`` surface:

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

from flare.http.body import ChunkSource
from flare.http.cancel import Cancel
from flare.http.response import stream_response

from nova.app import Nova
from nova.core.rand import random_hex
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import (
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
# (``sys._nova_agent['sse_events']`` for history + per-subscriber
# ``{"queue": [...], "closed": bool}`` dicts in
# ``sys._nova_agent['sse_subscribers']``).  ``GET /agent/events`` is a
# live SSE stream: it registers a subscriber (replaying history) and
# the reactor's writable edges pull frames through ``AgentEventSource``.
# Publishing is best-effort — a slow/dead subscriber never affects the
# HTTP response that triggered the event.


def _bytes_to_str(bytes: List[UInt8]) raises -> String:
    """Convert raw bytes to a ``String`` (byte-exact UTF-8, no re-encoding)."""
    return String(unsafe_from_utf8=Span[UInt8, _](bytes))


struct AgentEventSource(ChunkSource, Movable):
    """A ``ChunkSource`` that drains pre-formatted SSE frames from a queue.

    Each ``next(cancel)`` pulls the next buffered frame from the
    subscriber's Python queue (``{"queue": [...frames...], "closed":
    bool}``).  When the queue is empty the source emits a ``:
    keep-alive`` heartbeat so the reactor always has bytes to flush;
    when the subscriber is marked closed AND drained it returns ``None``
    to end the stream.

    Frames are stored as fully-formatted SSE text (``event: <type>\\n
    data: <json>\\n\\n``) by :func:`_emit_approval_event`, so this
    source needs no re-serialisation — it just moves bytes.
    """

    var _sub: PythonObject

    def __init__(out self, sub: PythonObject):
        # Keep the ORIGINAL subscriber dict (not a copy) so teardown can
        # retire it from the fan-out list by identity (framework SSE-leak
        # fix, mirror of plinthos P1-21).
        self._sub = sub

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        if cancel.cancelled():
            return Optional[List[UInt8]]()
        var q = Python.evaluate("lambda s: s.get('queue', [])")(self._sub)
        var n = Int(py=Python.evaluate("lambda l: int(len(l))")(q))
        if n > 0:
            var ev = Python.evaluate("lambda l: l.pop(0)")(q)
            var text = String(ev)
            var bytes = List[UInt8](capacity=text.byte_length())
            var p = text.unsafe_ptr()
            for i in range(text.byte_length()):
                bytes.append(p[unsafe_offset=i])
            return Optional[List[UInt8]](bytes^)
        var closed = Int(
            py=Python.evaluate("lambda s: int(s.get('closed', False))")(self._sub)
        )
        if closed != 0:
            return Optional[List[UInt8]]()
        var heartbeat = String(": keep-alive\n\n")
        var hb = List[UInt8](capacity=heartbeat.byte_length())
        var hp = heartbeat.unsafe_ptr()
        for i in range(heartbeat.byte_length()):
            hb.append(hp[unsafe_offset=i])
        return Optional[List[UInt8]](hb^)

    def __deinit__(deinit self):
        # Retire the subscriber only when this is the LAST owner of *sub*.
        # Mojo 1.0 runs the moved-from source's __deinit__ immediately on
        # every move (src^ into ChunkSourceBox.create / stream_response)
        # and does NOT clear the field first, so an unconditional close
        # would kill a live subscriber before the stream starts.  Instead
        # we gate on the dict's refcount: while another AgentEventSource
        # (or the handler's local `sub`) still references it, the count is
        # above the "just me + the getrefcount probe" floor and we skip;
        # when the last owner is destroyed the count hits the floor and we
        # retire by identity.  Idempotent and best-effort at shutdown.
        try:
            var rc = Int(
                py=Python.evaluate("lambda o: __import__('sys').getrefcount(o)")(
                    self._sub
                )
            )
            # Probe floor is (last owner 1) + (getrefcount's own parameter 1)
            # = 2; any additional holder pushes it >= 3.
            if rc > 2:
                return
            var store = _agent_store()
            var discard = _sse_close(store, self._sub)
            _ = discard
        except:
            pass


def _build_frame(
    event_type: String,
    approval_id: String,
    tool_name: String = "",
    tool_args: String = "",
    content: String = "",
    error: String = "",
) raises -> String:
    """Build a full SSE frame string for an approval event.

    The frame is ``event: <type>\\ndata: <json>\\n\\n`` with the JSON
    payload compactly serialised (``separators=(',', ':')``) so
    assertions and clients can rely on the exact shape.  Unicode is
    emitted as-is (``ensure_ascii=False``) — JSON and SSE are both
    UTF-8-safe.
    """
    var json_mod = Python.import_module("json")
    var frame = Python.evaluate(
        "lambda j, et, aid, tn, ta, co, er: "
        "(lambda ev: 'event: ' + et + chr(10) + 'data: ' + "
        "j.dumps(ev, ensure_ascii=False, separators=(',', ':')) + "
        "chr(10) + chr(10))"
        "({k: v for k, v in ["
        "('type', et), ('approval_id', aid),"
        "('tool', {'name': tn, 'arguments': ta}) if tn else ('tool', None),"
        "('content', co) if co else ('content', None),"
        "('error', er) if er else ('error', None),"
        "] if v is not None})"
    )(
        json_mod,
        PythonObject(event_type),
        PythonObject(approval_id),
        PythonObject(tool_name),
        PythonObject(tool_args),
        PythonObject(content),
        PythonObject(error),
    )
    return String(frame)


def _emit_frame(frame: String) raises:
    """Append *frame* to the event history and fan it out to subscribers.

    History lives in ``sys._nova_agent['sse_events']`` (replayed to new
    subscribers); each live subscriber's ``queue`` gets the frame too.
    Both writes are plain CPython list operations (GIL-atomic), and
    failures are swallowed so publishing never breaks the caller.
    """
    var store = _agent_store()
    # Fan-out under _SSE_LOCK (framework SSE-leak fix): a retired subscriber
    # (client disconnect, stream end) is purged lazily here by identity, so
    # the subscriber list never grows unbounded.  The lock makes the
    # read-modify-write on the fan-out list atomic against concurrent
    # register/close.  All operations are plain dict/list writes (no lock
    # re-entry, no exceptions), so acquire/release cannot deadlock.
    var discard = Python.evaluate(
        "lambda st, lk, txt: (lk.acquire(), "
        "st.setdefault('sse_events', []).append(txt), "
        "[q['queue'].append(txt) for q in st.get('sse_subscribers', []) "
        " if not q.get('closed')], "
        "st.__setitem__('sse_subscribers', "
        " [q for q in st.get('sse_subscribers', []) if not q.get('closed')]), "
        "lk.release())"
    )(store, _sse_lock(store), PythonObject(frame))
    _ = discard  # suppress unused-result warning
    # Durability: persist to SQLite so a restart can replay history
    # (best effort — a failed write never breaks the response).
    try:
        var conn = _persist_conn()
        if not _is_none(conn):
            persist_append_event(conn, frame)
    except:
        pass


def _emit_approval_event(
    event_type: String,
    approval_id: String,
    tool_name: String = "",
    tool_args: String = "",
    content: String = "",
    error: String = "",
) raises:
    """Publish an approval lifecycle event to the SSE event bus.

    Event types: ``approval.paused``, ``approval.approved``,
    ``approval.rejected``, ``approval.completed``, ``approval.failed``.
    """
    _emit_frame(
        _build_frame(
            event_type,
            approval_id,
            tool_name=tool_name,
            tool_args=tool_args,
            content=content,
            error=error,
        )
    )


def agent_events_handler(req: NovaRequest) raises -> Response:
    """Serve ``GET /agent/events`` — a live SSE stream of approval events.

    Each call registers a subscriber and replays every event already
    published; subsequent events (``approval.paused`` /
    ``approval.approved`` / ``approval.rejected`` /
    ``approval.completed`` / ``approval.failed``) are pushed to every
    live subscriber's queue and drained by the reactor on writable
    edges via :class:`AgentEventSource`.  The stream stays open until
    the client disconnects or the request deadline fires.

    When ``agent_init`` was called with a non-empty ``sse_token``, the
    request must carry it as ``Authorization: Bearer <token>`` or
    ``?token=<token>`` — otherwise ``401``.
    """
    if not _is_configured():
        return nova_json('{"error":"agent not configured"}', 503)
    var store = _agent_store()
    # SSE auth: when agent_init(sse_token=...) is configured, require the
    # token via Authorization: Bearer or ?token= (EventSource-safe).
    var sse_token = _get_str(store, "sse_token")
    if sse_token != "":
        if not sse_bearer_ok(req, sse_token):
            return sse_unauthorized()
    var sub = Python.dict()
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    Python.evaluate("lambda s: s.__setitem__('queue', list())")(sub)
    # Replay already-published events so a fresh subscriber sees history.
    # With persistence the SQLite log is the durable source of truth
    # (it spans restarts); otherwise the in-memory history is replayed.
    var conn = _persist_conn()
    var conn_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(conn))
    )
    if conn_none == 0:
        var evs = persist_load_events(conn)
        Python.evaluate("lambda s, evs: s['queue'].extend(evs)")(sub, evs)
    else:
        Python.evaluate("lambda s, st: s['queue'].extend(st.get('sse_events', []))")(
            sub, store
        )
    _sse_register(store, sub)
    var src = AgentEventSource(sub)
    var resp = stream_response[AgentEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


# ══════════════════════════════════════════════════════════════════════════════
# Config store (sys._nova_agent)
# ══════════════════════════════════════════════════════════════════════════════


def _sse_lock(store: PythonObject) raises -> PythonObject:
    """Get-or-create the SSE fan-out lock in *store* (guards subscriber writes).

    Framework SSE-leak fix: ``_emit_frame`` (fan-out + lazy purge), ``_sse_close``
    (destructor) and ``_sse_register`` (handler) all rebuild / iterate the
    subscriber list; the lock serialises those read-modify-writes.
    """
    return Python.evaluate(
        "lambda st: st.setdefault('_sse_lock', __import__('threading').Lock())"
    )(store)


def _sse_register(store: PythonObject, sub: PythonObject) raises:
    """Append *sub* to the fan-out list (locked, atomic against close/purge)."""
    var lk = _sse_lock(store)
    _ = Python.evaluate(
        "lambda st, lk, s: (lk.acquire(), "
        "st.__setitem__('sse_subscribers', st.get('sse_subscribers', []) + [s]), "
        "lk.release())"
    )(store, lk, sub)


def _sse_close(store: PythonObject, sub: PythonObject) raises:
    """Retire *sub*: mark it closed and remove it from the fan-out list.

    Identity-based (``is not``) so a look-alike twin dict is never removed,
    and idempotent so a destructor may race a publish safely.
    """
    var lk = _sse_lock(store)
    _ = Python.evaluate(
        "lambda st, lk, s: (lk.acquire(), "
        "s.__setitem__('closed', True), "
        "st.__setitem__('sse_subscribers', "
        " [q for q in st.get('sse_subscribers', []) if q is not s]), "
        "lk.release())"
    )(store, lk, sub)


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
    var store = _agent_store()
    _set(store, "llm_url", PythonObject(agent.llm_url))
    _set(store, "api_key", PythonObject(agent.api_key))
    _set(store, "model", PythonObject(agent.model))
    _set(store, "system_prompt", PythonObject(agent.system_prompt))
    _set(store, "max_turns", PythonObject(String(agent.max_turns)))
    _set(store, "timeout_ms", PythonObject(String(agent.timeout_ms)))
    _set(store, "require_approval", PythonObject("1" if require_approval else "0"))
    if on_pause:
        _set(store, "on_pause", on_pause.value().copy())
    else:
        _set(store, "on_pause", Python.evaluate("lambda: None")())
    var urls = Python.list()
    for i in range(len(agent.clients)):
        urls.append(PythonObject(agent.clients[i].base_url))
    _set(store, "mcp_urls", urls)
    var peers = Python.list()
    for i in range(len(agent.peers)):
        var pd = Python.dict()
        _ = pd.__setitem__("name", value=PythonObject(agent.peers[i].name))
        _ = pd.__setitem__("url", value=PythonObject(agent.peers[i].client.base_url))
        _ = pd.__setitem__(
            "description", value=PythonObject(agent.peers[i].description)
        )
        _ = peers.append(pd)
    _set(store, "peers", peers)
    _set(store, "db_path", PythonObject(db_path))
    _set(store, "sse_token", PythonObject(sse_token))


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


# ══════════════════════════════════════════════════════════════════════════════
# Agent construction
# ══════════════════════════════════════════════════════════════════════════════


def _build_agent(store: PythonObject) raises -> Agent:
    """Rebuild a fresh ``Agent`` from the persisted config."""
    var agent = Agent(
        llm_url=_get_str(store, "llm_url"),
        api_key=_get_str(store, "api_key"),
        model=_get_str(store, "model"),
        system_prompt=_get_str(store, "system_prompt"),
        max_turns=_get_int(store, "max_turns", 8),
        timeout_ms=_get_int(store, "timeout_ms", 30_000),
    )
    var urls = Python.evaluate("lambda d: d.get('mcp_urls', [])")(store)
    var n = Int(py=Python.evaluate("lambda u: len(u)")(urls))
    for i in range(n):
        var url = String(Python.evaluate("lambda u, i: u[i]")(urls, PythonObject(i)))
        agent.add_mcp(McpClient(url))
    var peer_list = Python.evaluate("lambda d: d.get('peers', [])")(store)
    var pn = Int(py=Python.evaluate("lambda u: len(u)")(peer_list))
    for i in range(pn):
        var pname = String(
            Python.evaluate("lambda u, i: u[i].get('name', '')")(
                peer_list, PythonObject(i)
            )
        )
        var purl = String(
            Python.evaluate("lambda u, i: u[i].get('url', '')")(
                peer_list, PythonObject(i)
            )
        )
        var pdesc = String(
            Python.evaluate("lambda u, i: u[i].get('description', '')")(
                peer_list, PythonObject(i)
            )
        )
        if pname != "" and purl != "":
            agent.add_peer(pname, A2AClient(purl), pdesc)
    return agent^


def _install_approval(mut agent: Agent, store: PythonObject) raises:
    """Gate tool calls behind recorded human-approval decisions.

    The resolver auto-approves a tool when the approval store holds a
    ``decided=yes`` + ``status=approved`` entry for that tool name;
    anything else returns ``"wait"`` so the engine pauses and the
    handler answers ``202`` awaiting approval.
    """
    agent.approval = Python.evaluate(
        "lambda st: (lambda name, args, cid: "
        "('approve' if any("
        "v.get('decided') == 'yes' and v.get('status') == 'approved' "
        "and v.get('tool_name') == name"
        " for v in st.values()) else 'wait'))"
    )(store)


# ══════════════════════════════════════════════════════════════════════════════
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

    var store = _agent_store()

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

    var agent = _build_agent(store)
    var require = _get_str(store, "require_approval")
    if require == "1":
        _install_approval(agent, _approval_store())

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

    var store = _agent_store()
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

    var agent = _build_agent(store)
    var require = _get_str(store, "require_approval")
    if require == "1":
        _install_approval(agent, _approval_store())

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
    var frames = Python.list()
    var on_delta = Python.evaluate(
        "lambda f: (lambda d: f.append('data: ' + d.replace('\\n', '\\ndata: ') + '\\n\\n'))"
    )(frames)
    var sub = Python.dict()
    Python.evaluate("lambda s, q: s.__setitem__('queue', q)")(sub, frames)
    Python.evaluate("lambda s: s.__setitem__('closed', False)")(sub)
    try:
        var result = agent.run_stream(
            message, Optional[PythonObject](on_delta)
        )
        if not _is_none(persist_conn):
            persist_update_task(persist_conn, task_id, "completed", result.content, "")
        Python.evaluate(
            "lambda s, p: s['queue'].append('event: done\\ndata: ' + p + '\\n\\n')"
        )(sub, PythonObject(_result_to_json(result, task_id)))
    except e:
        var em = String(e)
        if require == "1" and em.find(approval_prefix()) >= 0:
            var paused = _pause_for_approval(message, em, task_id)
            Python.evaluate(
                "lambda s, p: s['queue'].append('event: approval.paused\\ndata: ' + p + '\\n\\n')"
            )(sub, PythonObject(_bytes_to_str(paused.body)))
        else:
            if not _is_none(persist_conn):
                persist_update_task(persist_conn, task_id, "failed", "", em)
            Python.evaluate(
                "lambda s, e: s['queue'].append('event: error\\ndata: ' + e + '\\n\\n')"
            )(sub, PythonObject('{"error":"' + em + '"}'))
    Python.evaluate("lambda s: s.__setitem__('closed', True)")(sub)
    var src = AgentEventSource(sub.copy())
    var resp = stream_response[AgentEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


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
    if _is_none(entry):
        return nova_json('{"error":"unknown approval_id"}', 404)
    var status = _entry_status(entry)
    if status != "pending":
        return nova_json('{"error":"approval already decided (' + status + ')"}', 409)

    # Record the human decision, then replay the run with it applied.
    _entry_set(entry, "decided", PythonObject("yes"))
    _entry_set(entry, "status", PythonObject("approved"))
    _emit_approval_event(
        "approval.approved",
        approval_id,
        tool_name=_entry_get_str(entry, "tool_name"),
        tool_args=_entry_get_str(entry, "tool_args"),
    )
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_update_approval(persist_conn, approval_id, "approved", "yes")
    var message = _entry_get_str(entry, "message")
    var agent = _build_agent(_agent_store())
    _install_approval(agent, _approval_store())
    try:
        var result = agent.run(message)
        _entry_set(entry, "status", PythonObject("completed"))
        if not _is_none(persist_conn):
            persist_update_approval(persist_conn, approval_id, "completed", "yes")
            var tsk = _entry_get_str(entry, "task_id")
            if tsk != "":
                persist_update_task(persist_conn, tsk, "completed", result.content, "")
        _emit_approval_event("approval.completed", approval_id, content=result.content)
        return nova_json(
            _completed_json(approval_id, result, _entry_get_str(entry, "task_id")), 200
        )
    except e:
        _entry_set(entry, "status", PythonObject("failed"))
        if not _is_none(persist_conn):
            persist_update_approval(persist_conn, approval_id, "failed", "yes")
            var tsk2 = _entry_get_str(entry, "task_id")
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
    if _is_none(entry):
        return nova_json('{"error":"unknown approval_id"}', 404)
    var status = _entry_status(entry)
    if status != "pending":
        return nova_json('{"error":"approval already decided (' + status + ')"}', 409)

    _entry_set(entry, "decided", PythonObject("yes"))
    _entry_set(entry, "status", PythonObject("rejected"))
    _emit_approval_event(
        "approval.rejected",
        approval_id,
        tool_name=_entry_get_str(entry, "tool_name"),
        tool_args=_entry_get_str(entry, "tool_args"),
    )
    var persist_conn = _persist_conn()
    if not _is_none(persist_conn):
        persist_update_approval(persist_conn, approval_id, "rejected", "yes")
        var tsk = _entry_get_str(entry, "task_id")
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
    if _is_none(entry):
        return nova_json('{"error":"unknown approval_id"}', 404)

    var obj = loads("{}")
    obj.set("status", Value(_entry_status(entry)))
    obj.set("approval_id", Value(approval_id))
    var tool = loads("{}")
    tool.set("name", Value(_entry_get_str(entry, "tool_name")))
    obj.set("tool", tool)
    return nova_json(dumps(obj), 200)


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


# ══════════════════════════════════════════════════════════════════════════════
# Pipeline HTTP surface (register_pipeline + background runs + polling)
# ══════════════════════════════════════════════════════════════════════════════
#
# A pipeline registered with ``register_pipeline(app, name, pipeline)`` can
# be launched over HTTP: ``POST /agent/pipeline/{name}/run`` starts it on a
# Python daemon thread and answers ``202 {run_id, status:"running"}``;
# ``GET /agent/pipeline/{name}/runs/{run_id}`` polls the run to completion
# (``{status, output, error, created_at, updated_at}``); ``GET
# /agent/pipeline/{name}/runs`` lists recent runs of the pipeline.
#
# Live run records live in ``sys._nova_agent['pipeline_runs']`` (run_id ->
# dict); when SQLite persistence is enabled (``agent_init`` ``db_path``),
# each launch is recorded to ``agent_pipeline_runs`` and the terminal
# state is persisted from the worker thread, so runs survive restarts.


def _pipeline_store() raises -> PythonObject:
    """Return the name -> steps registry in ``sys._nova_agent``."""
    var store = _agent_store()
    var has_it = Python.evaluate(
        "lambda d: int('pipeline_steps' in d)"
    )(store)
    if Int(py=has_it) == 0:
        _ = Python.evaluate(
            "lambda d: d.__setitem__('pipeline_steps', {})"
        )(store)
    return Python.evaluate("lambda d: d['pipeline_steps']")(store)


def _pipeline_runs() raises -> PythonObject:
    """Return the run_id -> run-record dict in ``sys._nova_agent``."""
    var store = _agent_store()
    var has_it = Python.evaluate(
        "lambda d: int('pipeline_runs' in d)"
    )(store)
    if Int(py=has_it) == 0:
        _ = Python.evaluate(
            "lambda d: d.__setitem__('pipeline_runs', {})"
        )(store)
    return Python.evaluate("lambda d: d['pipeline_runs']")(store)


def _new_pipeline_run_id() raises -> String:
    """Mint a fresh pipeline run id (``pipeline-<12 hex chars>``)."""
    return "pipeline-" + random_hex(6)


def _pipeline_worker_fn() raises -> PythonObject:
    """Return the Python worker that executes a pipeline off-thread.

    The worker is compiled once (cached under
    ``sys._nova_agent['pipeline_worker']``).  Signature::

        worker(steps, input, run_id, created_at, db_path) -> None

    It runs the steps (sequential + parallel groups via
    ``ThreadPoolExecutor``), writes the result back to the in-memory run
    record (``sys._nova_agent['pipeline_runs'][run_id]``), and persists
    the terminal state to SQLite when ``db_path`` is non-empty.  A
    raising handler flips the record to ``failed`` and stores the error.
    """
    var store = _agent_store()
    var cached = Python.evaluate("lambda d: d.get('pipeline_worker')")(store)
    var has_cached = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is not None)")(cached))
    )
    if has_cached != 0:
        return cached
    var code = PythonObject(
        "import concurrent.futures as cf, json as j, sqlite3, datetime\n"
        "def _worker(steps, inp, run_id, created_at, db_path):\n"
        "    import sys\n"
        "    rec = sys._nova_agent['pipeline_runs'][run_id]\n"
        "    cur = inp\n"
        "    status = 'completed'\n"
        "    error = ''\n"
        "    try:\n"
        "        for s in steps:\n"
        "            if s['mode'] == 'seq':\n"
        "                cur = s['handler'](cur)\n"
        "            else:\n"
        "                hs = s['handlers']\n"
        "                with cf.ThreadPoolExecutor(max_workers=len(hs)) as ex:\n"
        "                    agg = dict(zip(hs.keys(), list(ex.map(lambda h: h(cur), hs.values()))))\n"
        "                cur = j.dumps(agg, ensure_ascii=False, separators=(',', ':'))\n"
        "    except Exception as e:\n"
        "        status = 'failed'\n"
        "        error = str(e)\n"
        "    now = datetime.datetime.now().isoformat()\n"
        "    # Persist the terminal state BEFORE flipping the in-memory record,\n"
        "    # so a poller that sees 'completed' also sees the durable row.\n"
        "    if db_path:\n"
        "        try:\n"
        "            conn = sqlite3.connect(db_path, timeout=5.0, isolation_level=None)\n"
        "            conn.execute('UPDATE agent_pipeline_runs SET status=?, output=?, error=?, updated_at=? WHERE run_id=?',\n"
        "                         (status, cur, error, now, run_id))\n"
        "            conn.close()\n"
        "        except Exception:\n"
        "            pass\n"
        "    rec['status'] = status\n"
        "    rec['output'] = cur\n"
        "    rec['error'] = error\n"
        "    rec['updated_at'] = now\n"
    )
    var ns = Python.dict()
    _ = Python.evaluate("lambda c, n: exec(compile(c, '<pipeline>', 'exec'), n)")(
        code, ns
    )
    var worker = ns["_worker"]
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject("pipeline_worker"), worker
    )
    return worker


def _pipeline_run_json(run_id: String) raises -> String:
    """Render the live (in-memory) run record for *run_id* as JSON."""
    var runs = _pipeline_runs()
    var rec = Python.evaluate("lambda d, k: d.get(k)")(runs, PythonObject(run_id))
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(rec))
    )
    if is_none != 0:
        return "{}"
    return String(
        Python.evaluate(
            "lambda r: __import__('json').dumps({k: r.get(k, '') for k in "
            "['run_id','name','input','status','output','error',"
            "'created_at','updated_at']}, ensure_ascii=False, "
            "separators=(',', ':'))"
        )(rec)
    )


def _pipeline_run_row_json(row: PythonObject) raises -> String:
    """Render a persisted run row (dict from store.mojo) as JSON."""
    return String(
        Python.evaluate(
            "lambda r: __import__('json').dumps({k: r.get(k, '') for k in "
            "['run_id','name','input','status','output','error',"
            "'created_at','updated_at']}, ensure_ascii=False, "
            "separators=(',', ':'))"
        )(row)
    )


def pipeline_run_handler(req: NovaRequest) raises -> Response:
    """Answer ``POST /agent/pipeline/{name}/run`` with ``{"input": "..."}``.

    Starts the registered pipeline on a daemon thread and answers
    ``202 {run_id, status:"running", name}``; ``404`` for an unknown
    pipeline name; ``400`` for a missing/empty ``input``.  Poll
    ``GET /agent/pipeline/{name}/runs/{run_id}`` for the result.
    """
    var name = req.param("name")
    var steps = Python.evaluate("lambda d, k: d.get(k)")(
        _pipeline_store(), PythonObject(name)
    )
    var has_steps = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is not None)")(steps))
    )
    if has_steps == 0:
        return nova_json('{"error":"unknown pipeline name: ' + name + '"}', 404)

    var body_text = req.body_text()
    if body_text == "":
        return nova_json('{"error":"empty body"}', 400)
    var val = loads(body_text)
    var input = ""
    if val.is_object():
        try:
            input = val["input"].string_value()
        except:
            pass
    if input == "":
        return nova_json('{"error":"missing \\"input\\" field"}', 400)

    var run_id = _new_pipeline_run_id()
    var created_at = String(
        Python.evaluate(
            "lambda: __import__('datetime').datetime.now().isoformat()"
        )()
    )
    var rec = Python.dict()
    _ = rec.__setitem__("run_id", value=PythonObject(run_id))
    _ = rec.__setitem__("name", value=PythonObject(name))
    _ = rec.__setitem__("input", value=PythonObject(input))
    _ = rec.__setitem__("status", value=PythonObject("running"))
    _ = rec.__setitem__("output", value=PythonObject(""))
    _ = rec.__setitem__("error", value=PythonObject(""))
    _ = rec.__setitem__("created_at", value=PythonObject(created_at))
    _ = rec.__setitem__("updated_at", value=PythonObject(created_at))
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        _pipeline_runs(), PythonObject(run_id), rec
    )

    var db_path = _get_str(_agent_store(), "db_path")
    var conn = _persist_conn()
    if not _is_none(conn):
        persist_save_pipeline_run(conn, run_id, name, input, created_at)

    var worker = _pipeline_worker_fn()
    var th = Python.import_module("threading")
    var args = Python.evaluate("lambda a, b, c, d, e: (a, b, c, d, e)")(
        steps, PythonObject(input), PythonObject(run_id), PythonObject(created_at),
        PythonObject(db_path),
    )
    _ = Python.evaluate(
        "lambda th, w, a: th.Thread(target=w, args=a, daemon=True).start()"
    )(th, worker, args)

    return nova_json(
        '{"run_id":"' + run_id + '","status":"running","name":"' + name + '"}', 202
    )


def pipeline_run_status_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/pipeline/{name}/runs/{run_id}`` — poll a run.

    ``200 {run_id, name, input, status, output, error, created_at,
    updated_at}``; ``404`` for an unknown run id.
    """
    var run_id = req.param("run_id")
    var runs = _pipeline_runs()
    var has_rec = Int(
        py=Python.int(
            Python.evaluate("lambda d, k: int(k in d)")(runs, PythonObject(run_id))
        )
    )
    if has_rec != 0:
        return nova_json(_pipeline_run_json(run_id), 200)
    # Fall back to the persisted row (survived a restart / out-of-mem).
    var conn = _persist_conn()
    if not _is_none(conn):
        var row = persist_load_pipeline_run(conn, run_id)
        if not _is_none(row):
            return nova_json(_pipeline_run_row_json(row), 200)
    return nova_json('{"error":"unknown run_id"}', 404)


def pipeline_runs_handler(req: NovaRequest) raises -> Response:
    """Answer ``GET /agent/pipeline/{name}/runs`` — list recent runs.

    Newest first (up to 20).  When SQLite persistence is enabled the
    list is read from disk (survives restarts); otherwise it reflects
    the in-memory records.
    """
    var name = req.param("name")
    var conn = _persist_conn()
    if not _is_none(conn):
        var rows = persist_list_pipeline_runs(conn, name, 20)
        var arr = loads("[]")
        for i in range(len(rows)):
            arr.append(loads(_pipeline_run_row_json(rows[i])))
        return nova_json(dumps(arr), 200)
    var runs = _pipeline_runs()
    var matches = Python.evaluate(
        "lambda d, n: sorted([r for r in d.values() if r['name'] == n], "
        "key=lambda r: r['created_at'], reverse=True)[:20]"
    )(runs, PythonObject(name))
    var arr2 = loads("[]")
    for i in range(len(matches)):
        arr2.append(loads(_pipeline_run_row_json(matches[i])))
    return nova_json(dumps(arr2), 200)


def register_pipeline(mut app: Nova, name: String, pipeline: AgentPipeline) raises:
    """Wire a named pipeline on the ``/agent/pipeline`` HTTP surface.

    - ``POST /agent/pipeline/{name}/run`` — start a background run
      (``{"input": "..."}`` → ``202 {run_id, status:"running"}``)
    - ``GET /agent/pipeline/{name}/runs`` — list recent runs
    - ``GET /agent/pipeline/{name}/runs/{run_id}`` — poll a run's state
    """
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        _pipeline_store(), PythonObject(name), pipeline.to_python()
    )
    app.post("/agent/pipeline/{name}/run", pipeline_run_handler)
    app.get("/agent/pipeline/{name}/runs", pipeline_runs_handler)
    app.get("/agent/pipeline/{name}/runs/{run_id}", pipeline_run_status_handler)


# ══════════════════════════════════════════════════════════════════════════════
# Approval store helpers
# ══════════════════════════════════════════════════════════════════════════════


def _approval_get(approval_id: String) raises -> PythonObject:
    """Return the entry dict for *approval_id*, or Python None.

    Misses fall back to SQLite (lazy recovery after a restart) and the
    recovered row is written back into the in-memory store so the rest
    of the approval lifecycle (approve/reject/status) sees a normal
    entry.
    """
    var v = Python.evaluate("lambda d, k: d.get(k)")(
        _approval_store(), PythonObject(approval_id)
    )
    var is_none = Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(v)))
    if is_none != 0:
        var conn = _persist_conn()
        if not _is_none(conn):
            var row = persist_load_approval(conn, approval_id)
            var row_none = Int(
                py=Python.int(Python.evaluate("lambda o: int(o is None)")(row))
            )
            if row_none == 0:
                Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
                    _approval_store(), PythonObject(approval_id), row
                )
                return row
    return v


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
    var store = _approval_store()
    var existing = _entry_id_for_message(store, message)
    if existing != "":
        return nova_json(
            '{"error":"agent diverged during approval replay"}', 502
        )

    var prefix_len = approval_prefix().byte_length()
    var payload = loads(String(em[byte = prefix_len : em.byte_length()]))
    var approval_id = _new_approval_id()
    var entry = Python.dict()
    _entry_set(entry, "message", PythonObject(message))
    _entry_set(entry, "tool_name", PythonObject(payload["name"].string_value()))
    _entry_set(entry, "tool_args", PythonObject(payload["arguments"].string_value()))
    _entry_set(entry, "tool_call_id", PythonObject(payload["id"].string_value()))
    _entry_set(entry, "task_id", PythonObject(task_id))
    _entry_set(entry, "status", PythonObject("pending"))
    _entry_set(entry, "decided", PythonObject("no"))
    Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        store, PythonObject(approval_id), entry
    )
    # Persist the pending approval + flip the run to awaiting_approval.
    var conn = _persist_conn()
    if not _is_none(conn):
        persist_upsert_approval(
            conn,
            approval_id,
            message,
            _entry_get_str(entry, "tool_name"),
            _entry_get_str(entry, "tool_args"),
            _entry_get_str(entry, "tool_call_id"),
            task_id,
            "pending",
            "no",
        )
        persist_update_task(conn, task_id, "awaiting_approval", "", "")
        persist_link_task_approval(conn, task_id, approval_id)
    _notify_on_pause(
        approval_id,
        _entry_get_str(entry, "tool_name"),
        _entry_get_str(entry, "tool_args"),
    )
    _emit_approval_event(
        "approval.paused",
        approval_id,
        tool_name=_entry_get_str(entry, "tool_name"),
        tool_args=_entry_get_str(entry, "tool_args"),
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
    var store = _agent_store()
    var on_pause = Python.evaluate("lambda d: d.get('on_pause')")(store)
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(on_pause))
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
        Python.evaluate("lambda f: format(f, '.6f')")(PythonObject(result.cost))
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
    approval_id: String, entry: PythonObject, task_id: String
) raises -> String:
    var obj = loads("{}")
    obj.set("status", Value("awaiting_approval"))
    obj.set("approval_id", Value(approval_id))
    obj.set("task_id", Value(task_id))
    var tool = loads("{}")
    tool.set("name", Value(_entry_get_str(entry, "tool_name")))
    tool.set("arguments", Value(_entry_get_str(entry, "tool_args")))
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


def _rejected_json(approval_id: String, entry: PythonObject) raises -> String:
    var obj = loads("{}")
    obj.set("status", Value("rejected"))
    obj.set("approval_id", Value(approval_id))
    var tool = loads("{}")
    tool.set("name", Value(_entry_get_str(entry, "tool_name")))
    tool.set("arguments", Value(_entry_get_str(entry, "tool_args")))
    obj.set("tool", tool)
    return dumps(obj)
