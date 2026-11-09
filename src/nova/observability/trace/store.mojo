"""Trace shared state — the export bridge and the thread-local.

Lowest layer of the ``nova.observability.trace`` package: every other
sub-module (``context`` / ``span`` / ``export``) and the
``TraceMiddleware`` facade build on these helpers.  Holding them here
keeps the package's dependency graph one-directional (store → context →
span → export → facade) so no import cycle is possible.

The spans themselves no longer live here — they live in
:mod:`nova.observability.trace.native`, in Mojo. What remains is the
seam: :func:`_span_records_to_py` hands the store to Python once per
export, in the shape the exporters were already written against, so the
request path never crosses into Python at all.

Everything here is spelled as a *method call* on an object we already
hold rather than as a compiled lambda. That matters more than it looks:
``Python.evaluate("lambda s: int(hasattr(s, 'x'))")`` compiles on every
call, and a compile costs ~10 µs against ~0.05 µs for the call itself —
measured on this tree, ~200×. Get-or-create is one ``dict.setdefault``,
not a hasattr-then-setattr-then-getattr of three compiles.
"""

from std.python import Python, PythonObject

from nova.core.clock import wall_clock_ns
from nova.core.rand import random_hex
from nova.observability.trace.pyops import _py_len
from nova.observability.trace.native import (
    native_at,
    native_drain_upto,
    native_len,
    native_random_hex,
)


def _drain_pending_export() raises:
    """Drop the spans a background OTLP export has already shipped.

    The exporter's worker thread runs in Python and cannot call back
    into Mojo, so it leaves the id of the last span it shipped in
    ``sys._nova_trace_pending_drain``. Reading the store is exactly when
    "already shipped" has to be honored, so that is when it is cashed
    in — see :func:`native_drain_upto` for why it is an id and not a
    count.

    The slot holds a *list* of such ids, one per export that finished
    since the last read: exports overlap and can finish in the other
    order, so the drain point must not be a single slot that the last
    (possibly earliest-started) export overwrites.  Draining up to every
    marker in turn lands on the furthest one still present, and a marker
    whose span has already gone drops nothing.  A bare id is accepted
    too — only this process writes the slot, but a marker left by a
    different version must not be silently dropped either.
    """
    var d = Python.import_module("sys").__getattr__("__dict__")
    # Take the writer's lock around get→pop: an export finishing between
    # the two calls had its marker erased by the pop, so the drain point
    # never advanced and the next export shipped those spans again.
    var lock = d.setdefault(
        PythonObject("_nova_trace_pending_lock"),
        Python.import_module("threading").Lock(),
    )
    _ = lock.acquire()
    var pending = d.get(PythonObject("_nova_trace_pending_drain"))
    _ = d.pop(PythonObject("_nova_trace_pending_drain"), PythonObject(None))
    _ = lock.release()
    if _is_py_none(pending):
        return
    # ``isinstance`` is a builtin, so the list-or-bare normalization costs
    # one attribute lookup and a call instead of a compile: this runs at
    # every read of the store, not once per process.
    var b = Python.import_module("builtins")
    var ids = pending
    if Int(py=Python.int(b.isinstance(ids, b.list))) == 0:
        var wrapped = Python.list()
        _ = wrapped.append(ids)
        ids = wrapped
    for i in range(_py_len(ids)):
        native_drain_upto(String(ids.__getitem__(Python.int(i))))


def _span_records_to_py() raises -> PythonObject:
    """Every recorded span, as a Python list of nine-slot records.

    The one place the Mojo store crosses into Python, and it runs once
    per export rather than once per span: that is what buys a request
    path with no Python in it, while :func:`trace_export_ndjson` and the
    OTLP helper — both written against these slots — keep seeing exactly
    the shape they saw before.

    Slots, in order: ``traceId``, ``spanId``, ``parentSpanId``, ``name``,
    ``startNs``, ``endNs``, ``status``, ``parentIdx``, ``attrs`` (flat
    ``[k, v, ...]``).
    """
    _drain_pending_export()
    var out = Python.list()
    for i in range(native_len()):
        var rec = native_at(i)
        var attrs = Python.list()
        for j in range(len(rec.attrs)):
            _ = attrs.append(PythonObject(rec.attrs[j]))
        var r = Python.list()
        _ = r.append(PythonObject(rec.trace_id))
        _ = r.append(PythonObject(rec.span_id))
        _ = r.append(PythonObject(rec.parent_span_id))
        _ = r.append(PythonObject(rec.name))
        _ = r.append(Python.int(rec.start_ns))
        _ = r.append(Python.int(rec.end_ns))
        _ = r.append(PythonObject(rec.status))
        _ = r.append(Python.int(rec.parent_idx))
        _ = r.append(attrs)
        _ = out.append(r)
    return out


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``.

    ``None`` is a singleton, so identity is ``id()`` equality. Cheaper
    than compiling ``lambda o: int(o is None)`` every call, and it does
    not depend on what ``bool(obj)`` happens to mean for the object.
    """
    var b = Python.import_module("builtins")
    return Int(py=Python.int(b.id(obj))) == Int(
        py=Python.int(b.id(PythonObject(None)))
    )


def _now_ns() -> Int:
    """Wall-clock nanoseconds since the Unix epoch — native.

    Reads ``CLOCK_REALTIME`` directly (no Python ``time`` round-trip);
    see :func:`nova.core.clock.wall_clock_ns`.
    """
    return wall_clock_ns()


def _new_hex_id(byte_len: Int) raises -> String:
    """Random hex string of ``2 * byte_len`` chars.

    16 bytes → 32-char trace id; 8 bytes → 16-char span id (W3C sizes).
    Drawn natively from the OS CSPRNG (``/dev/urandom``).
    """
    # Pooled, not one read per id: this is called twice per span, and at
    # ~3.3 µs a read it was the largest cost on the span path. See
    # :func:`native_random_hex` for why the pool is not shared with the
    # security path.
    return native_random_hex(byte_len)
