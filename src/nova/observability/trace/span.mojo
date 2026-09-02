"""Trace span lifecycle — start / end with parent chaining.

Third layer of the ``nova.observability.trace`` package: records spans
into the Python-backed store (``sys._nova_trace_spans``) and maintains
the thread-local current span via ``nova.observability.trace.context``.
Depends on ``store`` + ``context``; consumed by ``export`` and the
``TraceMiddleware`` facade.
"""

from std.collections import Dict
from std.python import Python, PythonObject

from nova.observability.trace.store import (
    _trace_store,
    _set_dict,
    _is_py_none,
    _now_ns,
    _new_hex_id,
)
from nova.observability.trace.context import (
    _current_context,
    _set_context,
    _clear_context,
)


def _record_to_dict(
    name: String,
    trace_id: String,
    span_id: String,
    parent_id: String,
    attrs: Dict[String, String],
) raises -> PythonObject:
    """A span record dict: ids, name, timestamps, status, attributes."""
    var rec = Python.dict()
    _set_dict(rec, "traceId", PythonObject(trace_id))
    _set_dict(rec, "spanId", PythonObject(span_id))
    _set_dict(rec, "parentSpanId", PythonObject(parent_id))
    _set_dict(rec, "name", PythonObject(name))
    _set_dict(rec, "startTimeUnixNano", PythonObject(_now_ns()))
    _set_dict(rec, "endNs", Python.int(0))
    _set_dict(rec, "status", PythonObject("ok"))
    var attrs_py = Python.dict()
    for kv in attrs.items():
        _set_dict(attrs_py, kv.key, PythonObject(kv.value))
    _set_dict(rec, "attrs", attrs_py)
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
    var rec = _record_to_dict(name, tid, span_id, parent_id, attrs)
    var store = _trace_store()
    _ = Python.evaluate("lambda l, r: l.append(r)")(store, rec)
    _set_context(tid, span_id)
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
    """
    var store = _trace_store()
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
    var found = False
    var parent_id = ""
    var rec_idx = Python.int(0)
    for i in range(n):
        var rec = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
        var sid = String(Python.evaluate("lambda r: r['spanId']")(rec))
        if sid == span_id:
            found = True
            rec_idx = Python.int(i)
            parent_id = String(Python.evaluate("lambda r: r['parentSpanId']")(rec))
            break
    if not found:
        return

    var rec = Python.evaluate("lambda l, i: l[i]")(store, rec_idx)
    _ = Python.evaluate("lambda r: r.__setitem__('endNs', __import__('time').time_ns())")(rec)
    _ = Python.evaluate("lambda r, s: r.__setitem__('status', s)")(rec, PythonObject(status))

    # Restore the parent as current context (only when we are the current span).
    var ctx = _current_context()
    if _is_py_none(ctx):
        return
    var cur_span = String(Python.evaluate("lambda c: c['spanId']")(ctx))
    if cur_span != span_id:
        return
    if parent_id == "":
        _clear_context()
    else:
        var trace_id = String(Python.evaluate("lambda c: c['traceId']")(ctx))
        _set_context(trace_id, parent_id)
