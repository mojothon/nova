"""Trace shared state — Python-backed span store and thread-local.

Lowest layer of the ``nova.observability.trace`` package: every other
sub-module (``context`` / ``span`` / ``export``) and the
``TraceMiddleware`` facade build on these helpers.  Holding them here
keeps the package's dependency graph one-directional (store → context →
span → export → facade) so no import cycle is possible.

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
from nova.observability.trace.pyops import _build_dict


def _trace_store() raises -> PythonObject:
    """The list of recorded span dicts in ``sys._nova_trace_spans``."""
    var sys = Python.import_module("sys")
    # One setdefault replaces "does it exist? make it. now read it back",
    # which used to be three compiled lambdas on every single call.
    return sys.__getattr__("__dict__").setdefault(
        PythonObject("_nova_trace_spans"), Python.list()
    )


def _trace_tls() raises -> PythonObject:
    """Per-thread current-span context (``threading.local``).

    Holding the current ``{traceId, spanId, idx}`` in thread-local
    storage keeps nested spans correct even when Flare dispatches
    requests from different threads (and across worker processes the
    store is shared but each thread keeps its own in-flight context).
    """
    var sys = Python.import_module("sys")
    var threading = Python.import_module("threading")
    return sys.__getattr__("__dict__").setdefault(
        PythonObject("_nova_trace_tls"), threading.local()
    )


def _set_dict(entry: PythonObject, key: String, value: PythonObject) raises:
    """``entry[key] = value``.

    ``PythonObject.__setitem__`` will not take these arguments (its first
    parameter is not named ``key``, and neither positional nor keyword
    spelling matches), so this goes through ``dict.update`` instead —
    one method call, same result.
    """
    var pairs = Python.list()
    _ = pairs.append(PythonObject(key))
    _ = pairs.append(value)
    _ = entry.update(_build_dict(pairs))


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
    return random_hex(byte_len)
