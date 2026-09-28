"""Python ops for the trace chain, as method calls rather than compiles.

``Python.evaluate("lambda o: len(o)")`` does two things: it **compiles**
the lambda and then calls it. The compile is the expensive half by a
wide margin — measured on this tree:

    method call (``obj.__len__()``)   0.05 µs
    compiled lambda (``evaluate``)   10.15 µs     ← ~200× the cost

So an ``evaluate`` is not "a hop into Python"; it is "a trip to the
compiler with a hop into Python on the end". Every op here is therefore
spelled as a method call on an object we already hold, which is what
``obj.append(x)`` has always been — no cache needed, and nothing to
initialise (Mojo has no global variables to cache one in anyway).

Two things the numbers do *not* say, and they cut in opposite
directions:

- The hotpath gate counts ``Python.evaluate`` literally, so rewriting
  these drops that file's count to zero. That is a real improvement in
  what a request pays, but the gate cannot see the method calls that
  replaced them — it is a proxy, and here it happens to move the right
  way.
- A method call still crosses into CPython. This does not make the trace
  chain `python_free`, and no amount of it will: the span store is a
  Python list and the context rides on ``threading.local()``.

Nothing here is trace-specific — these are the generic dict/list ops the
span store and the context are built out of.
"""

from std.python import Python, PythonObject


def _py_len(obj: PythonObject) raises -> Int:
    """``len(obj)``."""
    return Int(py=Python.int(obj.__len__()))


def _py_get_int(obj: PythonObject, key: String, default: Int = -1) raises -> Int:
    """``obj.get(key, default)`` as an ``Int``."""
    return Int(py=Python.int(obj.get(PythonObject(key), Python.int(default))))


def _py_get_str(obj: PythonObject, key: String) raises -> String:
    """``obj[key]`` as a ``String`` — the key is expected to exist."""
    return String(obj.__getitem__(PythonObject(key)))


def _py_setattr(obj: PythonObject, name: String, value: PythonObject) raises:
    """``obj.name = value`` — for the thread-local, which has no dict."""
    var b = Python.import_module("builtins")
    _ = b.setattr(obj, PythonObject(name), value)


def _py_getattr_or_none(obj: PythonObject, name: String) raises -> PythonObject:
    """``getattr(obj, name, None)`` — the thread-local reads this way."""
    var b = Python.import_module("builtins")
    return b.getattr(obj, PythonObject(name), PythonObject(None))


def _py_contains(d: PythonObject, key: String) raises -> Bool:
    """``key in d``."""
    return Int(py=Python.int(d.__contains__(PythonObject(key)))) != 0


def _py_int(obj: PythonObject, base: Int = 10) raises -> Int:
    """``int(obj, base)`` — for parsing the W3C flags field."""
    var b = Python.import_module("builtins")
    return Int(py=Python.int(b.int(obj, Python.int(base))))


def _py_tuple(items: PythonObject) raises -> PythonObject:
    """A tuple from a Python list — one call, no per-element round-trip.

    The thread-local span context is written and read on every span
    start and end, so it rides as a ``(traceId, spanId, idx)`` tuple:
    building it costs one call here, and reading it is ``obj[i]``
    instead of a string-keyed hash lookup.
    """
    var b = Python.import_module("builtins")
    return b.tuple(items)


def _py_str_at(obj: PythonObject, i: Int) raises -> String:
    """``obj[i]`` as a Mojo string — positional read, no key hashing."""
    return String(obj.__getitem__(Python.int(i)))


def _py_int_at(obj: PythonObject, i: Int) raises -> Int:
    """``obj[i]`` as an Int — positional read, no key hashing."""
    return Int(py=Python.int(obj.__getitem__(Python.int(i))))


def _build_dict(pairs: PythonObject) raises -> PythonObject:
    """Build a dict from a flat ``[k, v, k, v, ...]`` list.

    Setting keys one at a time costs a round-trip each and a span record
    has nine of them, so the pairs go over as a list and get zipped into
    a dict on the Python side: two slices, one zip, one dict, instead of
    nine calls. The ``builtins`` module is an attribute lookup here, not
    a compile.
    """
    var b = Python.import_module("builtins")
    var none = PythonObject(None)
    var two = Python.int(2)
    return b.dict(
        b.zip(
            pairs.__getitem__(b.slice(none, none, two)),
            pairs.__getitem__(b.slice(Python.int(1), none, two)),
        )
    )
