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
from nova.orm.sqlite_ffi import SQLiteFFIDriver, _parse_sqlite_url
from nova.orm.pyparams import params_from_python, params_to_python, rows_from_cursor, value_to_dbvalue
from nova.orm.rowvalue import DbValue, KIND_INT, KIND_TEXT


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


def _empty_params() raises -> List[DbValue]:
    return List[DbValue]()


def _params1(a: PythonObject) raises -> List[DbValue]:
    """One-element parameter list."""
    var out = List[DbValue]()
    _ = out.append(value_to_dbvalue(a))
    return out^


def _params2(a: PythonObject, b: PythonObject) raises -> List[DbValue]:
    """Two-element parameter list."""
    var out = List[DbValue]()
    _ = out.append(value_to_dbvalue(a))
    _ = out.append(value_to_dbvalue(b))
    return out^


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
            params_from_python(Python.evaluate("lambda: ('alice', 9.5)")()),
        )
        _assert_true(
            db.last_row_id() == 1, "last_row_id == 1 after first insert"
        )
        _assert_true(
            db.row_count() == 1, "row_count == 1 after insert"
        )

        var row = db.fetch_one("SELECT name, score FROM t WHERE id = ?", params_from_python(Python.evaluate("lambda: (1,)")()))
        _assert_true(
            row[0].as_text() == "alice", "row[0] == 'alice'"
        )
        _assert_true(
            row[1].as_float() == 9.5, "row[1] == 9.5"
        )

        var cur2 = db.execute(
            "UPDATE t SET score = ? WHERE id = ?",
            params_from_python(Python.evaluate("lambda: (10.0, 1)")()),
        )
        _assert_true(db.row_count() == 1, "update affected 1 row")
        var r2 = db.fetch_one("SELECT score FROM t", _empty_params())
        _assert_true(r2[0].as_float() == 10.0, "score updated")

        var cur3 = db.execute("DELETE FROM t", _empty_params())
        _assert_true(db.row_count() == 1, "delete affected 1 row")
        var none = db.fetch_one("SELECT * FROM t", _empty_params())
        _assert_true(
            len(none) == 0, "empty table fetch_one returns an empty Row"
        )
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
            params_from_python(Python.evaluate("lambda: (42, 3.14, 'h\u00e9llo \u4e2d\u6587', None, b'\\x01\\x02\\xff')")()),
        )
        var row = db.fetch_one("SELECT * FROM t", _empty_params())
        _assert_true(row[0].as_int() == 42, "INTEGER round-trip")
        _assert_true(row[1].as_float() == 3.14, "REAL round-trip")
        _assert_true(
            row[2].as_text() == "h\u00e9llo \u4e2d\u6587",
            "TEXT UTF-8 round-trip",
        )
        _assert_true(
            row[3].is_null(), "NULL maps to DbValue.null"
        )
        var b = row[4].as_text()
        _assert_true(
            b == "\u0001\u0002\ufffd",
            "BLOB bytes survive (0xFF lenient-decodes to U+FFFD)",
        )
        # None parameter binds as NULL
        var r2 = db.fetch_one(
            "SELECT n FROM t WHERE n IS ?",
            params_from_python(Python.evaluate("lambda: (None,)")()),
        )
        _assert_true(r2[0].is_null(), "None param binds NULL")
    finally:
        db.close()


def test_pyparams_conversions_direct() raises:
    """The two boundary conversions hold their shapes directly: the
    outbound sequence carries Python's own types, the inbound one
    classifies bool before int, and a cursor's ``description`` names
    the columns of every returned row."""
    # Outbound: null / int / float / text keep their kinds.
    var ps = List[DbValue]()
    ps.append(DbValue.null())
    ps.append(DbValue.integer(42))
    ps.append(DbValue.real(2.5))
    ps.append(DbValue.text("x"))
    var py = params_to_python(ps)
    _assert_true(Int(py=py.__len__()) == 4, "four parameters out")
    _assert_true(Bool(py=py[0] == PythonObject(None)), "null becomes None")
    _assert_true(Int(py=py[1]) == 42, "int stays an int")
    var ftype = Python.import_module("builtins").type(py[2]).__name__
    _assert_true(String(py=ftype) == "float", "float stays a float")
    _assert_true(String(py=py[3]) == "x", "text stays text")

    # Inbound: bool is classified before int (a bool IS an int in Python),
    # and it still lands as the integer 1/0 a column would hold.
    var back = params_from_python(
        Python.evaluate("lambda: (True, False, 7, 's')")()
    )
    _assert_true(len(back) == 4, "four parameters in")
    _assert_true(
        back[0].kind == KIND_INT and back[0].as_int() == 1,
        "True is the integer 1",
    )
    _assert_true(
        back[1].kind == KIND_INT and back[1].as_int() == 0,
        "False is the integer 0",
    )
    _assert_true(back[2].as_int() == 7, "int passes through")
    _assert_true(
        back[3].kind == KIND_TEXT and back[3].as_text() == "s",
        "text is classified last",
    )

    # A cursor: description names the columns, rows carry those names —
    # including a rename the query chose.
    var cursor = Python.evaluate(
        "lambda: type('C', (), {"
        "'description': (('total',), ('nm',)),"
        "'fetchall': lambda self: [(1, 'a'), (2, 'b')]})()"
    )()
    var rows = rows_from_cursor(cursor)
    _assert_true(len(rows) == 2, "two rows out of the cursor")
    _assert_true(
        rows[0].get("total").as_int() == 1
        and rows[0].get("nm").as_text() == "a",
        "the rename reports the new name",
    )
    _assert_true(
        rows[1].get("total").as_int() == 2 and rows[1].get("nm").as_text() == "b",
        "row two maps by position",
    )
    print("[PASS] pyparams_conversions_direct")


def test_executemany() raises:
    """Batched insert with a single prepare."""
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER, y TEXT)", _empty_params())
        var seq = List[List[DbValue]]()
        for i in range(100):
            var row = List[DbValue]()
            _ = row.append(DbValue.integer(Int64(i)))
            _ = row.append(DbValue.text("row-" + String(i)))
            _ = seq.append(row^)
        var cur = db.executemany("INSERT INTO t VALUES (?, ?)", seq)
        _assert_true(db.row_count() == 100, "executemany inserted 100 rows")
        var cnt = db.fetch_one("SELECT COUNT(*) FROM t", _empty_params())
        _assert_true(cnt[0].as_int() == 100, "COUNT(*) == 100")
        var rows = db.fetch_all("SELECT x, y FROM t WHERE x >= 90 ORDER BY x", _empty_params())
        _assert_true(len(rows) == 10, "fetch_all returns 10 rows")
        ref first = rows[0]
        _assert_true(first[0].as_int() == 90, "row 0 x == 90")
        _assert_true(
            first[1].as_text() == "row-90", "row 0 y == row-90"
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
        _assert_true(cnt[0].as_int() == 0, "rollback discards insert")

        db.begin()
        _ = db.execute("INSERT INTO t VALUES (2)", _empty_params())
        db.commit()
        var cnt2 = db.fetch_one("SELECT COUNT(*) FROM t", _empty_params())
        _assert_true(cnt2[0].as_int() == 1, "commit persists insert")
    finally:
        db.close()


def test_url_parsing_and_open_errors() raises:
    """SQLite URL forms map to filenames; broken opens name the rule."""
    _assert_true(_parse_sqlite_url("sqlite:///app.db") == "app.db", "three-slash path")
    _assert_true(_parse_sqlite_url("sqlite:///:memory:") == ":memory:", "memory form")
    _assert_true(_parse_sqlite_url("sqlite://x.db") == "x.db", "two-slash path")

    var err_open = ""
    try:
        var _ = SQLiteFFIDriver.connect("sqlite:///no_such_dir_xyz/app.db")
    except e:
        err_open = String(e)
    _assert_true(
        err_open.find("sqlite_ffi: open failed: ") != -1,
        "a failed open names the rule: " + err_open,
    )

    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    db.close()
    var err_closed = ""
    try:
        _ = db.execute("SELECT 1", _empty_params())
    except e:
        err_closed = String(e)
    _assert_true(
        err_closed.find("sqlite_ffi: connection is closed") != -1,
        "a closed connection says so: " + err_closed,
    )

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

        var prep_err = ""
        try:
            _ = db.execute("NOT SQL AT ALL", _empty_params())
        except e:
            prep_err = String(e)
        _assert_true(
            prep_err.find("sqlite_ffi: prepare failed: ") != -1,
            "the prepare rejection names its rule: " + prep_err,
        )
    finally:
        db.close()


def test_perf_probe() raises:
    """FFI vs Python-sqlite3 throughput probe (informational)."""
    var time_mod = Python.import_module("time")
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE t(x INTEGER, y TEXT)", _empty_params())
        var seq = List[List[DbValue]]()
        var t_prep0 = Float64(py=Python.evaluate("lambda m: m.time()")(time_mod))
        for i in range(10_000):
            var row = List[DbValue]()
            _ = row.append(DbValue.integer(Int64(i)))
            _ = row.append(DbValue.text("name-" + String(i)))
            _ = seq.append(row^)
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
        len(rows) == 1 and rows[0][0].as_int() == 7,
        "copy shares the connection: write via one copy, read via the other",
    )

    _ = b.execute("BEGIN", _empty_params())
    _ = a.execute("INSERT INTO t VALUES (?)", _params1(PythonObject(9)))
    _ = a.execute("ROLLBACK", _empty_params())
    var after = b.fetch_all("SELECT x FROM t", _empty_params())
    _assert_true(
        len(after) == 1,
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
            r1[0].as_int() == 1 and r1[1].as_text() == "a",
            "cached statement returns row 1 on reuse",
        )
        _assert_true(
            r2[0].as_int() == 2 and r2[1].as_text() == "b",
            "cached statement returns row 2 on reuse",
        )
        _assert_true(
            r3[0].as_int() == 3 and r3[1].as_text() == "c",
            "cached statement returns row 3 on reuse",
        )
        _assert_true(
            len(miss) == 0, "cached statement returns None when nothing matches"
        )

        var all_rows = db.fetch_all("SELECT x FROM t ORDER BY x", _empty_params())
        _assert_true(
            len(all_rows) == 3, "reused SELECT keeps returning every row"
        )

        # 超过缓存上限后，最早那条被淘汰，重新 prepare 仍然可用
        for i in range(70):
            _ = db.execute("SELECT " + String(i), _empty_params())
        var oldest = db.fetch_one("SELECT 0", _empty_params())
        var newest = db.fetch_one("SELECT 69", _empty_params())
        _assert_true(
            oldest[0].as_int() == 0 and newest[0].as_int() == 69,
            "cache eviction re-prepares correctly (70 distinct statements)",
        )
    finally:
        db.close()




def test_cache_cap_held() raises:
    """The statement cache NEVER grows past ``STMT_CACHE_CAP``.

    The eviction guard fires at ``len >= 64``; a ``> 64`` flip lets
    the cache reach 65 and keeps growing — a memory leak with no
    behavioural symptom (re-prepare works either way), so the count
    itself is the contract.  70 distinct statements then cap at 64.
    """
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE c(x INTEGER)", _empty_params())
        for i in range(70):
            _ = db.execute("SELECT " + String(i) + " FROM c", _empty_params())
        _assert_true(
            db.cache_len() == 64,
            "cache capped at 64 after 70 distinct, got " + String(db.cache_len()),
        )
    finally:
        db.close()



def test_executemany_steps_rows() raises:
    """``executemany`` steps past ROW results, not just DONE.

    The step loop must treat ``_ROW`` as progress and continue — a
    ``rc == _ROW``→``rc != _ROW`` flip routes every row to
    ``_check_rc`` and a SELECT-with-rows executemany raises. The
    INSERT-only tests never step a ROW, so the flip stayed green.
    """
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    try:
        _ = db.execute("CREATE TABLE r(x INTEGER)", _empty_params())
        _ = db.execute("INSERT INTO r VALUES (1)", _empty_params())
        var seq = List[List[DbValue]]()
        var row = List[DbValue]()
        _ = row.append(DbValue.integer(Int64(1)))
        _ = seq.append(row^)
        # The kill: a SELECT WITH ROWS yields _ROW steps.  DELETE and
        # empty SELECTs go straight to _DONE, so only a real row
        # reaches the ``rc == _ROW`` arm — the flip raises there.
        var seq2 = List[List[DbValue]]()
        var row2 = List[DbValue]()
        _ = row2.append(DbValue.integer(Int64(1)))
        _ = seq2.append(row2^)
        _ = db.executemany("SELECT x FROM r WHERE x = ?", seq2)
    finally:
        db.close()



def test_boundary_edges() raises:
    """Exactly-at-the-edge inputs for FFI strings and URL mapping.

    The in-memory URL maps to exactly ``:memory:``, a real SQLite
    error keeps its server text rather than a placeholder or the
    empty string, and column names come back from the driver.
    """
    # -- the in-memory URL maps to exactly ':memory:' (180) --
    _assert_true(
        _parse_sqlite_url("sqlite:///:memory:") == ":memory:",
        "in-memory URL maps to :memory:",
    )

    # -- a real SQLite error keeps its server text (148/151) --
    var db = SQLiteFFIDriver.connect("sqlite:///:memory:")
    var msg = ""
    try:
        _ = db.execute("SELECT * FROM no_such_table", _empty_params())
    except err_s1:
        msg = String(err_s1)
    _assert_true(
        msg.find("no such table") != -1,
        "error keeps server text: " + msg,
    )
    _assert_true(msg.byte_length() > 0, "error message is not empty")

    # -- column names come back from the driver (248/251) --
    _ = db.execute(
        "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)", _empty_params()
    )
    _ = db.execute(
        "INSERT INTO t(id, name) VALUES (1, 'ada')", _empty_params()
    )
    var row = db.fetch_one(
        "SELECT id, name FROM t LIMIT 1", _empty_params()
    )
    _assert_true(row.column_name(0) == "id", "first column name")
    _assert_true(row.column_name(1) == "name", "second column name")

def main() raises:
    test_url_parsing_and_open_errors()
    test_basic_crud()
    test_parameter_types()
    test_pyparams_conversions_direct()
    test_executemany()
    test_executemany_steps_rows()
    test_transactions()
    test_errors()
    test_shared_connection()
    test_statement_cache_reuse()
    test_cache_cap_held()
    test_perf_probe()
    test_boundary_edges()
    print("All sqlite_ffi tests done")
