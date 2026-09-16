"""Shared config storage for middleware instances.

Mojo 1.0b2 does not support closures, so middleware structs store
their configuration in ``sys._nova_mw_configs`` (a Python dict keyed
by a unique middleware id). The corresponding middleware function
reads the config from this dict at request time.

Each middleware struct generates a unique key (e.g. ``"cors_0"``,
``"logger_1"``) via a monotonic counter stored in
``sys._nova_mw_counter``.

**The key travels with the handler, never in its own ``sys`` slot.** Store
it under ``install()`` and hand it to ``MiddlewareHandler``::

    return MiddlewareHandler(_my_fn, key)

then read it back from the pipeline, which knows which middleware is running::

    var config = _mw_config_get(pipeline.current_config_key())

Writing the key into a per-type slot (``sys._nova_mw_my_key = key``) is
what broke before: a second instance of the same middleware overwrote the
first, so the last install decided the behaviour of every earlier one —
process-wide, with no error and no test that could see it from inside one
app. ``current_config_key()`` must be read on the way *in*, before calling
``pipeline.next()``; the pipeline tracks a cursor, not a call stack.
"""

from std.python import Python, PythonObject


def _next_id() raises -> Int:
    """Return the next monotonic middleware instance id."""
    var sys_mod = Python.import_module("sys")
    try:
        var c_py = sys_mod._nova_mw_counter  # Python int
        var next_val = Python.evaluate("lambda x: x + 1")(c_py)
        sys_mod._nova_mw_counter = next_val
        return Int(py=Python.int(c_py))
    except:
        sys_mod._nova_mw_counter = Python.int(0)
        return 0


def _mw_config_store(key: String, config: PythonObject) raises:
    """Store *config* Python dict under *key* in ``sys._nova_mw_configs``."""
    var sys_mod = Python.import_module("sys")
    try:
        _ = sys_mod._nova_mw_configs
    except:
        sys_mod._nova_mw_configs = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        sys_mod._nova_mw_configs, PythonObject(key), config
    )


def _py_bool_val(v: Bool) raises -> PythonObject:
    """Convert Mojo Bool → Python bool via evaluate."""
    return Python.evaluate("lambda v: True if v else False")(Python.int(v))


def _py_bool_from_obj(v: PythonObject) raises -> Bool:
    """Convert Python bool object → Mojo Bool."""
    return Int(py=Python.int(Python.evaluate("int")(v))) != 0


def _mw_config_get(key: String) raises -> PythonObject:
    """Retrieve the Python dict stored under *key*.

    Returns an empty dict when the key is absent (safe for
    un-installed middlewares).
    """
    var sys_mod = Python.import_module("sys")
    try:
        return sys_mod._nova_mw_configs.get(key, Python.dict())
    except:
        return Python.dict()
