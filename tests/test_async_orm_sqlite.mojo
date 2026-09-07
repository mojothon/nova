# ── Nova AsyncEngine SQLite regression test ──────────────────────────
# Verifies the thread-pool async backend of ``AsyncEngine`` (URL scheme
# ``sqlite:///``) end-to-end: CRUD, raw SQL, transactions, DDL, and
# lifecycle.  Unlike the PostgreSQL suite this runs with no external
# server — stdlib sqlite3 only — so it never SKIPs.
#
# Every test uses a distinct table and drops it when done; the backing
# file lives under /tmp and is removed on exit, leaving no residue.

from std.collections import List
from std.python import Python, PythonObject

from nova.orm import (
    AsyncEngine,
    NovaModel,
)


# ── Test models ──────────────────────────────────────────────────────

struct User(NovaModel):
    var id: Int
    var name: String
    var email: String
    var role: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""
        self.role = "user"

    @staticmethod
    def table_name() -> String:
        return "asql_users"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        _ = v.append(self.role)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        _ = v.append("role")
        return v

    @staticmethod
    def id_column() -> String:
        return "id"


struct Post(NovaModel):
    var id: Int
    var title: String

    def __init__(out self):
        self.id = 0
        self.title = ""

    @staticmethod
    def table_name() -> String:
        return "asql_posts"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.title)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("title")
        return v

    @staticmethod
    def id_column() -> String:
        return "id"


# ── Assertion helpers ────────────────────────────────────────────────

def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _py_len(obj: PythonObject) raises -> Int:
    return Int(py=Python.int(Python.evaluate("lambda o: len(o)")(obj)))


def _py_idx(obj: PythonObject, i: Int) raises -> PythonObject:
    return Python.evaluate("lambda o, i: o[i]")(obj, Python.int(i))


def _py_is_none(obj: PythonObject) raises -> Bool:
    return Int(py=Python.int(
        Python.evaluate("lambda o: int(o is None)")(obj)
    )) == 1


# ── Connectivity ─────────────────────────────────────────────────────

def _db_path() raises -> String:
    return "/tmp/nova_async_orm_sqlite.db"


def _fresh_engine() raises -> AsyncEngine:
    """Remove any stale backing file and open a fresh engine."""
    var os = Python.import_module("os")
    var path = _db_path()
    var exists = Int(py=Python.int(
        Python.evaluate("lambda os_mod, p: os_mod.path.exists(p)")
        (os, PythonObject(path))
    ))
    if exists == 1:
        _ = Python.evaluate(
            "lambda os_mod, p: os_mod.remove(p) or True"
        )(os, PythonObject(path))
    return AsyncEngine.connect(
        "sqlite:///" + path, min_size=1, max_size=2, timeout=10.0
    )


# ── Tests ────────────────────────────────────────────────────────────

def test_create_and_save(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    var u = User()
    u.name = "Alice"
    u.email = "alice@example.com"
    u.role = "admin"
    var uid = engine.async_save[User](u)
    assert_true(uid >= 1, "save returns auto-increment id, got " + String(uid))

    var row = engine.async_find_by_id[User](uid)
    assert_true(not _py_is_none(row), "find_by_id returns a row")
    assert_true(String(_py_idx(row, 0)) == String(uid), "row id matches")
    assert_true(String(_py_idx(row, 1)) == "Alice", "name round-trips")
    assert_true(String(_py_idx(row, 2)) == "alice@example.com", "email round-trips")

    var n = engine.async_count[User]()
    assert_true(n == 1, "count == 1 after one save, got " + String(n))

    var rows = engine.async_find_all[User]()
    assert_true(_py_len(rows) == 1, "find_all returns 1 row")
    engine.async_drop_table[User]()


def test_multi_save_and_delete(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    var names = Python.list()
    _ = names.append("Bob")
    _ = names.append("Carol")
    _ = names.append("Dave")
    var ids = Python.list()
    for i in range(3):
        var u = User()
        u.name = String(names[i])
        u.email = String(names[i]) + "@example.com"
        u.role = "user"
        var uid = engine.async_save[User](u)
        _ = ids.append(uid)

    var n = engine.async_count[User]()
    assert_true(n == 3, "count == 3, got " + String(n))

    var first_id = Int(py=Python.int(_py_idx(ids, 0)))
    var deleted = engine.async_delete_by_id[User](first_id)
    assert_true(deleted == 1, "delete returns 1 affected, got " + String(deleted))
    var missing = engine.async_find_by_id[User](first_id)
    assert_true(_py_is_none(missing), "deleted row is gone")

    var not_there = engine.async_delete_by_id[User](9999)
    assert_true(not_there == 0, "delete of absent id returns 0")

    var n2 = engine.async_count[User]()
    assert_true(n2 == 2, "count == 2 after delete, got " + String(n2))
    engine.async_drop_table[User]()


def test_create_all_two_models(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_drop_table[Post]()
    engine.async_create_all[User, Post]()

    var p = Post()
    p.title = "Hello Nova"
    var pid = engine.async_save[Post](p)
    assert_true(pid >= 1, "post saved with id " + String(pid))
    var rows = engine.async_find_all[Post]()
    assert_true(_py_len(rows) == 1, "one post row")
    assert_true(String(_py_idx(_py_idx(rows, 0), 1)) == "Hello Nova", "post title")

    engine.async_drop_table[User]()
    engine.async_drop_table[Post]()


def test_raw_sql(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    # SQLite keeps '?' placeholders as-is; exec reports the rowcount.
    var st = engine.async_exec(
        "INSERT INTO asql_users (name, email, role) VALUES (?, ?, ?)",
        _mk_params(["Zoe", "zoe@example.com", "viewer"]),
    )
    assert_true(
        Int(py=Python.int(st)) == 1,
        "sqlite exec returns rowcount 1, got " + String(st),
    )

    var val = engine.async_fetch_val("SELECT COUNT(*) FROM asql_users")
    assert_true(Int(py=Python.int(val)) == 1, "fetch_val returns count")

    var one = engine.async_fetch_one(
        "SELECT name FROM asql_users WHERE email = ?",
        _mk_params(["zoe@example.com"]),
    )
    assert_true(not _py_is_none(one), "fetch_one returns a row")
    assert_true(String(_py_idx(one, 0)) == "Zoe", "param binding works")

    var all_rows = engine.async_fetch_all("SELECT name FROM asql_users")
    assert_true(_py_len(all_rows) == 1, "fetch_all returns 1 row")
    engine.async_drop_table[User]()


def test_transaction(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    # Successful multi-statement transaction commits atomically.
    var stmts = Python.list()
    var s1 = Python.list()
    _ = s1.append("INSERT INTO asql_users (name, email, role) VALUES (?, ?, ?)")
    _ = s1.append(_mk_params(["T1", "t1@example.com", "user"]))
    _ = stmts.append(s1)
    var s2 = Python.list()
    _ = s2.append("INSERT INTO asql_users (name, email, role) VALUES (?, ?, ?)")
    _ = s2.append(_mk_params(["T2", "t2@example.com", "user"]))
    _ = stmts.append(s2)
    var results = engine.async_transaction(stmts)
    assert_true(_py_len(results) == 2, "transaction returns per-statement statuses")
    var n = engine.async_count[User]()
    assert_true(n == 2, "both inserts committed, got " + String(n))

    # A failing statement rolls back the whole transaction.
    var bad = Python.list()
    var b1 = Python.list()
    _ = b1.append("INSERT INTO asql_users (name, email, role) VALUES (?, ?, ?)")
    _ = b1.append(_mk_params(["T3", "t3@example.com", "user"]))
    _ = bad.append(b1)
    var b2 = Python.list()
    _ = b2.append("INSERT INTO asql_users (name, email, role) VALUES (?, ?, ?)")
    _ = b2.append(_mk_params(["T4", "t4@example.com", "user"]))
    _ = bad.append(b2)
    var b3 = Python.list()
    _ = b3.append("INSERT INTO non_existent_table (x) VALUES (?)")
    _ = b3.append(_mk_params([1]))
    _ = bad.append(b3)
    var raised = False
    try:
        _ = engine.async_transaction(bad)
    except:
        raised = True
    assert_true(raised, "transaction with failing statement raises")
    var n2 = engine.async_count[User]()
    assert_true(n2 == 2, "failed transaction rolled back (still 2), got " + String(n2))
    engine.async_drop_table[User]()


def test_lifecycle_and_introspection(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    assert_true(engine.dialect() == "sqlite", "dialect() == sqlite")
    assert_true(
        engine.db_url().startswith("sqlite:///"),
        "db_url() round-trips the sqlite URL",
    )
    assert_true(not engine.is_closed(), "engine open after connect")

    # Close is idempotent and never raises.
    engine.close()
    engine.close()
    assert_true(engine.is_closed(), "engine closed after close()")

    # Using a closed engine raises (pool executor gone).
    # Note: the compiler warns "try body doesn't raise an exception" here —
    # a false positive: the async_count call does raise at runtime once the
    # backend executor is gone (verified by this very test). Keep the
    # try/except shape; test_async_orm.mojo documents the same warning.
    var raised = False
    try:
        _ = engine.async_count[User]()
    except:
        raised = True
    assert_true(raised, "operation on a closed engine raises")


def _mk_params(values: PythonObject) raises -> PythonObject:
    """Build a Python list of params (identity wrapper)."""
    return values


# ── main ────────────────────────────────────────────────────────────

def main() raises:
    print("=== Nova AsyncEngine Tests (sqlite thread-pool backend) ===")

    var engine = _fresh_engine()

    var tests = List[String]()
    tests.append("test_create_and_save")
    tests.append("test_multi_save_and_delete")
    tests.append("test_create_all_two_models")
    tests.append("test_raw_sql")
    tests.append("test_transaction")
    tests.append("test_lifecycle_and_introspection")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_create_and_save":
                test_create_and_save(engine)
            elif name == "test_multi_save_and_delete":
                test_multi_save_and_delete(engine)
            elif name == "test_create_all_two_models":
                test_create_all_two_models(engine)
            elif name == "test_raw_sql":
                test_raw_sql(engine)
            elif name == "test_transaction":
                test_transaction(engine)
            elif name == "test_lifecycle_and_introspection":
                test_lifecycle_and_introspection(engine)
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    try:
        engine.close()
    except:
        pass

    # Remove the backing file, leaving no residue.
    var os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda os_mod, p: os_mod.remove(p) if os_mod.path.exists(p) else None"
    )(os, PythonObject(_db_path()))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
