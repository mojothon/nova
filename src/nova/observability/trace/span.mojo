"""Trace span lifecycle — start / end with parent chaining.

Third layer of the ``nova.observability.trace`` package: records spans
into the Python-backed store (``sys._nova_trace_spans``) and maintains
the thread-local current span via ``nova.observability.trace.context``.
Depends on ``store`` + ``context``; consumed by ``export`` and the
``TraceMiddleware`` facade.
"""

from std.collections import Dict
from std.python import Python, PythonObject

from nova.observability.trace.pyops import (
    _py_int_at,
    _py_len,
    _py_str_at,
)
from nova.observability.trace.store import (
    _trace_store,
    _is_py_none,
    _now_ns,
    _new_hex_id,
)
from nova.observability.trace.context import (
    _current_context,
    _current_context_idx,
    _set_context,
    _clear_context,
)


# A span record is nine slots in a Python list, in this order. Not a dict:
# a dict costs a zip-and-slice to build on every span and a string-keyed
# hash to read, and both happen on the request path, twice per span. The
# slots are fixed by construction, so only exports give them names — and
# they do it with the same aliases, because ``rec[7]`` tells nobody
# anything. Attributes ride as a flat ``[k, v, k, v]`` list for the same
# reason, and become a dict only when an export needs one.
comptime _REC_TRACE_ID = 0
comptime _REC_SPAN_ID = 1
comptime _REC_PARENT_SPAN_ID = 2
comptime _REC_NAME = 3
comptime _REC_START_NS = 4
comptime _REC_END_NS = 5
comptime _REC_STATUS = 6
comptime _REC_PARENT_IDX = 7
comptime _REC_ATTRS = 8


def _new_record(
    name: String,
    trace_id: String,
    span_id: String,
    parent_id: String,
    attrs: Dict[String, String],
    parent_idx: Int,
) raises -> PythonObject:
    """A span record: nine slots, in the order the ``_REC_*`` aliases give.

    ``parentIdx`` is bookkeeping rather than trace data: where the parent
    sits in the store, so closing this span can hand the context back to
    it without a search. Exports drop it next to ``endNs``.
    """
    var attr_pairs = Python.list()
    for kv in attrs.items():
        _ = attr_pairs.append(PythonObject(kv.key))
        _ = attr_pairs.append(PythonObject(kv.value))
    var rec = Python.list()
    _ = rec.append(PythonObject(trace_id))
    _ = rec.append(PythonObject(span_id))
    _ = rec.append(PythonObject(parent_id))
    _ = rec.append(PythonObject(name))
    _ = rec.append(Python.int(_now_ns()))
    _ = rec.append(Python.int(0))
    _ = rec.append(PythonObject("ok"))
    _ = rec.append(Python.int(parent_idx))
    _ = rec.append(attr_pairs)
    return rec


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
    var rec = _new_record(name, tid, span_id, parent_id, attrs, parent_idx)
    var store = _trace_store()
    # The record lands at the end: this index is how trace_span_end finds
    # it again in constant time.
    var idx = _py_len(store)
    _ = store.append(rec)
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
    var trace_id = ""
    var parent_id = ""
    var ctx = _current_context()
    if not _is_py_none(ctx):
        trace_id = _py_str_at(ctx, 0)
        parent_id = _py_str_at(ctx, 1)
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
    var store = _trace_store()
    var n = _py_len(store)
    var ctx = _current_context()
    var cur_span = ""
    if not _is_py_none(ctx):
        cur_span = _py_str_at(ctx, 1)

    var found = False
    var parent_id = ""
    var parent_idx = -1
    var rec = PythonObject(None)

    if cur_span == span_id:
        var idx = _py_int_at(ctx, 2)
        if idx >= 0 and idx < n:
            var cand = store.__getitem__(Python.int(idx))
            # An export may have emptied the store underneath us: trust
            # the index only while it still names this span.
            if _py_str_at(cand, _REC_SPAN_ID) == span_id:
                found = True
                rec = cand
                parent_id = _py_str_at(cand, _REC_PARENT_SPAN_ID)
                parent_idx = _py_int_at(cand, _REC_PARENT_IDX)

    if not found:
        for i in range(n):
            var cand = store.__getitem__(Python.int(i))
            var sid = _py_str_at(cand, _REC_SPAN_ID)
            if sid == span_id:
                found = True
                rec = cand
                parent_id = _py_str_at(cand, _REC_PARENT_SPAN_ID)
                parent_idx = _py_int_at(cand, _REC_PARENT_IDX)
                break
    if not found:
        return

    # ``_now_ns`` is native: the previous spelling reached into Python's
    # ``time.time_ns`` for a clock Mojo already reads directly.
    # Slots, not keys: the record is a list, and ``rec[i] = v`` writes
    # straight through — the dict spelling built a patch dict and merged
    # it, which cost a zip-and-slice to fill in two fields.
    rec[Python.int(_REC_END_NS)] = Python.int(_now_ns())
    rec[Python.int(_REC_STATUS)] = PythonObject(status)

    # Restore the parent as current context (only when we are the current span).
    if _is_py_none(ctx) or cur_span != span_id:
        return
    if parent_id == "":
        _clear_context()
    else:
        var trace_id = _py_str_at(ctx, 0)
        _set_context(trace_id, parent_id, parent_idx)
