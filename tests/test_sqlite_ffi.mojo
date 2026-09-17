# Pure-Mojo SQLite FFI driver test suite.
#
# NOTE: libsqlite3 symbols are resolved at link time, so this suite must
# run from the AOT binary:
#
#     pixi run mojo build -I src -I <flare-src> \
#         tests/test_sqlite_ffi.mojo -o /tmp/test_sqlite_ffi -Xlinker -lsqlite3
#     /tmp/test_sqlite_ffi
#
# (`mojo run` JIT cannot resolve external library symbols.)


from std.python import Python, PythonObject
from std.collections import List
from std.os import abort
from nova.orm.sqlite_ffi import SQLiteFFIDriver


# ── Helpers ──────────────────────────────────────────────────────────────


def _assert_true(cond: Bool, msg: String):
    if not cond:
        print("FAIL:", msg)
        abort()
    else:
        print("PASS:", msg)


def _py_len(o: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda o: len(o)")(o))


def _py_get(o: PythonObject, i: Int) raises -> PythonObject:
    return Python.evaluate("lambda o, i: o[i]")(o, PythonObject(i))


def _py_str(o: PythonObject) raises -> String:
    return String(Python.evaluate("lambda o: str(o)")(o))


def _py_int(o: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda o: int(o)")(o))


def _py_float(o: PythonObject) raises -> Float64:
    return Float64(py=Python.evaluate("lambda o: float(o)")(o))


def _empty_params() raises -> PythonObject:
    return Python.evaluate("lambda: ()")()


def _params1(a: PythonObject) raises -> PythonObject:
    """One-element parameter tuple."""
    return Python.evaluate("lambda a: (a,)")(a)


def _params2(a: PythonObject, b: PythonObject) raises -> PythonObject:
    """Two-element parameter tuple."""
    return Python.evaluate("lambda a, b: (a, b)")(a, b)


def _is_none(o: PythonObject) raises -> Bool:
    return Int(py=Python.evaluate("lambda o: int(o is None)")(o)) == 1



# ── Tests ────────────────────────────────────────────────────────────────


def test_basic_crud() raises:
    """Create / insert / select / update / delete round-trip."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT, score REAL)", _empty_params())
        var cur = db.execute(
            "INSERT INTO t (name, score) VALUES (?, ?)",
            Python.evaluate("lambda: ('alice', 9.5)")(),
        )
        _assert_true(
            db.last_row_id() == 1, "last_row_id == 1 after first insert"
        )
        _assert_true(
            db.row_count() == 1, "row_count == 1 after insert"
        )

        var row = db.fetch_one("SELECT name, score FROM t WHERE id = ?", Python.evaluate("lambda: (1,)")())
        _assert_true(
            _py_str(_py_get(row, 0)) == "alice", "row[0] == 'alice'"
        )
        _assert_true(
            _py_float(_py_get(row, 1)) == 9.5, "row[1] == 9.5"
        )

        var cur2 = db.execute(
            "UPDATE t SET score = ? WHERE id = ?",
            Python.evaluate("lambda: (10.0, 1)")(),
        )
        _assert_true(db.row_count() == 1, "update affected 1 row")
        var r2 = db.fetch_one("SELECT score FROM t", _empty_params())
        _assert_true(_py_float(_py_get(r2, 0)) == 10.0, "score updated")

        var cur3 = db.execute("DELETE FROM t", _empty_params())
        _assert_true(db.row_count() == 1, "delete affected 1 row")
        var none = db.fetch_one("SELECT * FROM t", _empty_params())
        var is_none = Int(py=Python.evaluate("lambda o: int(o is None)")(none))
        _assert_true(is_none == 1, "empty table fetch_one returns None")
    finally:
        db.close()


def test_parameter_types() raises:
    """Bind int / float / text / null / blob values and check type mapping."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute(
            "CREATE TABLE t(i INTEGER, f REAL, s TEXT, n TEXT, b BLOB)",
            _empty_params(),
        )
        var blob_bytes = Python.evaluate("lambda: b'\\x01\\x02\\xff'" )()
        _ = db.execute(
            "INSERT INTO t VALUES (?, ?, ?, ?, ?)",
            Python.evaluate("lambda: (42, 3.14, 'h\u00e9llo \u4e2d\u6587', None, b'\\x01\\x02\\xff')")(),
        )
        var row = db.fetch_one("SELECT * FROM t", _empty_params())
        _assert_true(_py_int(_py_get(row, 0)) == 42, "INTEGER round-trip")
        _assert_true(_py_float(_py_get(row, 1)) == 3.14, "REAL round-trip")
        _assert_true(
            _py_str(_py_get(row, 2)) == "h\u00e9llo \u4e2d\u6587",
            "TEXT UTF-8 round-trip",
        )
        _assert_true(
            _py_str(_py_get(row, 3)) == "None", "NULL maps to None"
        )
        var b = _py_get(row, 4)
        _assert_true(
            _py_str(_py_get(b, 0)) == "1" if _py_len(b) > 0 else False,
            "BLOB first byte == 0x01",
        )
        # None parameter binds as NULL
        var r2 = db.fetch_one(
            "SELECT n FROM t WHERE n IS ?",
            Python.evaluate("lambda: (None,)")(),
        )
        _assert_true(_py_str(_py_get(r2, 0)) == "None", "None param binds NULL")
    finally:
        db.close()


def test_executemany() raises:
    """Batched insert with a single prepare."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER, y TEXT)", _empty_params())
        var seq = Python.evaluate("lambda: []")()
        var _append = Python.evaluate("lambda l, v: l.append(v)")
        var _mk = Python.evaluate("lambda i, n: (i, n)")
        for i in range(100):
            _ = _append(seq, _mk(PythonObject(i), PythonObject("row-" + String(i))))
        var cur = db.executemany("INSERT INTO t VALUES (?, ?)", seq)
        _assert_true(db.row_count() == 100, "executemany inserted 100 rows")
        var cnt = db.fetch_one("SELECT COUNT(*) FROM t", _empty_params())
        _assert_true(_py_int(_py_get(cnt, 0)) == 100, "COUNT(*) == 100")
        var rows = db.fetch_all("SELECT x, y FROM t WHERE x >= 90 ORDER BY x", _empty_params())
        _assert_true(_py_len(rows) == 10, "fetch_all returns 10 rows")
        var first = _py_get(rows, 0)
        _assert_true(_py_int(_py_get(first, 0)) == 90, "row 0 x == 90")
        _assert_true(
            _py_str(_py_get(first, 1)) == "row-90", "row 0 y == row-90"
        )
    finally:
        db.close()


def test_transactions() raises:
    """BEGIN / COMMIT / ROLLBACK semantics."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER)", _empty_params())
        db.begin()
        _ = db.execute("INSERT INTO t VALUES (1)", _empty_params())
        db.rollback()
        var cnt = db.fetch_one("SELECT COUNT(*) FROM t", _empty_params())
        _assert_true(_py_int(_py_get(cnt, 0)) == 0, "rollback discards insert")

        db.begin()
        _ = db.execute("INSERT INTO t VALUES (2)", _empty_params())
        db.commit()
        var cnt2 = db.fetch_one("SELECT COUNT(*) FROM t", _empty_params())
        _assert_true(_py_int(_py_get(cnt2, 0)) == 1, "commit persists insert")
    finally:
        db.close()


def test_errors() raises:
    """Invalid SQL raises a descriptive Error."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        var raised = False
        try:
            _ = db.execute("SELECT * FROM no_such_table", _empty_params())
        except:
            raised = True
        _assert_true(raised, "missing table raises")

        var raised2 = False
        try:
            _ = db.execute("NOT SQL AT ALL", _empty_params())
        except:
            raised2 = True
        _assert_true(raised2, "garbage SQL raises")
    finally:
        db.close()


def test_perf_probe() raises:
    """FFI vs Python-sqlite3 throughput probe (informational)."""
    var time_mod = Python.import_module("time")
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER, y TEXT)", _empty_params())
        var seq = Python.evaluate("lambda: []")()
        var _append = Python.evaluate("lambda l, v: l.append(v)")
        var _mk = Python.evaluate("lambda i, n: (i, n)")
        var t_prep0 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))
        for i in range(10_000):
            _ = _append(seq, _mk(PythonObject(i), PythonObject("name-" + String(i))))
        var t_prep1 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))

        var t0 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))
        var cur = db.executemany("INSERT INTO t VALUES (?, ?)", seq)
        var t1 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))

        # Python baseline (same shape data, built natively in Python).
        var py = Python.import_module("sqlite3")
        var conn = Python.evaluate("lambda s: s.connect(':memory:')")(py)
        _ = Python.evaluate("lambda c: c.execute('CREATE TABLE t(x INTEGER, y TEXT)')")(conn)
        var seq2 = Python.evaluate(
            "lambda: [(i, 'name-%d' % i) for i in range(10000)]")()
        var t2 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))
        _ = Python.evaluate(
            "lambda c, s: c.executemany('INSERT INTO t VALUES (?, ?)', s)")(conn, seq2)
        var t3 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))

        var prep_ms = (t_prep1 - t_prep0) * 1000.0
        var ffi_ms = (t1 - t0) * 1000.0
        var py_ms = (t3 - t2) * 1000.0
        print("PERF: seq-build " + String(prep_ms) + " ms | FFI exec "
              + String(ffi_ms) + " ms | Python exec " + String(py_ms) + " ms")
    finally:
        db.close()


def test_shared_connection() raises:
    """Copies of a driver share one sqlite3* — one transaction, one close."""
    var a = SQLiteFFIDriver.connect("sqlite:///:memory:")
    var b = a.copy()
    _ = b.execute("CREATE TABLE t(x INTEGER)", _empty_params())
    _ = a.execute("INSERT INTO t VALUES (?)", _params1(PythonObject(7)))
    var rows = b.fetch_all("SELECT x FROM t", _empty_params())
    _assert_true(
        _py_len(rows) == 1 and _py_int(_py_get(_py_get(rows, 0), 0)) == 7,
        "copy shares the connection: write via one copy, read via the other",
    )

    _ = b.execute("BEGIN", _empty_params())
    _ = a.execute("INSERT INTO t VALUES (?)", _params1(PythonObject(9)))
    _ = a.execute("ROLLBACK", _empty_params())
    var after = b.fetch_all("SELECT x FROM t", _empty_params())
    _assert_true(
        _py_len(after) == 1,
        "BEGIN/ROLLBACK through either copy acts on the shared transaction",
    )

    b.close()
    var unusable = False
    try:
        _ = a.execute("SELECT 1", _empty_params())
    except:
        unusable = True
    _assert_true(
        unusable, "close() through a copy closes the shared handle (no double use)"
    )


def test_statement_cache_reuse() raises:
    """A cached statement rebinds cleanly — no stale bindings, no stale rows."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER, y TEXT)", _empty_params())
        var ins = "INSERT INTO t VALUES (?, ?)"
        _ = db.execute(ins, _params2(PythonObject(1), PythonObject("a")))
        _ = db.execute(ins, _params2(PythonObject(2), PythonObject("b")))
        _ = db.execute(ins, _params2(PythonObject(3), PythonObject("c")))

        var sel = "SELECT x, y FROM t WHERE x = ?"
        var r1 = db.fetch_one(sel, _params1(PythonObject(1)))
        var r2 = db.fetch_one(sel, _params1(PythonObject(2)))
        var r3 = db.fetch_one(sel, _params1(PythonObject(3)))
        var miss = db.fetch_one(sel, _params1(PythonObject(99)))
        _assert_true(
            _py_int(_py_get(r1, 0)) == 1 and _py_str(_py_get(r1, 1)) == "a",
            "cached statement returns row 1 on reuse",
        )
        _assert_true(
            _py_int(_py_get(r2, 0)) == 2 and _py_str(_py_get(r2, 1)) == "b",
            "cached statement returns row 2 on reuse",
        )
        _assert_true(
            _py_int(_py_get(r3, 0)) == 3 and _py_str(_py_get(r3, 1)) == "c",
            "cached statement returns row 3 on reuse",
        )
        _assert_true(
            _is_none(miss), "cached statement returns None when nothing matches"
        )

        var all_rows = db.fetch_all("SELECT x FROM t ORDER BY x", _empty_params())
        _assert_true(
            _py_len(all_rows) == 3, "reused SELECT keeps returning every row"
        )

        # 超过缓存上限后，最早那条被淘汰，重新 prepare 仍然可用
        for i in range(70):
            _ = db.execute("SELECT " + String(i), _empty_params())
        var oldest = db.fetch_one("SELECT 0", _empty_params())
        var newest = db.fetch_one("SELECT 69", _empty_params())
        _assert_true(
            _py_int(_py_get(oldest, 0)) == 0 and _py_int(_py_get(newest, 0)) == 69,
            "cache eviction re-prepares correctly (70 distinct statements)",
        )
    finally:
        db.close()


def main() raises:
    test_basic_crud()
    test_parameter_types()
    test_executemany()
    test_transactions()
    test_errors()
    test_shared_connection()
    test_statement_cache_reuse()
    test_perf_probe()
    print("All sqlite_ffi tests done")
