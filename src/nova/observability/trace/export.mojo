"""Trace export and reset.

Fourth layer of the ``nova.observability.trace`` package: NDJSON export
of the recorded spans and full state reset (including the thread-local
context and request tracestate).
"""

from std.python import Python, PythonObject

from nova.observability.trace.native import native_clear
from nova.observability.trace.pyops import _py_len
from nova.observability.trace.store import _span_records_to_py
from nova.observability.trace.context import _clear_context, _clear_tracestate


def trace_export_ndjson() raises -> String:
    """Serialize all recorded spans as NDJSON — one JSON object per line.

    Each line carries ``traceId``, ``spanId``, ``parentSpanId``, ``name``,
    ``startTimeUnixNano``, ``status``, ``attrs`` and ``durationMs``
    (``null`` for unclosed spans).  Suitable for the structured NDJSON
    logger or direct ingestion by a collector.
    """
    # Records cross into Python here, once per export — the span path
    # itself never does.
    var store = _span_records_to_py()
    var n = _py_len(store)
    var json_mod = Python.import_module("json")
    # Records are nine slots, so this is where they get their names back:
    # the key tuple is built once per export and zipped against each record.
    # ``endNs`` and ``parentIdx`` are bookkeeping and dropped; ``attrs``
    # rides as a flat [k, v, k, v] list and becomes a dict here.
    var keys = Python.list()
    _ = keys.append(PythonObject("traceId"))
    _ = keys.append(PythonObject("spanId"))
    _ = keys.append(PythonObject("parentSpanId"))
    _ = keys.append(PythonObject("name"))
    _ = keys.append(PythonObject("startTimeUnixNano"))
    _ = keys.append(PythonObject("endNs"))
    _ = keys.append(PythonObject("status"))
    _ = keys.append(PythonObject("parentIdx"))
    _ = keys.append(PythonObject("attrs"))
    var b = Python.import_module("builtins")
    var seps = Python.list()
    _ = seps.append(PythonObject(","))
    _ = seps.append(PythonObject(":"))
    var sep_tuple = b.tuple(seps)
    var out = String("")
    for i in range(n):
        var rec = store.__getitem__(Python.int(i))
        # dict(zip(keys, rec)) minus the bookkeeping slots, then attrs and
        # durationMs — in that order, because dict(mapping, **kwargs) puts
        # the mapping's keys first and the kwargs after them.
        var d = Python.dict()
        for j in range(len(keys)):
            var name = String(keys[j])
            if name == "endNs" or name == "parentIdx" or name == "attrs":
                continue
            _ = d.__setitem__(keys[j], value=rec.__getitem__(Python.int(j)))
        var flat = rec.__getitem__(Python.int(8))
        var n_flat = Int(py=Python.int(flat.__len__()))
        var attrs = Python.dict()
        for j in range(0, n_flat, 2):
            _ = attrs.__setitem__(
                flat.__getitem__(Python.int(j)),
                value=flat.__getitem__(Python.int(j + 1)),
            )
        _ = d.__setitem__(PythonObject("attrs"), value=attrs)
        var end_ns = Int(py=rec.__getitem__(Python.int(5)))
        var dur = Python.none()
        if end_ns != 0:
            var start_ns = Int(py=rec.__getitem__(Python.int(4)))
            var ms = Float64(end_ns - start_ns) / 1e6
            dur = b.round(PythonObject(ms), PythonObject(3))
        _ = d.__setitem__(PythonObject("durationMs"), value=dur)
        out += String(json_mod.dumps(d, separators=sep_tuple)) + "\n"
    return out^


def trace_reset() raises:
    """Clear all recorded spans, the current thread context and the
    current tracestate (for tests)."""
    native_clear()
    _clear_context()
    _clear_tracestate()
