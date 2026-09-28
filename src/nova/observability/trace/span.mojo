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
    _build_dict,
    _py_get_int,
    _py_get_str,
    _py_len,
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


def _record_to_dict(
    name: String,
    trace_id: String,
    span_id: String,
    parent_id: String,
    attrs: Dict[String, String],
    parent_idx: Int,
) raises -> PythonObject:
    """A span record dict: ids, name, timestamps, status, attributes.

    ``parentIdx`` is bookkeeping rather than trace data: where the parent
    sits in the store, so closing this span can hand the context back to
    it without a search. Exports drop it next to ``endNs``.
    """
    var pairs = Python.list()
    _ = pairs.append(PythonObject("traceId"))
    _ = pairs.append(PythonObject(trace_id))
    _ = pairs.append(PythonObject("spanId"))
    _ = pairs.append(PythonObject(span_id))
    _ = pairs.append(PythonObject("parentSpanId"))
    _ = pairs.append(PythonObject(parent_id))
    _ = pairs.append(PythonObject("name"))
    _ = pairs.append(PythonObject(name))
    _ = pairs.append(PythonObject("startTimeUnixNano"))
    _ = pairs.append(PythonObject(_now_ns()))
    _ = pairs.append(PythonObject("endNs"))
    _ = pairs.append(Python.int(0))
    _ = pairs.append(PythonObject("status"))
    _ = pairs.append(PythonObject("ok"))
    _ = pairs.append(PythonObject("parentIdx"))
    _ = pairs.append(Python.int(parent_idx))
    var attr_pairs = Python.list()
    for kv in attrs.items():
        _ = attr_pairs.append(PythonObject(kv.key))
        _ = attr_pairs.append(PythonObject(kv.value))
    _ = pairs.append(PythonObject("attrs"))
    _ = pairs.append(_build_dict(attr_pairs))
    return _build_dict(pairs)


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
    var rec = _record_to_dict(name, tid, span_id, parent_id, attrs, parent_idx)
    var store = _trace_store()
    # The record lands at the end: this index is how trace_span_end finds
    # it again in constant time.
    var idx = _py_len(store)
    _ = Python.evaluate("lambda l, r: l.append(r)")(store, rec)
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
        trace_id = String(Python.evaluate("lambda c: c['traceId']")(ctx))
        parent_id = String(Python.evaluate("lambda c: c['spanId']")(ctx))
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
        cur_span = String(Python.evaluate("lambda c: c['spanId']")(ctx))

    var found = False
    var parent_id = ""
    var parent_idx = -1
    var rec = PythonObject(None)

    if cur_span == span_id:
        var idx = _py_get_int(ctx, "idx")
        if idx >= 0 and idx < n:
            var cand = Python.evaluate("lambda l, i: l[i]")(store, Python.int(idx))
            # An export may have emptied the store underneath us: trust
            # the index only while it still names this span.
            if _py_get_str(cand, "spanId") == span_id:
                found = True
                rec = cand
                parent_id = _py_get_str(cand, "parentSpanId")
                parent_idx = _py_get_int(cand, "parentIdx")

    if not found:
        for i in range(n):
            var cand = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
            var sid = String(Python.evaluate("lambda r: r['spanId']")(cand))
            if sid == span_id:
                found = True
                rec = cand
                parent_id = String(
                    Python.evaluate("lambda r: r['parentSpanId']")(cand)
                )
                parent_idx = Int(
                    py=Python.int(Python.evaluate("lambda r: r.get('parentIdx', -1)")(cand))
                )
                break
    if not found:
        return

    _ = Python.evaluate("lambda r: r.__setitem__('endNs', __import__('time').time_ns())")(rec)
    _ = Python.evaluate("lambda r, s: r.__setitem__('status', s)")(rec, PythonObject(status))

    # Restore the parent as current context (only when we are the current span).
    if _is_py_none(ctx) or cur_span != span_id:
        return
    if parent_id == "":
        _clear_context()
    else:
        var trace_id = String(Python.evaluate("lambda c: c['traceId']")(ctx))
        _set_context(trace_id, parent_id, parent_idx)
