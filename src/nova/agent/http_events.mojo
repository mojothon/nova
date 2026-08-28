# ── Agent — SSE event bus + AgentEventSource (internal) ───────────────
# HITL proactive notification: approval lifecycle events pushed over
# Server-Sent Events, plus the ``GET /agent/events`` live stream.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.prelude import loads, dumps

from nova.http.body import ChunkSource
from nova.http.cancel import Cancel
from nova.http.response import stream_response
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import sse_bearer_ok, sse_unauthorized

from nova.agent.store import persist_append_event, persist_load_events
from nova.agent.http_state import (
    _agent_store,
    _approval_store,
    _get_str,
    _is_configured,
    _is_none,
    _persist_conn,
)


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

