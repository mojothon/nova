"""One hop per Python op, shared by the trace chain.

Each helper here is the *only* ``Python.evaluate`` for its operation, so
a call site that needs ``len(store)`` costs a call, not a fresh lambda
compiled on the spot. Two things follow, and they are worth keeping
straight:

- The hotpath gate counts ``Python.evaluate`` **per file**. Collecting
  the ops here keeps that count honest: what a request pays is decided
  by how many of these it *calls*, not by how many files mention them.
- Compiling a lambda is not the same as calling one. These still cross
  into CPython every time they run — the gate's number went down, the
  crossings did not shrink by the same amount. The win that mattered was
  elsewhere: ``trace_span_end`` no longer walks the store.

Nothing here is trace-specific — they are the generic dict/list/attr ops
the span store and the context are built out of.
"""

from std.python import Python, PythonObject


def _py_len(obj: PythonObject) raises -> Int:
    """``len(obj)``."""
    return Int(py=Python.int(Python.evaluate("lambda o: len(o)")(obj)))


def _py_get_int(obj: PythonObject, key: String, default: Int = -1) raises -> Int:
    """``obj.get(key, default)`` as an ``Int``."""
    return Int(
        py=Python.int(
            Python.evaluate("lambda o, k, d: o.get(k, d)")(
                obj, PythonObject(key), Python.int(default)
            )
        )
    )


def _py_get_str(obj: PythonObject, key: String) raises -> String:
    """``obj[key]`` as a ``String`` — the key is expected to exist."""
    return String(Python.evaluate("lambda o, k: o[k]")(obj, PythonObject(key)))


def _build_dict(pairs: PythonObject) raises -> PythonObject:
    """Build a dict from a flat ``[k, v, k, v, ...]`` list, in one hop.

    Setting keys one at a time costs one round-trip each, and a span
    record has nine of them. Build the pairs in Mojo (``Python.list`` is
    an API call, not an ``evaluate``) and hand them over once.
    """
    return Python.evaluate("lambda items: dict(zip(items[::2], items[1::2]))")(pairs)
