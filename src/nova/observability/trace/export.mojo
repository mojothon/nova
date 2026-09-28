"""Trace export and reset.

Fourth layer of the ``nova.observability.trace`` package: NDJSON export
of the recorded spans and full state reset (including the thread-local
context and request tracestate).
"""

from std.python import Python, PythonObject

from nova.observability.trace.pyops import _py_len
from nova.observability.trace.store import _trace_store
from nova.observability.trace.context import _clear_context, _set_tracestate


def trace_export_ndjson() raises -> String:
    """Serialize all recorded spans as NDJSON — one JSON object per line.

    Each line carries ``traceId``, ``spanId``, ``parentSpanId``, ``name``,
    ``startTimeUnixNano``, ``status``, ``attrs`` and ``durationMs``
    (``null`` for unclosed spans).  Suitable for the structured NDJSON
    logger or direct ingestion by a collector.
    """
    var store = _trace_store()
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
    var fmt = Python.evaluate(
        "lambda r, j, k: j.dumps(dict("
        "{a: b for a, b in zip(k, r) if a not in ('endNs', 'parentIdx', 'attrs')},"
        " attrs=dict(zip(r[8][::2], r[8][1::2])),"
        " durationMs=(None if r[5] == 0 else round((r[5] - r[4]) / 1e6, 3))),"
        " separators=(',', ':'))"
    )
    var out = String("")
    for i in range(n):
        var rec = store.__getitem__(Python.int(i))
        out += String(fmt(rec, json_mod, keys)) + "\n"
    return out^


def trace_reset() raises:
    """Clear all recorded spans, the current thread context and the
    current tracestate (for tests)."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_spans'))")(sys)
    if Int(py=Python.int(has_it)) == 1:
        Python.evaluate("lambda s: setattr(s, '_nova_trace_spans', [])")(sys)
    _clear_context()
    _set_tracestate(PythonObject(None))
