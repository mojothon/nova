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

from nova.observability.trace.native import native_finish, native_start
from nova.observability.trace.store import _now_ns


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
    # One call, one mapping: ids, append and context push all live in
    # the same home, and finding it five times cost more than the work.
    return native_start(name, _attrs_to_pairs(attrs), trace_id, parent_id)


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
    # The current context is read inside the same mapping: no parent
    # given means "child of whatever this thread is in".
    return native_start(name, _attrs_to_pairs(attrs))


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
    # Closing, and handing the context back to the parent, happen in the
    # one mapping this call pays for.
    _ = native_finish(span_id, _now_ns(), status)
