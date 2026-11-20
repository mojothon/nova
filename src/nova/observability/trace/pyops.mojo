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

Only ``_py_len`` is shared today (export, store and otlp all count a
Python list).  The other generic ops this module once carried are
single-caller: their only users define them locally beside their
callers (``nova.cli.dev`` and ``nova.mcp.oauth``) rather than import
across a module boundary, and the unused copies here were removed.
"""

from std.python import Python, PythonObject


def _py_len(obj: PythonObject) raises -> Int:
    """``len(obj)``."""
    return Int(py=Python.int(obj.__len__()))

