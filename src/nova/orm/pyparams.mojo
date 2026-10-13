# ── DbValue ↔ Python, for the two places that still need it ───────────
#
# Two callers sit on the Python side of the driver boundary:
#
#   * MySQLDriver — there is no pure-Mojo MySQL client, so its rows
#     arrive as Python objects and its parameters leave as one.
#   * Engine's profiler — the DevTools ORM log is a Python list of
#     dicts, and it records the parameters of each statement.
#
# Both want the same two conversions, so they live here rather than
# being written twice.  Everything else in the ORM stays on the Mojo
# side of this file.

from std.collections import List
from std.python import Python, PythonObject

from nova.orm.rowvalue import (
    DbValue,
    Row,
    KIND_FLOAT,
    KIND_INT,
    KIND_NULL,
)


def params_to_python(params: List[DbValue]) raises -> PythonObject:
    """Build the Python parameter sequence a DB-API driver expects."""
    var out = Python.list()
    for i in range(len(params)):
        var v = params[i]
        if v.kind == KIND_NULL:
            _ = out.append(PythonObject(None))
        elif v.kind == KIND_INT:
            _ = out.append(PythonObject(Int(v.int_val)))
        elif v.kind == KIND_FLOAT:
            _ = out.append(Python.float(v.float_val))
        else:
            _ = out.append(PythonObject(v.text_val))
    return out


def params_from_python(seq: PythonObject) raises -> List[DbValue]:
    """Read a Python sequence of parameters as ``DbValue``.

    Used by ``Query``, which still assembles its WHERE parameters as a
    Python list.  They are classified here, at the driver boundary,
    instead of being handed to a driver as Python objects — which is
    what lets a SQLite or PostgreSQL query run without a Python object
    per cell.  The list itself is Query's business to clean up later.
    """
    var out = List[DbValue]()
    for i in range(Int(py=seq.__len__())):
        _ = out.append(value_to_dbvalue(seq[i]))
    return out^

def rows_from_cursor(cursor: PythonObject) raises -> List[Row]:
    """Turn a DB-API cursor into ``Row`` values.

    Column names come from ``cursor.description``, which is where a
    DB-API cursor reports them — so ``Row.get`` works on a MySQL row
    exactly as it does on a SQLite or PostgreSQL one, and a query that
    renames a column reports the new name.
    """
    var out = List[Row]()
    var names = List[String]()
    var desc = cursor.description
    if desc != PythonObject(None):
        var ncols = Int(py=desc.__len__())
        for c in range(ncols):
            _ = names.append(String(py=desc[c][0]))

    var rows = cursor.fetchall()
    for r in range(Int(py=rows.__len__())):
        var src = rows[r]
        var row = Row()
        for c in range(len(names)):
            _ = row.append(names[c], value_to_dbvalue(src[c]))
        _ = out.append(row^)
    return out^


def value_to_dbvalue(v: PythonObject) raises -> DbValue:
    """Classify one Python cell into a ``DbValue``.

    ``bool`` is tested before ``int``: in Python a bool *is* an int, so
    the other order would report every True/False as 1/0.  It reads back
    the same either way, but the kind is a fact about the column, and
    this keeps it.
    """
    var builtins = Python.import_module("builtins")
    if v == PythonObject(None):
        return DbValue.null()
    if Int(py=builtins.isinstance(v, builtins.bool)) == 1:
        return DbValue.integer(Int64(1 if Int(py=v) != 0 else 0))
    if Int(py=builtins.isinstance(v, builtins.int)) == 1:
        return DbValue.integer(Int64(Int(py=v)))
    if Int(py=builtins.isinstance(v, builtins.float)) == 1:
        return DbValue.real(Float64(py=v))
    if Int(py=builtins.isinstance(v, builtins.bytes)) == 1:
        # bytes are not text: decode leniently so the cell survives
        # rather than being dropped on the floor.
        return DbValue.blob(String(py=v.decode("utf-8", "replace")))
    return DbValue.text(String(py=v))
