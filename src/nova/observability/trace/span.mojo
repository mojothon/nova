"""Trace span lifecycle — start / end with parent chaining.

Third layer of the ``nova.observability.trace`` package: records spans
into the Mojo-native store (:mod:`nova.observability.trace.native`) and
maintains the thread-local current span via
``nova.observability.trace.context``.  Depends on ``store`` + ``context``;
consumed by ``export`` and the ``TraceMiddleware`` facade.

Nothing on this path touches Python any more, and that is the whole point
of it: a span is started and ended once per instrumented operation, and a
Python crossing in there (GIL plus objects to build) cost more than the
work it was bookkeeping for. The store is a Mojo list, the current span is
a Mojo struct in TLS, the ids come from the OS CSPRNG and the clock reads
``CLOCK_REALTIME`` directly.
"""

from std.collections import Dict, List

from nova.observability.trace.native import (
    native_append,
    native_at,
    native_close,
    native_find,
    native_len,
    native_span_id_at,
)
from nova.observability.trace.store import _new_hex_id, _now_ns
from nova.observability.trace.context import (
    _current_context,
    _current_context_idx,
    _set_context,
    _clear_context,
)


def _attrs_to_pairs(attrs: Dict[String, String]) -> List[String]:
    """Attributes as a flat ``[k, v, k, v]`` list.

    Flat for the same reason the old Python record was: built once per
    span, and only becomes a dict when an export needs one — which is off
    this path.
    """
    var out = List[String]()
    for kv in attrs.items():
        out.append(kv.key)
        out.append(kv.value)
    return out^


def _span_start_with_parent(
    name: String,
    trace_id: String,
    parent_id: String,
    attrs: Dict[String, String],
) raises -> String:
    """Start a span under an explicit parent and push it as current.

    When *trace_id* is empty a new trace is created.  Returns the new
    16-hex ``span_id`` and makes the span the thread's current context.
    """
    var tid = trace_id
    if tid == "":
        tid = _new_hex_id(16)
    var span_id = _new_hex_id(8)
    # Where the parent sits, so closing this span can hand the context
    # back to it without searching the store.
    var parent_idx = _current_context_idx()
    # The record lands at the end, and that index is how trace_span_end
    # finds it again in constant time.
    var idx = native_append(
        tid, span_id, parent_id, name, _attrs_to_pairs(attrs), parent_idx
    )
    _set_context(tid, span_id, idx)
    return span_id


def trace_span_start(
    name: String, attrs: Dict[String, String] = Dict[String, String]()
) raises -> String:
    """Start a child span under the thread's current context.

    When no span is active on this thread (standalone use outside a
    ``TraceMiddleware`` request), a new trace is started and this span
    becomes its root.  Returns the new 16-hex ``span_id``, which becomes
    the current context until :func:`trace_span_end` is called.

    Example::

        var sid = trace_span_start("db.query", {"table": "users"})
        try:
            ... run query ...
            trace_span_end(sid)
        except e:
            trace_span_end(sid, "error")
            raise e
    """
    var ctx = _current_context()
    var trace_id = String("")
    var parent_id = String("")
    if ctx.active:
        trace_id = ctx.trace_id
        parent_id = ctx.span_id
    return _span_start_with_parent(name, trace_id, parent_id, attrs)


def trace_span_end(span_id: String, status: String = "ok") raises:
    """Close the span *span_id* and restore its parent as current context.

    *status* is ``"ok"`` or ``"error"``.  When the span is not the
    thread's current span (already closed or closed out of order) the
    context is left untouched.

    The current span carries its own index in the store, so closing it is
    constant time. Only the out-of-order case falls back to scanning —
    the store keeps every span until the next export, so that scan grew
    with the process's whole history, and with it the cost of every
    request after the first.
    """
    var ctx = _current_context()
    var cur_span = ctx.span_id if ctx.active else String("")
    var close_idx = -1

    if ctx.active and cur_span == span_id and ctx.idx >= 0:
        # Trust the carried index only while it still names this span: an
        # export may have emptied the store underneath us.
        if ctx.idx < native_len() and native_span_id_at(ctx.idx) == span_id:
            close_idx = ctx.idx
    if close_idx == -1:
        close_idx = native_find(span_id)
    if close_idx == -1:
        return

    var rec = native_at(close_idx)
    var parent_id = rec.parent_span_id
    var parent_idx = rec.parent_idx
    native_close(close_idx, _now_ns(), status)

    # Restore the parent as current context (only when we are the current span).
    if not ctx.active or cur_span != span_id:
        return
    if parent_id == "":
        _clear_context()
    else:
        _set_context(ctx.trace_id, parent_id, parent_idx)
