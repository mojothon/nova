"""MCP server→client session plumbing — SSE subscriber pool + sampling.

The GET handler mints one subscriber per ``MCP-Session-Id`` header,
buffering server-initiated notifications; ``mcp_request_sampling``
broadcasts ``sampling/createMessage`` over the same pool and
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

from nova.mcp.types import (
    _mcp_store,
    _new_object,
    MCP_SAMPLING_CREATE_MESSAGE,
)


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
    var sid = req.header("MCP-Session-Id", "")
    if sid == "":
        return nova_json(
            '{"jsonrpc":"2.0","error":{"code":-32000,"message":"Missing MCP-Session-Id header"}}',
            status=400,
        )

    var sub = Python.dict()
    _ = sub.__setitem__("queue", value=Python.list())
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
            var ev = q.pop(0)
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
    var store = _mcp_store()
    # The pool is only ever a list (this function is the sole writer), so
    # ``None`` back from ``get`` means "not created yet" and nothing else.
    var existing = store.get(PythonObject("sse_subscribers"))
    if existing == PythonObject(None):
        var fresh = Python.list()
        _ = store.__setitem__("sse_subscribers", value=fresh)
        return fresh
    return existing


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
    var full = "data: " + (
        '{"jsonrpc":"2.0","method":"' + method + '","params":' + params + "}"
    ) + "\n\n"
    _broadcast_frame(full)


def _broadcast_frame(full: String) raises:
    """Append a pre-formatted SSE frame to every live subscriber's queue.

    Subscribers marked ``closed`` are pruned lazily from the pool.
    """
    var subs = _mcp_subscribers()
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
        var q = subs.__getitem__(PythonObject(i)).get(PythonObject("queue"))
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
) raises -> Int:
    """Issue a server-initiated ``sampling/createMessage`` request.

    The server broadcasts a JSON-RPC *request* (with an id) over the SSE
    subscriber pool; a connected client answers it by POSTing a JSON-RPC
    *response* with the same id back to the MCP endpoint.  This call is
    non-blocking — poll for the answer with
    :func:`mcp_poll_sampling_result`.

    Args:
        messages_json: JSON array of ``CreateMessageRequest`` messages.
        max_tokens: Maximum tokens for the sampled completion.
        system_prompt: Optional system prompt.
        temperature: Sampling temperature (default 1.0).
        stop_sequences: Optional JSON array of stop strings.

    Returns:
        The request id used to poll for the result.
    """
    var store = _mcp_store()
    var next_id = Int(
        py=Python.int(store.get(PythonObject("sampling_next_id"), PythonObject(0)))
    ) + 1
    _ = store.__setitem__("sampling_next_id", value=PythonObject(next_id))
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

    var full = (
        "data: " + '{"jsonrpc":"2.0","id":' + String(next_id)
        + ',"method":"' + MCP_SAMPLING_CREATE_MESSAGE
        + '","params":' + params_json + "}\n\n"
    )
    _broadcast_frame(full)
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
    var text = String(val)
    return Optional[String](text^)


def _try_handle_response_frame(body_text: String) raises -> Bool:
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
            pass
    var store = _mcp_store()
    var results = store.setdefault(PythonObject("sampling_results"), Python.dict())
    _ = results.__setitem__(PythonObject(rid), value=PythonObject(result_json))
    return True
