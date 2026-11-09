# ── Agent — SSE event bus + AgentEventSource (internal) ───────────────
# HITL proactive notification: approval lifecycle events pushed over
# Server-Sent Events, plus the ``GET /agent/events`` live stream.
# Split out of ``http.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List, Optional
from std.memory import Pointer
from std.python import Python, PythonObject
from json.prelude import loads, dumps

from nova.http.body import ChunkSource
from nova.http.cancel import Cancel
from nova.http.response import stream_response
from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import (
    SSE_SUBSCRIBER_QUEUE_MAX,
    new_subscriber_queue,
    sse_bearer_ok,
    sse_unauthorized,
    subscriber_queue_full,
)

from nova.agent.state_cell import AgentStateCell
from nova.agent.store import persist_append_event, persist_load_events
from nova.agent.http_state import (
    agent_cell,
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
        # Every frame — and every keep-alive — used to come through three
        # compiled lambdas, so an idle stream paid ~36 µs *per writable
        # edge* just to learn the queue was empty. They are ordinary
        # attribute/method calls on the Python objects now.
        var q = self._sub.get(PythonObject("queue"), Python.list())
        var n = Int(py=q.__len__())
        if n > 0:
            # ``deque.popleft`` is O(1); this used ``list.pop(0)`` (O(n)).
            var ev = q.popleft()
            var text = String(ev)
            var bytes = List[UInt8](capacity=text.byte_length())
            var p = text.unsafe_ptr()
            for i in range(text.byte_length()):
                bytes.append(p[unsafe_offset=i])
            return Optional[List[UInt8]](bytes^)
        var closed = Int(
            py=Python.int(
                self._sub.get(PythonObject("closed"), PythonObject(False))
            )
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
            var rc = Int(py=Python.import_module("sys").getrefcount(self._sub))
            # Probe floor is (last owner 1) + (getrefcount's own parameter 1)
            # = 2; any additional holder pushes it >= 3.
            if rc > 2:
                return
            var discard = _sse_close(agent_cell(), self._sub)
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
    # The payload shape is fixed and short, so the dict is built key by key
    # instead of being described by a compiled comprehension. An empty
    # string means "absent" and goes out as ``null`` — same rule the old
    # snippet encoded in ``if v is not None``.
    var json_mod = Python.import_module("json")
    var builtins = Python.import_module("builtins")
    var ev = Python.dict()
    _ = ev.__setitem__("type", value=PythonObject(event_type))
    _ = ev.__setitem__("approval_id", value=PythonObject(approval_id))
    # An empty field is *omitted*, not sent as ``null`` — the old snippet
    # filtered those pairs out with ``if v is not None``. Omitting versus
    # nulling is indistinguishable to a JSON parser and to ``find()``-style
    # assertions, which is exactly why the approval tests stayed green
    # while the two differed; clients comparing whole payloads would see it.
    if tool_name != "":
        var tool = Python.dict()
        _ = tool.__setitem__("name", value=PythonObject(tool_name))
        _ = tool.__setitem__("arguments", value=PythonObject(tool_args))
        _ = ev.__setitem__("tool", value=tool)
    if content != "":
        _ = ev.__setitem__("content", value=PythonObject(content))
    if error != "":
        _ = ev.__setitem__("error", value=PythonObject(error))
    # Compact separators, non-ASCII kept as-is: the frame text is asserted
    # on byte-for-byte by the approval tests.
    var seps = Python.list()
    _ = seps.append(PythonObject(","))
    _ = seps.append(PythonObject(":"))
    var payload = json_mod.dumps(
        ev,
        ensure_ascii=PythonObject(False),
        separators=builtins.tuple(seps),
    )
    return "event: " + event_type + "\n" + "data: " + String(payload) + "\n\n"


def _emit_frame(frame: String) raises:
    """Append *frame* to the event history and fan it out to subscribers.

    The history is a Mojo list on the agent cell now (replayed to new
    subscribers); each live subscriber's ``queue`` is still a Python list,
    because the reactor drains it through :class:`AgentEventSource`.
    Both writes were plain CPython list operations before (GIL-atomic);
    the lock still serialises the read-modify-write on the fan-out list,
    and failures are swallowed so publishing never breaks the caller.
    """
    var cell = agent_cell()
    cell[].sse_append(frame)
    var lk = _sse_lock()
    _ = lk.acquire()
    var kept = List[PythonObject]()
    for i in range(len(cell[].subscribers)):
        var q = cell[].subscribers[i]
        var closed = Int(
            py=Python.int(q.get(PythonObject("closed")))
        )
        if closed == 0:
            if subscriber_queue_full(q):
                # Slow consumer: retire it instead of feeding it silent
                # gaps forever.  The source drains what is queued and
                # ends the stream; an EventSource client reconnects and
                # replays the persisted window.
                _ = q.__setitem__("closed", value=PythonObject(True))
            else:
                _ = q.__getitem__(PythonObject("queue")).append(
                    PythonObject(frame)
                )
                kept.append(q)
    cell[].subscribers = kept^
    _ = lk.release()
    # Durability: persist to SQLite so a restart can replay history
    # (best effort — a failed write never breaks the response).
    try:
        var conn = _persist_conn()
        if not _is_none(conn):
            persist_append_event(conn, frame)
    except e:
        # Best effort for the response, not for observability: a failed
        # write silently broke the restart-replay durability promise.
        Python.import_module("sys").stderr.write(
            "nova.agent: event persist failed (" + String(e) + ")\n"
        )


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
    var cell = agent_cell()
    # SSE auth: when agent_init(sse_token=...) is configured, require the
    # token via Authorization: Bearer or ?token= (EventSource-safe).
    var sse_token = _get_str(cell, "sse_token")
    if sse_token != "":
        if not sse_bearer_ok(req, sse_token):
            return sse_unauthorized()
    var sub = Python.dict()
    _ = sub.__setitem__("closed", value=PythonObject(False))
    # Bounded, drop-oldest (see ``nova.http.sse.SSE_SUBSCRIBER_QUEUE_MAX``):
    # this used to be an unbounded list, so one stalled client could grow
    # it forever.
    _ = sub.__setitem__("queue", value=new_subscriber_queue())
    # Replay already-published events so a fresh subscriber sees history.
    # With persistence the SQLite log is the durable source of truth
    # (it spans restarts); otherwise the in-memory history is replayed.
    var conn = _persist_conn()
    if not _is_none(conn):
        # Window = the subscriber queue's capacity: the replay can never
        # use more than that, and without a LIMIT a long-lived agent's
        # whole event table was loaded just to be truncated.
        _ = sub.__getitem__(PythonObject("queue")).extend(
            persist_load_events(conn, SSE_SUBSCRIBER_QUEUE_MAX)
        )
    else:
        var hist = cell[].sse_history_slice()
        var pyq = Python.list()
        for i in range(len(hist)):
            _ = pyq.append(PythonObject(hist[i]))
        _ = sub.__getitem__(PythonObject("queue")).extend(pyq)
    _sse_register(cell, sub)
    var src = AgentEventSource(sub)
    var resp = stream_response[AgentEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


def _sse_lock() raises -> PythonObject:
    """Get-or-create the SSE fan-out lock (guards subscriber writes).

    Kept from the framework SSE-leak fix: ``_emit_frame`` (fan-out + lazy
    purge), ``_sse_close`` (destructor) and ``_sse_register`` (handler)
    all rebuild / iterate the subscriber list; the lock serialises those
    read-modify-writes.  It is a Python lock because the subscriber
    queues themselves are Python.
    """
    var cell = agent_cell()
    var lk = cell[].obj_get("_sse_lock")
    if _is_none(lk):
        lk = Python.import_module("threading").Lock()
        cell[].obj_set("_sse_lock", lk)
    return lk


def _sse_register(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin], sub: PythonObject
) raises:
    """Append *sub* to the fan-out list (locked, atomic against close/purge)."""
    var lk = _sse_lock()
    _ = lk.acquire()
    cell[].subscribers.append(sub)
    _ = lk.release()


def _sse_close(
    cell: Pointer[AgentStateCell, MutUntrackedOrigin], sub: PythonObject
) raises:
    """Retire *sub*: mark it closed and remove it from the fan-out list.

    Identity-based (``is not``) so a look-alike twin dict is never removed,
    and idempotent so a destructor may race a publish safely.
    """
    var lk = _sse_lock()
    _ = lk.acquire()
    _ = sub.__setitem__("closed", value=PythonObject(True))
    var kept = List[PythonObject]()
    # Identity, not equality: a look-alike twin dict must survive. ``id``
    # is how the rest of the tree asks this without compiling a snippet.
    var builtins = Python.import_module("builtins")
    for i in range(len(cell[].subscribers)):
        var q = cell[].subscribers[i]
        if Int(py=builtins.id(q)) == Int(py=builtins.id(sub)):
            continue
        kept.append(q)
    cell[].subscribers = kept^
    _ = lk.release()
