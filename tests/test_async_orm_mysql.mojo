# ── Nova AsyncEngine MySQL regression test ───────────────────────────
# Verifies the thread-pool mysql.connector async backend of
# ``AsyncEngine`` (URL scheme ``mysql://``): CRUD, raw SQL,
# transactions, DDL, and lifecycle.
#
# Dockerized runner: scripts/db_smoke.sh (step 3) points
# NOVA_TEST_MYSQL_URL at the MySQL 8 container.  When the driver or a
# server is unavailable the suite prints "SKIP:" and exits 0 so the
# runner counts a skip instead of a failure.

from std.collections import List
from std.python import Python, PythonObject

from nova.orm import (
    AsyncEngine,
    NovaModel,
)


# ── Test models (distinct namespaces avoid sync-smoke collisions) ────

struct MUser(NovaModel):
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
        return "amu_users"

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


struct MPost(NovaModel):
    var id: Int
    var title: String

    def __init__(out self):
        self.id = 0
        self.title = ""

    @staticmethod
    def table_name() -> String:
        return "amu_posts"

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


# ── URL probe ────────────────────────────────────────────────────────

def _probe_url() raises -> Optional[String]:
    """Return NOVA_TEST_MYSQL_URL, or None when unset."""
    var os = Python.import_module("os")
    var url_obj = Python.evaluate(
        "lambda os_mod: os_mod.environ.get('NOVA_TEST_MYSQL_URL', '')"
    )(os)
    var s = String(url_obj)
    if s == "":
        return None
    return s


# ── Tests ────────────────────────────────────────────────────────────

def test_crud_roundtrip(mut engine: AsyncEngine) raises:
    engine.async_drop_table[MUser]()
    engine.async_create_table[MUser]()

    var u = MUser()
    u.name = "Alice"
    u.email = "alice@example.com"
    u.role = "admin"
    var uid = engine.async_save[MUser](u)
    assert_true(uid >= 1, "save returns auto-increment id, got " + String(uid))

    var row = engine.async_find_by_id[MUser](uid)
    assert_true(not _py_is_none(row), "find_by_id returns a row")
    assert_true(String(_py_idx(row, 0)) == String(uid), "row id matches")
    assert_true(String(_py_idx(row, 1)) == "Alice", "name round-trips")
    assert_true(
        String(_py_idx(row, 2)) == "alice@example.com", "email round-trips"
    )

    var n = engine.async_count[MUser]()
    assert_true(n == 1, "count == 1 after one save, got " + String(n))

    var rows = engine.async_find_all[MUser]()
    assert_true(_py_len(rows) == 1, "find_all returns 1 row")

    var deleted = engine.async_delete_by_id[MUser](uid)
    assert_true(deleted == 1, "delete returns 1 affected, got " + String(deleted))
    var missing = engine.async_find_by_id[MUser](uid)
    assert_true(_py_is_none(missing), "deleted row is gone")

    var n2 = engine.async_count[MUser]()
    assert_true(n2 == 0, "count == 0 after delete, got " + String(n2))
    engine.async_drop_table[MUser]()


def test_raw_sql_rowcount(mut engine: AsyncEngine) raises:
    engine.async_drop_table[MUser]()
    engine.async_create_table[MUser]()

    # '?' placeholders become '%s' on the wire; exec reports rowcount.
    var params = Python.list()
    _ = params.append("Zoe")
    _ = params.append("zoe@example.com")
    _ = params.append("viewer")
    var st = engine.async_exec(
        "INSERT INTO amu_users (name, email, role) VALUES (?, ?, ?)",
        params,
    )
    assert_true(
        Int(py=Python.int(st)) == 1,
        "mysql exec returns rowcount 1, got " + String(st),
    )

    var val = engine.async_fetch_val("SELECT COUNT(*) FROM amu_users")
    assert_true(Int(py=Python.int(val)) == 1, "fetch_val returns count")
    engine.async_drop_table[MUser]()


def test_transaction(mut engine: AsyncEngine) raises:
    engine.async_drop_table[MUser]()
    engine.async_create_table[MUser]()

    # Successful multi-statement transaction commits atomically.
    var stmts = Python.list()
    var s1 = Python.list()
    _ = s1.append("INSERT INTO amu_users (name, email, role) VALUES (?, ?, ?)")
    _ = s1.append(_params("T1", "t1@example.com"))
    _ = stmts.append(s1)
    var s2 = Python.list()
    _ = s2.append("INSERT INTO amu_users (name, email, role) VALUES (?, ?, ?)")
    _ = s2.append(_params("T2", "t2@example.com"))
    _ = stmts.append(s2)
    var results = engine.async_transaction(stmts)
    assert_true(_py_len(results) == 2, "transaction returns per-statement statuses")
    var n = engine.async_count[MUser]()
    assert_true(n == 2, "both inserts committed, got " + String(n))

    # A failing statement rolls the whole unit back.
    var bad = Python.list()
    var b1 = Python.list()
    _ = b1.append("INSERT INTO amu_users (name, email, role) VALUES (?, ?, ?)")
    _ = b1.append(_params("T3", "t3@example.com"))
    _ = bad.append(b1)
    var b2 = Python.list()
    _ = b2.append("INSERT INTO amu_users (name, email, role) VALUES (?, ?, ?)")
    _ = b2.append(_params("T4", "t4@example.com"))
    _ = bad.append(b2)
    var b3 = Python.list()
    _ = b3.append("INSERT INTO non_existent_table (x) VALUES (?)")
    _ = b3.append(_params("boom", "boom@example.com"))
    _ = bad.append(b3)
    var raised = False
    try:
        _ = engine.async_transaction(bad)
    except:
        raised = True
    assert_true(raised, "transaction with failing statement raises")
    var n2 = engine.async_count[MUser]()
    assert_true(n2 == 2, "failed transaction rolled back (still 2), got " + String(n2))
    engine.async_drop_table[MUser]()


def test_lifecycle(mut engine: AsyncEngine) raises:
    engine.async_drop_table[MPost]()
    engine.async_create_table[MPost]()

    assert_true(engine.dialect() == "mysql", "dialect() == mysql")
    assert_true(
        engine.db_url().startswith("mysql://"),
        "db_url() round-trips the mysql URL",
    )
    assert_true(not engine.is_closed(), "engine open after connect")

    engine.async_drop_table[MPost]()

    engine.close()
    engine.close()
    assert_true(engine.is_closed(), "engine closed after close()")

    # Note: the compiler warns "try body doesn't raise an exception" here —
    # a false positive: the call does raise once the executor is gone. Keep
    # the try/except shape (same warning as test_async_orm.mojo).
    var raised = False
    try:
        _ = engine.async_count[MPost]()
    except:
        raised = True
    assert_true(raised, "operation on a closed engine raises")


def _params(name: String, email: String) raises -> PythonObject:
    var p = Python.list()
    _ = p.append(name)
    _ = p.append(email)
    _ = p.append("user")
    return p


def test_killed_connection_recovery(url: String) raises:
    """Kill the sole worker connection and recover on the next operation."""
    var victim = AsyncEngine.connect(url, min_size=1, max_size=1, timeout=15.0)
    var killer = AsyncEngine.connect(url, min_size=1, max_size=1, timeout=15.0)
    try:
        _ = victim.async_exec("DROP TABLE IF EXISTS amu_recovery")
        _ = victim.async_exec("CREATE TABLE amu_recovery (id INT PRIMARY KEY)")
        for mode in range(2):
            var old_id = Int(py=Python.int(
                victim.async_fetch_val("SELECT CONNECTION_ID()")
            ))
            _ = killer.async_exec("KILL CONNECTION " + String(old_id))
            var params = Python.list()
            _ = params.append(PythonObject(mode + 1))
            var raised = False
            try:
                if mode == 0:
                    _ = victim.async_exec(
                        "INSERT INTO amu_recovery (id) VALUES (?)", params
                    )
                else:
                    var statements = Python.list()
                    var statement = Python.list()
                    _ = statement.append("INSERT INTO amu_recovery (id) VALUES (?)")
                    _ = statement.append(params)
                    _ = statements.append(statement)
                    _ = victim.async_transaction(statements)
            except:
                raised = True
            assert_true(raised, "killed connection must raise without replay")
            var new_id = Int(py=Python.int(
                victim.async_fetch_val("SELECT CONNECTION_ID()")
            ))
            assert_true(new_id != old_id, "next operation must reconnect")
            assert_true(
                Int(py=Python.int(victim.async_fetch_val(
                    "SELECT COUNT(*) FROM amu_recovery"
                ))) == mode,
                "failed write or transaction must not be replayed",
            )
            _ = victim.async_exec(
                "INSERT INTO amu_recovery (id) VALUES (?)", params
            )
            assert_true(
                Int(py=Python.int(victim.async_fetch_val(
                    "SELECT COUNT(*) FROM amu_recovery"
                ))) == mode + 1,
                "recovered connection accepts a new write",
            )
        _ = victim.async_exec("DROP TABLE amu_recovery")
    except:
        victim.close()
        killer.close()
        raise
    victim.close()
    killer.close()


# ── main ────────────────────────────────────────────────────────────

def main() raises:
    print("=== Nova AsyncEngine Tests (mysql thread-pool backend) ===")
    var url = _probe_url()
    if not url:
        print("SKIP: NOVA_TEST_MYSQL_URL not set (docker MySQL smoke only)")
        return

    var engine: Optional[AsyncEngine]
    try:
        engine = AsyncEngine.connect(
            url.value(), min_size=1, max_size=2, timeout=15.0
        )
    except e:
        print("SKIP: mysql.connector or MySQL unavailable — " + String(e))
        return

    var tests = List[String]()
    tests.append("test_killed_connection_recovery")
    tests.append("test_crud_roundtrip")
    tests.append("test_raw_sql_rowcount")
    tests.append("test_transaction")
    tests.append("test_lifecycle")

    var passed = 0
    var total = len(tests)
    var eng = engine.take()
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_killed_connection_recovery":
                test_killed_connection_recovery(url.value())
            elif name == "test_crud_roundtrip":
                test_crud_roundtrip(eng)
            elif name == "test_raw_sql_rowcount":
                test_raw_sql_rowcount(eng)
            elif name == "test_transaction":
                test_transaction(eng)
            elif name == "test_lifecycle":
                test_lifecycle(eng)
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    eng.close()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
