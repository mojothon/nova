"""Thin shared wrappers over the CPython C API.

Why this file exists — ``PyDict_Contains`` **does not type-check**: hand it
anything that is not a dict and it reads those bytes *as* a dict and
segfaults (CPython 3.14, measured: ``_Py_dict_lookup`` →
``dictkeys_get_index``). Five modules had grown their own copy of that one
call, each quietly trusting its own callers to have checked first. One of
them was wrong, and a malformed frame took the whole process down.

Why it is not in ``nova.core`` — core is kept free of Python interop **so
that anything can depend on it without an import cycle**. This module
depends on nothing but ``std.ffi`` and ``std.python``, so any business
module can depend on it for the same reason, and nothing here reaches back
into nova.

⚠️ A wrapper nobody can misuse is the entire point of this file. Anything
added here that can be handed the wrong type must check the type itself.
"""

from std.ffi import external_call
from std.python import PythonObject


def py_dict_contains(d: PythonObject, key: String) raises -> Bool:
    """``key in d`` — in one C call, and safe to hand a non-dict.

    ⚠️ **``PyDict_Contains`` does not type-check.** Given anything that is
    not a dict, it reads those bytes *as* a dict and **segfaults** (CPython
    3.14, measured: ``_Py_dict_lookup`` → ``dictkeys_get_index``) instead
    of returning the ``-1`` its name suggests. The Python-level ``get``
    this replaced would merely have raised a catchable ``AttributeError``.

    So dict-ness is established first with ``PyDict_Size``, which *does*
    check and reports a wrong type as ``-1``. That costs 1.5 ns and makes
    the ``builtins.dict`` type object unnecessary (an ``import_module`` at
    397 ns plus an attribute lookup at 101 ns).

    Args:
        d: Candidate Python dict.
        key: The key to look for.

    Returns:
        True when *d* is a dict and *key* is present in it. A non-dict
        answers False — "no such key" — which is exactly what an
        ``isinstance`` guard at the call site used to produce.
    """
    if external_call["PyDict_Size", Int64](d) < 0:
        # PyDict_Size leaves an error flag on a wrong type. Drop it, or the
        # caller's next Python-level call trips over an exception that
        # belongs to this probe.
        _ = external_call["PyErr_Clear", NoneType]()
        return False
    return external_call["PyDict_Contains", Int32](d, PythonObject(key)) != 0
