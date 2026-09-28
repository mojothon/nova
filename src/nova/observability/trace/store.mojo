"""Trace shared state — Python-backed span store and thread-local.

Lowest layer of the ``nova.observability.trace`` package: every other
sub-module (``context`` / ``span`` / ``export``) and the
``TraceMiddleware`` facade build on these helpers.  Holding them here
keeps the package's dependency graph one-directional (store → context →
span → export → facade) so no import cycle is possible.
"""

from std.python import Python, PythonObject

from nova.core.clock import wall_clock_ns
from nova.core.rand import random_hex


def _trace_store() raises -> PythonObject:
    """The list of recorded span dicts in ``sys._nova_trace_spans``."""
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_spans'))")(sys)
    if Int(py=Python.int(has_it)) == 0:
        Python.evaluate("lambda s: setattr(s, '_nova_trace_spans', [])")(sys)
    return Python.evaluate("lambda s: s._nova_trace_spans")(sys)


def _trace_tls() raises -> PythonObject:
    """Per-thread current-span context (``threading.local``).

    Holding the current ``{traceId, spanId}`` in thread-local storage
    keeps nested spans correct even when Flare dispatches requests from
    different threads (and across worker processes the store is shared
    but each thread keeps its own in-flight context).
    """
    var sys = Python.import_module("sys")
    var has_it = Python.evaluate("lambda s: int(hasattr(s, '_nova_trace_tls'))")(sys)
    if Int(py=Python.int(has_it)) == 0:
        var threading = Python.import_module("threading")
        Python.evaluate("lambda s, t: setattr(s, '_nova_trace_tls', t.local())")(
            sys, threading
        )
    return Python.evaluate("lambda s: s._nova_trace_tls")(sys)


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value`` (Mojo 1.0b2 needs the explicit lambda)."""
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        entry, PythonObject(key), value
    )





def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    var _is_none = Python.evaluate("lambda o: int(o is None)")
    return Int(py=Python.int(_is_none(obj))) != 0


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
    return random_hex(byte_len)
