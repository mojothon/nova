"""MCP server→client session plumbing — SSE subscriber pool + sampling.

The GET handler mints one subscriber per ``MCP-Session-Id`` header,
buffering server-initiated notifications; ``mcp_request_sampling``
targets ``sampling/createMessage`` over the same pool and
``_try_handle_response_frame`` deposits the client's answer for
``mcp_poll_sampling_result``.

Lowest layer of the ``nova.mcp`` server split — ``registration`` and
``dispatch`` both build on it, so no import cycle is possible.
"""

from std.collections import List, Optional
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.http.body import ChunkSource
from nova.http.cancel import Cancel
from nova.http.response import stream_response

from nova.core.request import NovaRequest
from nova.http.responses import json as nova_json, Response
from nova.http.sse import new_subscriber_queue, subscriber_queue_full

from nova.mcp.types import (
    _mcp_store,
    _new_object,
    MCP_SAMPLING_CREATE_MESSAGE,
)


comptime MCP_SESSION_TTL_S = 3600
comptime MCP_SAMPLING_TTL_S = 600


def _mcp_sessions() raises -> PythonObject:
    return _mcp_store().setdefault(PythonObject("sessions"), Python.dict())


def _now() raises -> Float64:
    """Wall-clock seconds — the expiry clock for every MCP store entry."""
    return Float64(py=Python.import_module("time").time())


def _mcp_session_entry(subject: String, ttl_s: Float64) raises -> PythonObject:
    """One session record: subject + expiry (swept on lookup)."""
    var d = Python.dict()
    _ = d.__setitem__(PythonObject("subject"), value=PythonObject(subject))
    _ = d.__setitem__(
        PythonObject("expires_at"), value=PythonObject(_now() + ttl_s)
    )
    return d


def _sampling_entry(target: String, ts: Float64) raises -> PythonObject:
    """One pending sampling request: target session + issue time."""
    var l = Python.list()
    _ = l.append(PythonObject(target))
    _ = l.append(PythonObject(ts))
    return l


def _sampling_result(result_json: String, ts: Float64) raises -> PythonObject:
    """One deposited sampling answer: result JSON + deposit time."""
    var l = Python.list()
    _ = l.append(PythonObject(result_json))
    _ = l.append(PythonObject(ts))
    return l


def _mcp_issue_session(subject: String) raises -> String:
    from nova.core.rand import random_hex

    var sid = "mcp-session-" + random_hex(24)
    _mcp_sessions()[PythonObject(sid)] = _mcp_session_entry(
        subject, Float64(MCP_SESSION_TTL_S)
    )
    return sid


def _mcp_session_status(sid: String, subject: String) raises -> Int:
    """0 admits, 404 unknown-or-expired, 403 belongs to another subject.

    Lookup is the sweep point for sessions: a stale entry is evicted on
    sight (a minted session used to live forever — and stay valid after
    its client vanished), and a live one is re-touched with a sliding
    expiry so an active stream never ages out mid-use. A refused subject
    does not renew someone else's entry.
    """
    var sessions = _mcp_sessions()
    var entry = sessions.get(PythonObject(sid))
    if entry == PythonObject(None):
        return 404
    var exp = Float64(py=entry["expires_at"])
    if _now() >= exp:
        _ = sessions.pop(PythonObject(sid), PythonObject(None))
        return 404
    if String(entry["subject"]) != subject:
        return 403
    _ = entry.__setitem__(
        PythonObject("expires_at"),
        value=PythonObject(_now() + Float64(MCP_SESSION_TTL_S)),
    )
    return 0


def _mcp_sweep_sampling() raises -> Int:
    """Drop sampling entries older than ``MCP_SAMPLING_TTL_S``.

    Pending entries die unanswered and deposited results die unpoll'd —
    both used to grow without bound. The sweep is lazy: it runs at the
    top of every new sampling request, no background thread. Returns
    how many entries were dropped.
    """
    var store = _mcp_store()
    var now = _now()
    var dropped = 0
    var pending = store.setdefault(PythonObject("sampling_pending"), Python.dict())
    var results = store.setdefault(PythonObject("sampling_results"), Python.dict())
    var builtins = Python.import_module("builtins")
    var pk = builtins.list(pending.keys())
    for i in range(Int(py=pk.__len__())):
        var k = pk.__getitem__(PythonObject(i))
        var entry = pending.get(k)
        if entry == PythonObject(None):
            continue
        if now - Float64(py=entry.__getitem__(PythonObject(1))) > Float64(
            MCP_SAMPLING_TTL_S
        ):
            _ = pending.pop(k)
            dropped += 1
    var rk = builtins.list(results.keys())
    for i in range(Int(py=rk.__len__())):
        var k = rk.__getitem__(PythonObject(i))
        var entry = results.get(k)
        if entry == PythonObject(None):
            continue
        if now - Float64(py=entry.__getitem__(PythonObject(1))) > Float64(
            MCP_SAMPLING_TTL_S
        ):
            _ = results.pop(k)
            dropped += 1
    return dropped


def mcp_handler_get(req: NovaRequest) raises -> Response:
    """MCP GET handler — long-lived SSE stream for server→client
    notifications.

    Use with ``app.get("/mcp", mcp_handler_get)``.  The stream stays
    open (the reactor flushes a ``: keep-alive`` heartbeat on idle
    writable edges) and server-side notifications published via
    :func:`mcp_notify` are broadcast to every active subscriber in the
    pool.  Subscribers whose client has gone away (cancelled) are marked
    closed and pruned lazily on the next broadcast.
    """
    from nova.mcp.oauth import (
        mcp_oauth_required,
        mcp_oauth_check_auth,
        mcp_oauth_subject,
    )

    # The same gate as the POST endpoint, not a paraphrase of it. Asking
    # ``mcp_oauth_subject(...) != ""`` here agreed with
    # ``mcp_oauth_check_auth`` while identity enforcement was on and
    # parted ways with it once the opt-out was used: a live token that
    # proves no subject was admitted on POST and refused here, so the
    # escape hatch issued a token that could never open this stream.
    var subject = ""
    if mcp_oauth_required():
        var auth = req.header("Authorization", "")
        if not mcp_oauth_check_auth(auth):
            return nova_json('{"error":"unauthorized"}', status=401)
        subject = mcp_oauth_subject(auth)
    var sid = req.header("MCP-Session-Id", "")
    if sid == "":
        return nova_json(
            '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Missing MCP-Session-Id header"}}',
            status=400,
        )

    var session_status = _mcp_session_status(sid, subject)
    if session_status != 0:
        return nova_json('{"error":"invalid session"}', status=session_status)
    var sub = Python.dict()
    # Bounded, drop-oldest (see ``nova.http.sse.SSE_SUBSCRIBER_QUEUE_MAX``).
    _ = sub.__setitem__("queue", value=new_subscriber_queue())
    _ = sub.__setitem__("closed", value=PythonObject(False))
    _ = sub.__setitem__("session", value=PythonObject(sid))

    var subs = _mcp_subscribers()
    _ = subs.append(sub)

    # Connected notification (kept for backwards compatibility).
    var hello = (
        '{"jsonrpc":"2.0","method":"notifications/message",'
        '"params":{"level":"info","data":"SSE stream connected"}}'
    )
    _ = sub.get(PythonObject("queue")).append(
        PythonObject("data: " + hello + "\n\n")
    )

    var src = McpEventSource(sub.copy())
    var resp = stream_response[McpEventSource](src^)
    resp.headers.set("Content-Type", "text/event-stream")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


struct McpEventSource(ChunkSource, Movable):
    """A ``ChunkSource`` that drains pre-formatted MCP SSE frames.

    Each ``next(cancel)`` pulls the next buffered frame from the
    subscriber's Python queue (``{"queue": [...frames...], "closed":
    bool}``).  When the queue is empty the source emits a ``:
    keep-alive`` heartbeat so the reactor always has bytes to flush;
    when the subscriber is marked closed AND drained it returns ``None``
    to end the stream.  A cancelled client is marked ``closed`` so the
    pool prunes it on the next broadcast.

    Frames are stored as fully-formatted SSE text (``data: <json>\\n\\n``)
    by :func:`mcp_notify`, so this source needs no re-serialisation —
    it just moves bytes.
    """

    var _sub: PythonObject

    def __init__(out self, sub: PythonObject):
        self._sub = sub.copy()

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        if cancel.cancelled():
            _ = self._sub.__setitem__("closed", value=PythonObject(True))
            return Optional[List[UInt8]]()
        # Same four calls as ``AgentEventSource.next``, and the same reason:
        # each one used to be a snippet compiled *per frame*, so an idle
        # stream paid tens of µs per writable edge to learn the queue was
        # empty. Plain attribute / method calls now.
        var q = self._sub.get(PythonObject("queue"), Python.list())
        var n = Int(py=q.__len__())
        if n > 0:
            # ``deque.popleft`` is O(1); this used ``list.pop(0)`` (O(n)
            # per frame, on every write to a busy stream).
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


def _mcp_subscribers() raises -> PythonObject:
    """Get or create the live SSE subscriber pool in ``sys._nova_mcp``."""
    # setdefault, not get-then-set: the pool is created once per process
    # but two threads (a reactor GET handler appending, a worker
    # broadcasting) can hit the first call together. With the old
    # get-then-set pair the loser's list was written and immediately
    # orphaned by the winner's — subscribers appended to it after that
    # never received a broadcast, silently.
    return _mcp_store().setdefault(
        PythonObject("sse_subscribers"), Python.list()
    )


def mcp_notify(method: String, params: String = "{}") raises:
    """Broadcast a server→client notification to every active SSE
    subscriber.

    The frame is ``{"jsonrpc":"2.0","method":<method>,"params":<params>}``
    delivered as a single ``data:`` SSE event.  Subscribers marked
    ``closed`` are pruned lazily from the pool.

    Example::

        mcp_notify(
            "notifications/message",
            '{"level":"info","data":"tool finished"}',
        )
    """
    # Assemble with the JSON writer, not concatenation: a method with a
    # quote in it used to produce invalid JSON (or a frame injection).
    var d = _new_object()
    d.set("jsonrpc", Value("2.0"))
    d.set("method", Value(method))
    d.set("params", loads(params))
    _broadcast_frame("data: " + dumps(d) + "\n\n")


def _mcp_lock() raises -> PythonObject:
    """The in-process lock serializing subscriber-pool mutations.

    The pool is touched from the reactor thread (GET handler appends) and
    worker threads (broadcasts prune while walking): mutating the list
    while another thread walks it raised IndexError and lost the whole
    frame. The lock lives in the store so every accessor shares one.
    """
    return _mcp_store().setdefault(
        PythonObject("_nova_mcp_lock"),
        Python.import_module("threading").Lock(),
    )


def _broadcast_frame(full: String) raises:
    """Append a pre-formatted SSE frame to every live subscriber's queue.

    Subscribers marked ``closed`` are pruned lazily from the pool.
    The whole prune-and-broadcast pass holds ``_mcp_lock()``: walking
    the pool while the GET handler appends (or another broadcast
    prunes) used to raise IndexError mid-walk and drop the frame for
    every subscriber.
    """
    var subs = _mcp_subscribers()
    var lock = _mcp_lock()
    _ = lock.acquire()
    try:
        _broadcast_frame_locked(subs, full)
    except e:
        _ = lock.release()
        raise e
    _ = lock.release()


def _broadcast_frame_locked(mut subs: PythonObject, full: String) raises:
    # Prune closed subscribers. Walk the pool **backwards** and mutate it in
    # place: an index below the one just removed never shifts. (A snapshot
    # is not an option here — ``PythonObject.copy()`` is Mojo's Copyable
    # copy, i.e. another handle to the *same* list, not Python's
    # ``list.copy()``.)
    var i = Int(py=subs.__len__()) - 1
    while i >= 0:
        var s = subs.__getitem__(PythonObject(i))
        var closed = s.get(PythonObject("closed"), PythonObject(False))
        if closed == PythonObject(True):
            _ = subs.remove(s)
        i -= 1
    # Broadcast to every survivor.
    var frame = PythonObject(full)
    var m = Int(py=subs.__len__())
    for i in range(m):
        var sub = subs.__getitem__(PythonObject(i))
        if subscriber_queue_full(sub):
            # Slow consumer: mark closed and stop feeding it; the next
            # broadcast's prune loop removes it, and the consumer drains
            # what is queued and then sees EOF.
            _ = sub.__setitem__("closed", value=PythonObject(True))
            continue
        var q = sub.get(PythonObject("queue"))
        _ = q.append(frame)


# ══════════════════════════════════════════════════════════════════════════════
# Sampling: server-initiated LLM sampling requests (2024-11-05)
# ══════════════════════════════════════════════════════════════════════════════


def mcp_request_sampling(
    messages_json: String,
    max_tokens: Int,
    system_prompt: String = "",
    temperature: Float64 = 1.0,
    stop_sequences: String = "[]",
    session_id: String = "",
) raises -> Int:
    """Issue a server-initiated ``sampling/createMessage`` request.

    The server sends a JSON-RPC *request* (with an id) to one session; a connected client answers it by POSTing a JSON-RPC
    *response* with the same id back to the MCP endpoint.  This call is
    non-blocking — poll for the answer with
    :func:`mcp_poll_sampling_result`.

    Args:
        messages_json: JSON array of ``CreateMessageRequest`` messages.
        max_tokens: Maximum tokens for the sampled completion.
        system_prompt: Optional system prompt.
        temperature: Sampling temperature (default 1.0).
        stop_sequences: Optional JSON array of stop strings.
        session_id: Issued target session. Omission requires one active session.

    Returns:
        The request id used to poll for the result.
    """
    var target = session_id
    var subs = _mcp_subscribers()
    if target == "":
        for i in range(Int(py=subs.__len__())):
            var sub = subs.__getitem__(PythonObject(i))
            if sub.get(PythonObject("closed"), PythonObject(False)) == PythonObject(True):
                continue
            var sid = String(sub["session"])
            if target != "" and target != sid:
                raise Error("Sampling requires an explicit target session")
            target = sid
    if target == "" or _mcp_sessions().get(PythonObject(target)) == PythonObject(None):
        raise Error("Sampling requires an issued target session")
    var connected = False
    for i in range(Int(py=subs.__len__())):
        var sub = subs.__getitem__(PythonObject(i))
        if String(sub["session"]) == target and sub.get(PythonObject("closed"), PythonObject(False)) != PythonObject(True):
            connected = True
    if not connected:
        raise Error("Sampling target has no active SSE stream")
    var store = _mcp_store()
    # itertools.count is a C-implemented iterator: __next__ is atomic
    # under the GIL, so two threads requesting sampling concurrently get
    # distinct ids. The old get→+1→set on the store dict could mint the
    # same id twice, and a colliding id meant one session's answer was
    # delivered to another session's poller.
    var counter = store.setdefault(
        PythonObject("sampling_id_counter"),
        Python.import_module("itertools").count(1),
    )
    var next_id = Int(py=counter.__next__())
    _ = store.setdefault(PythonObject("sampling_results"), Python.dict())

    var params = _new_object()
    params.set("messages", loads(messages_json))
    params.set("maxTokens", Value(max_tokens))
    if system_prompt != "":
        params.set("systemPrompt", Value(system_prompt))
    if temperature != 1.0:
        params.set("temperature", Value(temperature))
    if stop_sequences != "[]":
        params.set("stopSequences", loads(stop_sequences))
    var params_json = dumps(params)

    var d = _new_object()
    d.set("jsonrpc", Value("2.0"))
    d.set("id", Value(next_id))
    d.set("method", Value(MCP_SAMPLING_CREATE_MESSAGE))
    d.set("params", loads(params_json))
    var full = "data: " + dumps(d) + "\n\n"
    _ = _mcp_sweep_sampling()
    var pending = store.setdefault(PythonObject("sampling_pending"), Python.dict())
    pending[PythonObject(next_id)] = _sampling_entry(target, _now())
    for i in range(Int(py=subs.__len__())):
        var sub = subs.__getitem__(PythonObject(i))
        if String(sub["session"]) == target and sub.get(PythonObject("closed"), PythonObject(False)) != PythonObject(True):
            if subscriber_queue_full(sub):
                # Same slow-consumer trade as ``_broadcast_frame``.
                _ = sub.__setitem__("closed", value=PythonObject(True))
            else:
                _ = sub["queue"].append(PythonObject(full))
    return next_id


def mcp_poll_sampling_result(request_id: Int) raises -> Optional[String]:
    """Return (and consume) the result of a prior sampling request.

    Returns ``None`` while the client has not yet answered; the caller
    retries at its own cadence.
    """
    var store = _mcp_store()
    var results = store.setdefault(PythonObject("sampling_results"), Python.dict())
    var key = PythonObject(request_id)
    # ``Ellipsis`` stands in for "no such key": results are always JSON
    # strings, so one ``get`` plus one ``==`` answers both "is it there"
    # and (on the hit path) hands back the value to pop.
    var missing = Python.import_module("builtins").Ellipsis
    var val = results.get(key, missing)
    if val == missing:
        return Optional[String]()
    _ = results.pop(key)
    var text = String(val.__getitem__(PythonObject(0)))
    return Optional[String](text^)


def _try_handle_response_frame(body_text: String, session_id: String = "") raises -> Bool:
    """Store a JSON-RPC response frame as a sampling result.

    Response frames carry an id but no method; they arrive on the POST
    endpoint when a client answers a server-initiated request such as
    ``sampling/createMessage``.  The result is deposited into
    ``sampling_results[id]`` for :func:`mcp_poll_sampling_result`.
    """
    var parsed: Value
    try:
        parsed = loads(body_text)
    except:
        return False
    if not parsed.is_object():
        return False
    var has_method = True
    try:
        _ = parsed["method"]
    except:
        has_method = False
    if has_method:
        return False
    var has_id = False
    var rid: Int = 0
    try:
        var idv = parsed["id"]
        if idv.is_int():
            rid = Int(idv.int_value())
            has_id = True
    except:
        pass
    if not has_id:
        return False
    var store = _mcp_store()
    var pending = store.setdefault(PythonObject("sampling_pending"), Python.dict())
    var entry = pending.get(PythonObject(rid))
    var target = ""
    if entry != PythonObject(None):
        target = String(entry.__getitem__(PythonObject(0)))
    if entry == PythonObject(None) or session_id == "" or target != session_id:
        return False
    try:
        if parsed["jsonrpc"].string_value() != "2.0":
            return False
    except:
        return False
    var result_json = "{}"
    var is_error = False
    try:
        var rv = parsed["result"]
        result_json = dumps(rv)
    except:
        is_error = True
    if is_error:
        try:
            var ev = parsed["error"]
            result_json = '{"error":' + dumps(ev) + "}"
        except:
            return False
    _ = pending.pop(PythonObject(rid))
    var results = store.setdefault(PythonObject("sampling_results"), Python.dict())
    _ = results.__setitem__(
        PythonObject(rid), value=_sampling_result(result_json, _now())
    )
    return True
