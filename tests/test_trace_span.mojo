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
from nova.observability.trace.native import (
    native_at,
    native_close,
    native_clear,
    native_len,
    native_random_hex,
    native_ts_active,
    native_ts_clear,
    native_ts_index_of,
    native_ts_pairs,
    native_ts_remove,
    native_ts_set,
    native_ts_upsert,
)
from nova.observability.trace.store import (
    _is_py_none,
    _new_hex_id,
    _span_records_to_py,
)
from nova.testing.check import check
from nova.observability.trace.context import trace_build_traceparent, trace_parse_traceparent


def _current_span_id() raises -> String:
    """The thread's current span id, ``""`` when there is no context."""
    var ctx = _current_context()
    return ctx.span_id if ctx.active else String("")


def _record_index(span_id: String) raises -> Int:
    """Where *span_id* sits in the store, or ``-1`` when it is gone."""
    for i in range(native_len()):
        if native_at(i).span_id == span_id:
            return i
    return -1


def _idx_of_current() raises -> Int:
    """The index the current span recorded for itself (``-1`` when none)."""
    var ctx = _current_context()
    return ctx.idx if ctx.active else -1


def _idx_in_record(span_id: String) raises -> Int:
    """``parentIdx`` stored in *span_id*'s record (``-1`` when absent)."""
    var i = _record_index(span_id)
    if i == -1:
        return -1
    return native_at(i).parent_idx


def _end_ns_of(span_id: String) raises -> Int:
    """``endNs`` of *span_id*: ``0`` while open, ``-1`` when there is no record."""
    var i = _record_index(span_id)
    if i == -1:
        return -1
    return native_at(i).end_ns


def _store_len() raises -> Int:
    """How many spans the store currently holds."""
    return native_len()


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
    native_clear()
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
    # Both spans above are closed, so every durationMs must be a
    # number - a ``end_ns != 0`` guard flip leaves null behind.
    check(
        out.find('"durationMs":null') < 0,
        "finished spans carry numeric durations, not null",
    )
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


def case_span_records_to_py_shape_and_ids() raises:
    """The export bridge hands Python nine slots per span, in order.

    Every exporter — ndjson, OTLP — was written against this slot list,
    and nothing else in the package crosses into Python per span.  Slot
    order, id widths and the index/attr shapes are therefore a wire
    format, not an implementation detail.
    """
    trace_reset()
    var root = trace_span_start("root", {"k": "v"})
    var child = trace_span_start("child")
    var recs = _span_records_to_py()
    check(Int(py=recs.__len__()) == 2, "two spans in the export")

    var r0 = recs[0]
    check(Int(py=r0.__len__()) == 9, "nine slots per span")
    var trace_id = String(py=r0[0])
    check(len(trace_id.bytes()) == 32, "trace id is 32 hex chars: " + trace_id)
    check(String(py=r0[1]) == root, "span id is slot 1")
    check(String(py=r0[2]) == "", "a root span has no parent id")
    check(String(py=r0[3]) == "root", "the name is slot 3")
    check(Int(py=r0[4]) > 0, "startNs is a positive int in slot 4")
    check(String(py=r0[6]) == "ok", "the status is slot 6")
    check(Int(py=r0[7]) == -1, "a root span records parent index -1")
    var attrs = r0[8]
    check(Int(py=attrs.__len__()) == 2, "attrs stay a flat k/v list")
    check(
        String(py=attrs[0]) == "k" and String(py=attrs[1]) == "v",
        "attrs keep their order",
    )

    var r1 = recs[1]
    check(String(py=r1[1]) == child, "child span id is slot 1")
    check(String(py=r1[2]) == root, "the parent id is slot 2")
    check(
        Int(py=r1[7]) == 0,
        "a child records its parent's index, not a timestamp",
    )
    check(
        Int(py=r1[7]) < Int(py=r1[4]),
        "the index is not confused with startNs",
    )
    # The same trace: a child inherits the trace id of its root.
    check(String(py=r1[0]) == trace_id, "one trace id for the whole tree")

    # Id widths follow W3C: 8 bytes → 16 chars, 16 bytes → 32 chars.
    check(len(_new_hex_id(8).bytes()) == 16, "span ids are 16 hex chars")
    check(len(_new_hex_id(16).bytes()) == 32, "trace ids are 32 hex chars")
    var hex_id = _new_hex_id(16)
    for i in range(hex_id.byte_length()):
        var c = hex_id.unsafe_ptr()[unsafe_offset=i]
        check(
            (c >= UInt8(48) and c <= UInt8(57)) or (c >= UInt8(97) and c <= UInt8(102)),
            "ids are lowercase hex: " + hex_id,
        )

    # ``_is_py_none`` is identity, not truthiness: 0 and "" are not None.
    check(_is_py_none(PythonObject(None)), "None is None")
    check(not _is_py_none(PythonObject(0)), "0 is not None")
    check(not _is_py_none(PythonObject("")), "empty string is not None")


def case_traceparent_w3c_edges() raises:
    """The W3C traceparent parser's rejections and the sampled bit.

    Middleware tests only ever feed *valid* traceparents through — the
    parser's rejection edges were never exercised directly.  Per the
    W3C Trace Context spec: an unknown version, a wrong part count, a
    wrong-length id, a non-hex byte, and an all-zero id all MUST be
    treated as invalid (the caller starts a fresh trace); the sampled
    flag is bit 0 of the flags byte, and the other bits are reserved —
    flags ``02`` is a valid, *unsampled* context, not garbage.
    """
    # the canonical valid form round-trips
    var good = "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01"
    var parsed = trace_parse_traceparent(good)
    if not parsed:
        raise Error("the canonical form should parse")
    check(
        parsed.value().trace_id == "0123456789abcdef0123456789abcdef",
        "the trace id is carried",
    )
    check(parsed.value().span_id == "fedcba9876543210", "the span id is carried")
    check(parsed.value().sampled, "flags 01 means sampled")

    # rejections: every one of these starts a fresh trace downstream
    check(
        not trace_parse_traceparent(""),
        "an empty header is invalid",
    )
    check(
        not trace_parse_traceparent("00-abc"),
        "a wrong part count is invalid",
    )
    check(
        not trace_parse_traceparent("00-0123456789abcdef0123456789abcdef-fedcba9876543210"),
        "a missing flags field is invalid",
    )
    check(
        not trace_parse_traceparent(
            "ff-0123456789abcdef0123456789abcdef-fedcba9876543210-01"
        ),
        "an unknown version is invalid",
    )
    check(
        not trace_parse_traceparent(
            "00-0123456789abcdef0123456789abcz-fedcba9876543210-01"
        ),
        "a non-hex byte in the trace id is invalid",
    )
    check(
        not trace_parse_traceparent("00-0123456789abcdef-fedcba9876543210-01"),
        "a short trace id is invalid",
    )
    check(
        not trace_parse_traceparent(
            "00-00000000000000000000000000000000-fedcba9876543210-01"
        ),
        "an all-zero trace id is invalid",
    )
    check(
        not trace_parse_traceparent(
            "00-0123456789abcdef0123456789abcdef-0000000000000000-01"
        ),
        "an all-zero span id is invalid",
    )

    check(
        not trace_parse_traceparent(
            "00-0123456789abcdef0123456789abcdef-fedcba9876543210-0g"
        ),
        "non-hex flags are invalid",
    )

    # the sampled bit is bit 0 — the reserved bits are not garbage
    var reserved = trace_parse_traceparent(
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-02"
    )
    if not reserved:
        raise Error("flags 02 should parse")
    check(not reserved.value().sampled, "flags 02 is unsampled: only bit 0 votes")
    var both = trace_parse_traceparent(
        "00-0123456789abcdef0123456789abcdef-fedcba9876543210-03"
    )
    check(both.value().sampled, "flags 03 is sampled")

    # the builder writes exactly two flag spellings
    check(
        trace_build_traceparent("0123456789abcdef0123456789abcdef", "fedcba9876543210")
        == "00-0123456789abcdef0123456789abcdef-fedcba9876543210-01",
        "the builder defaults to sampled",
    )
    check(
        trace_build_traceparent(
            "0123456789abcdef0123456789abcdef", "fedcba9876543210", sampled=False
        )
        == "00-0123456789abcdef0123456789abcdef-fedcba9876543210-00",
        "the builder spells unsampled as 00",
    )


def case_store_bare_id_marker() raises:
    """A bare-id drain marker — the cross-version compatibility path.

    ``mark_shipped_upto`` always writes a *list*, but
    ``_drain_pending_export`` promises a bare id is accepted too ("a
    marker left by a different version must not be silently dropped").
    That branch had no witness: with the isinstance normalization gone,
    a bare id is iterated as *characters* — ``len(str)`` is the id's hex
    length and ``ids[0]`` is its first letter, so nothing drains and the
    shipped spans get exported a second time.

    Also pinned: a marker whose span is no longer in the store drops
    nothing and must not raise (drain points are ids, not offsets).
    """
    trace_reset()
    var first = trace_span_start("first")
    trace_span_end(first)
    var second = trace_span_start("second")
    trace_span_end(second)

    var sysd = Python.import_module("sys").__getattr__("__dict__")
    var slot = PythonObject("_nova_trace_pending_drain")

    # A bare id (string), not the list the exporter writes.
    _ = sysd.__setitem__(slot, value=PythonObject(first))
    var left = trace_export_ndjson()
    check(
        left.find("first") == -1,
        "a bare-id marker must still drain its span, got: " + left,
    )
    check(
        left.find("second") != -1,
        "spans recorded after the marker must survive, got: " + left,
    )

    # A marker for a span that is already gone: drop nothing, raise nothing.
    _ = sysd.__setitem__(slot, value=PythonObject("deadbeefdeadbeef"))
    var left2 = trace_export_ndjson()
    check(
        left2.find("second") != -1,
        "an unknown marker must not drop the remaining spans, got: " + left2,
    )


def case_random_hex_format_pool_and_drain_trap() raises:
    """The native_random_hex contract: format, freshness, and the drain/refill trap.

    The id generator had no direct test at all — ids only showed up in
    shape assertions where any string would pass.  Three contracts:

    - Format: exactly 2n **lowercase** hex chars (an uppercase alphabet
      or a broken nibble shift must fail).
    - Freshness: successive draws of the same size never repeat (the
      pool's bookkeeping must consume bytes, or the same window is
      handed out twice).
    - The documented drain trap: the slot counts bytes LEFT, not bytes
      used — so drawing the pool down to exactly zero and then past it
      must refill and yield real bytes, never the mapping's zeros (the
      docstring: "zero bytes used would read as a full, untouched pool
      and hand out the mapping's zeros as random ids").  500 + 12 + 16
      + 500 walks every branch: mid-pool, exact exhaustion, refill at
      zero, and a refill followed by a large draw.
    """
    trace_reset()

    # 1. Format: 16 bytes -> 32 lowercase hex chars.
    var id1 = native_random_hex(16)
    check(id1.byte_length() == 32, "16 bytes must render 32 hex chars")
    _check_lower_hex(id1)

    # 2. The drain walk: 500 (mid-pool), 12 (exactly empties), 16
    #    (refill at zero), 500 (post-refill large draw).
    var d0 = native_random_hex(500)
    var d1 = native_random_hex(12)
    var d2 = native_random_hex(16)
    var d3 = native_random_hex(500)
    _check_lower_hex(d0)
    _check_lower_hex(d1)
    _check_lower_hex(d2)
    _check_lower_hex(d3)

    # 3. Freshness: no two draws may repeat (a pool that never
    #    consumes hands out the same window twice).
    check(d0 != d3, "the two 500-byte draws must differ")
    check(d1 != d2, "the small draws must differ")

    # 4. Both nibble halves must appear AT THEIR POSITIONS: byte i's
    #    high nibble sits at char 2i, its low nibble at char 2i+1.  A
    #    broken high-nibble shift collapses the even positions to 0-7
    #    while the odd positions still look normal — a whole-string
    #    charset check cannot see that.
    var all = d0 + d1 + d2 + d3
    var saw_low_hi = False
    var saw_high_hi = False
    var saw_low_lo = False
    var saw_high_lo = False
    for i in range(all.byte_length()):
        var ch = ord(all[byte=i])
        if ch <= 55:
            if i % 2 == 0:
                saw_low_hi = True
            else:
                saw_low_lo = True
        if ch >= 97 and ch <= 102:
            if i % 2 == 0:
                saw_high_hi = True
            else:
                saw_high_lo = True
    check(saw_low_hi, "high nibbles 0-7 must appear")
    check(saw_high_hi, "high nibbles 8-f must appear")
    check(saw_low_lo, "low nibbles 0-7 must appear")
    check(saw_high_lo, "low nibbles 8-f must appear")
    print("[OK] case_random_hex_format_pool_and_drain_trap")


def _check_lower_hex(s: String) raises:
    """Every char is 0-9a-f, and the string is not all zeros."""
    var nonzero = False
    for i in range(s.byte_length()):
        var ch = ord(s[byte=i])
        var ok = (
            (ch >= 48 and ch <= 57)
            or (ch >= 97 and ch <= 102)
        )
        check(ok, "char " + String(i) + " must be lowercase hex")
        if ch != 48:
            nonzero = True
    check(nonzero, "the draw must not be all zeros")


def case_tracestate_pairs_upsert_index_remove() raises:
    """The native tracestate pair store had no direct witness.

    tracestate propagation round-trips through this flat list: upsert
    appends or updates in place, index_of reports PAIR offsets (two
    slots per member — upsert and remove derive the value slot as
    i+1 from it), and remove must preserve everyone else's order.
    """
    native_ts_clear()
    check(not native_ts_active(), "clear unsets the tracestate")

    # Appends keep the [k, v, k, v] shape and mark the slot active.
    native_ts_upsert("unit_ts_alpha", "1")
    check(native_ts_active(), "upsert marks the tracestate active")
    native_ts_upsert("unit_ts_beta", "2")
    var ps = native_ts_pairs()
    check(
        len(ps) == 4 and ps[0] == "unit_ts_alpha" and ps[1] == "1"
        and ps[2] == "unit_ts_beta" and ps[3] == "2",
        "appends keep [k, v, k, v]",
    )
    check(native_ts_index_of("unit_ts_alpha") == 0, "the first member is pair-index 0")
    check(
        native_ts_index_of("unit_ts_beta") == 2,
        "the second member is pair-index 2 (pair offsets, not member numbers)",
    )
    check(native_ts_index_of("unit_ts_missing") == -1, "a missing key reports -1")

    # An update overwrites the value slot in place; neighbours stay put.
    native_ts_upsert("unit_ts_alpha", "9")
    var ps2 = native_ts_pairs()
    check(
        len(ps2) == 4 and ps2[0] == "unit_ts_alpha" and ps2[1] == "9"
        and ps2[2] == "unit_ts_beta",
        "an update overwrites in place and keeps positions",
    )

    # The pair-offset contract has a sharp edge: a VALUE that equals a
    # KEY must not be found.  A member-number scan (i += 1) would find
    # it at slot 1.
    var tricky = List[String]()
    tricky.append("unit_ts_k")
    tricky.append("unit_ts_m")
    tricky.append("unit_ts_m")
    tricky.append("w")
    native_ts_set(tricky)
    check(
        native_ts_index_of("unit_ts_m") == 2,
        "a value equal to a key is not a key",
    )

    # Remove keeps everyone else in order; a second remove is False.
    check(native_ts_remove("unit_ts_k"), "remove reports True")
    var ps3 = native_ts_pairs()
    check(
        len(ps3) == 2 and ps3[0] == "unit_ts_m" and ps3[1] == "w",
        "remove preserves the rest's order",
    )
    check(not native_ts_remove("unit_ts_k"), "removing an absent key is False")

    native_ts_clear()
    check(len(native_ts_pairs()) == 0, "clear empties the list")
    print("[OK] case_tracestate_pairs_upsert_index_remove")


def case_native_close_stamps_index_zero() raises:
    """The native_close stamp must cover index 0 like any other index.

    The bounds guard is ``i < 0 or i >= len``; a ``<= 0`` flip
    treats the FIRST record as out of range and silently drops
    the stamp. The guard's other side is exercised too: an
    out-of-range id closes nothing and raises nothing.
    """
    trace_reset()
    var root = trace_span_start("root")
    native_close(0, 12345, "timeout")
    check(native_at(0).status == "timeout", "index 0 is stamped")
    check(native_at(0).end_ns == 12345, "the end stamp landed")
    # i == len is the poisoned boundary: the second clause of the
    # guard is `i >= len`, and flipping it to `>` lets the one-past-
    # the-end id through into an OOB write.
    native_close(1, 1, "nope")
    native_close(99, 1, "nope")
    native_close(-1, 1, "nope")
    check(
        native_at(0).status == "timeout",
        "an out-of-range close is a no-op",
    )

def main() raises:
    case_native_close_stamps_index_zero()
    case_nested_spans_restore_the_parent()
    case_a_drained_store_does_not_trick_the_index()
    case_out_of_order_end_closes_without_moving_the_context()
    case_the_current_span_records_its_own_index()
    case_the_index_never_reaches_the_export()
    case_indices_stay_aligned_across_many_spans()
    case_span_records_to_py_shape_and_ids()
    case_traceparent_w3c_edges()
    case_store_bare_id_marker()
    case_random_hex_format_pool_and_drain_trap()
    case_tracestate_pairs_upsert_index_remove()
