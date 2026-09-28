"""Span lifecycle: closing a span must not depend on searching the store.

``trace_span_end`` used to walk the whole span store to find the record it
was closing. The store keeps every span until the next export — it is
never trimmed — so that walk cost O(spans recorded so far), and a process
got slower with every request it served: measured at ~36 ms per request
after a few thousand spans, against ~1 µs for the same request without
tracing.

The fix closes the current span through the index it recorded for itself,
verified before use (an export may have emptied the store under it), and
falls back to the search only for the out-of-order case — which is also
the only case where the *old* behaviour is observable, since closing a
span that is not current never touches the context anyway.

These cases pin the equivalence: nesting still restores the parent, an
export in the middle still leaves the context alone, out-of-order closes
still set ``endNs`` without moving the context, and the index never leaks
into what gets exported.

Run: pixi run mojo run -I src tests/test_trace_span.mojo
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.observability.trace import (
    trace_export_ndjson,
    trace_reset,
    trace_span_end,
    trace_span_start,
)
from nova.observability.trace.context import _current_context
from nova.observability.trace.store import _is_py_none, _trace_store
from nova.testing.check import check


def _current_span_id() raises -> String:
    """The thread's current span id, ``""`` when there is no context."""
    var ctx = _current_context()
    if _is_py_none(ctx):
        return ""
    return String(Python.evaluate("lambda c: c['spanId']")(ctx))


def _record_of(span_id: String) raises -> PythonObject:
    """The store record for *span_id*, or Python ``None`` when absent."""
    var store = _trace_store()
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
    for i in range(n):
        var rec = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
        if String(Python.evaluate("lambda r: r['spanId']")(rec)) == span_id:
            return rec
    return PythonObject(None)


def _idx_of_current() raises -> Int:
    """The index the current span recorded for itself (``-1`` when none)."""
    var ctx = _current_context()
    if _is_py_none(ctx):
        return -1
    return Int(py=Python.int(Python.evaluate("lambda c: c.get('idx', -1)")(ctx)))


def _idx_in_record(span_id: String) raises -> Int:
    """``parentIdx`` stored in *span_id*'s record (``-1`` when absent)."""
    var rec = _record_of(span_id)
    if _is_py_none(rec):
        return -1
    return Int(py=Python.int(Python.evaluate("lambda r: r.get('parentIdx', -1)")(rec)))


def _end_ns_of(span_id: String) raises -> Int:
    """``endNs`` of *span_id*: ``0`` while open, ``-1`` when there is no record."""
    var rec = _record_of(span_id)
    if _is_py_none(rec):
        return -1
    return Int(py=Python.int(Python.evaluate("lambda r: r['endNs']")(rec)))


def _store_len() raises -> Int:
    """How many spans the store currently holds."""
    var store = _trace_store()
    return Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))


# ── Cases ─────────────────────────────────────────────────────────


def case_nested_spans_restore_the_parent() raises:
    """Closing a child hands the context back to its parent.

    The parent's index travels inside the child's record — without it the
    parent would have lost its index when the child became current, and
    closing the parent would fall back to the search.
    """
    trace_reset()
    var root = trace_span_start("root")
    var child = trace_span_start("child")
    check(_current_span_id() == child, "the child is current while open")

    trace_span_end(child)
    check(
        _current_span_id() == root,
        "closing the child restores the parent as current",
    )
    check(_end_ns_of(child) != 0, "and the child is really closed")

    trace_span_end(root)
    check(
        _current_span_id() == "",
        "closing the root clears the context — it has no parent",
    )
    check(_end_ns_of(root) != 0, "and the root is closed too")


def case_a_drained_store_does_not_trick_the_index() raises:
    """The index is verified, not trusted: a drained store invalidates it.

    A successful OTLP export empties the store, so a context can hold an
    index that no longer names anything. Closing then must neither crash
    nor move the context — which is exactly what the search used to do
    when it found nothing.
    """
    trace_reset()
    var root = trace_span_start("root")
    # Drain the store behind the context's back, the way an export does.
    var sys = Python.import_module("sys")
    _ = Python.evaluate("lambda s: setattr(s, '_nova_trace_spans', [])")(sys)
    check(
        _store_len() == 0,
        "the store is empty while the context still stands",
    )

    trace_span_end(root)
    check(
        _current_span_id() == root,
        "closing on a stale index leaves the context alone",
    )


def case_out_of_order_end_closes_without_moving_the_context() raises:
    """Closing a span that is not current sets its end but keeps context.

    This is the one case that still walks the store, and the only case
    where the walk was observable at all.
    """
    trace_reset()
    var root = trace_span_start("root")
    var child = trace_span_start("child")

    trace_span_end(root)  # out of order: child is current
    check(
        _end_ns_of(root) != 0,
        "the out-of-order span is still closed where it sits",
    )
    check(
        _current_span_id() == child,
        "but the context stays on the current span",
    )


def case_the_current_span_records_its_own_index() raises:
    """The mechanism itself: a started span knows where it sits.

    The semantic cases below pass either way — the search is a correct
    fallback — so this one pins that the constant-time path is actually
    armed. Drop the index and it goes red while everything else stays
    green, which is the whole point of having it.
    """
    trace_reset()
    var root = trace_span_start("root")
    check(_idx_of_current() == 0, "the first span sits at index 0")
    var child = trace_span_start("child")
    check(_idx_of_current() == 1, "and the second at index 1")
    check(
        _idx_in_record(child) == 0,
        "the child carries its parent's index, so unwinding stays O(1)",
    )


def case_the_index_never_reaches_the_export() raises:
    """``parentIdx`` is bookkeeping: exports must not grow a field."""
    trace_reset()
    var root = trace_span_start("root")
    var child = trace_span_start("child")
    trace_span_end(child)
    trace_span_end(root)

    var out = trace_export_ndjson()
    check(
        out.find("parentIdx") < 0,
        "the index a span keeps for its parent is not trace data",
    )
    check(out.find("endNs") < 0, "and neither is the raw end timestamp")
    check(out.find("durationMs") >= 0, "duration is still exported")
    check(out.find("parentSpanId") >= 0, "and so is the parent span id")


def case_indices_stay_aligned_across_many_spans() raises:
    """Fifty nested spans, closed last-in-first-out: each finds its own.

    Starting a span makes it a child of whatever is current, so fifty
    starts are a fifty-deep chain — closing them in start order would be
    closing the outermost first, i.e. out of order.
    """
    trace_reset()
    var ids = List[String]()
    for i in range(50):
        ids.append(trace_span_start("span" + String(i)))
    check(_store_len() == 50, "every span is in the store")

    var i = 49
    while i >= 0:
        trace_span_end(ids[i])
        i -= 1
    check(
        _end_ns_of(ids[49]) != 0 and _end_ns_of(ids[0]) != 0,
        "closing innermost-first closed all of them, first and last alike",
    )
    check(
        _current_span_id() == "",
        "and unwinding the whole chain cleared the context",
    )


def main() raises:
    case_nested_spans_restore_the_parent()
    case_a_drained_store_does_not_trick_the_index()
    case_out_of_order_end_closes_without_moving_the_context()
    case_the_current_span_records_its_own_index()
    case_the_index_never_reaches_the_export()
    case_indices_stay_aligned_across_many_spans()
