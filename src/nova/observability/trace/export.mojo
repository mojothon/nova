"""Trace export and reset.

Fourth layer of the ``nova.observability.trace`` package: NDJSON export
of the recorded spans and full state reset (including the thread-local
context and request tracestate).
"""

from std.python import Python, PythonObject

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
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(store)))
    var json_mod = Python.import_module("json")
    var fmt = Python.evaluate(
        "lambda r, j: j.dumps(dict("
        "{k: v for k, v in r.items() if k not in ('endNs', 'parentIdx')},"
        " durationMs=(None if r['endNs'] == 0 else round((r['endNs'] - r['startTimeUnixNano']) / 1e6, 3))),"
        " separators=(',', ':'))"
    )
    var out = String("")
    for i in range(n):
        var rec = Python.evaluate("lambda l, i: l[i]")(store, Python.int(i))
        out += String(fmt(rec, json_mod)) + "\n"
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
