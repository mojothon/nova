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
from nova.orm.async_engine import _py_helpers
from nova.orm.sqlite import _db_path_from_url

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


def _py_call(ns: PythonObject, name: String) raises -> PythonObject:
    """Look up a worker helper by name from the injected namespace."""
    return Python.evaluate("lambda n, k: n[k]")(ns, PythonObject(name))


def _remove_db(path: String) raises:
    """Delete a SQLite database *and* its WAL/SHM sidecars.

    WAL mode leaves ``<db>-wal`` and ``<db>-shm`` behind; removing only
    the main file leaves a dangling WAL, and the next open of that path
    fails with "database is locked".
    """
    var os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda os_mod, p: [os_mod.remove(s) for s in (p, p + '-wal', p + '-shm')"
        " if os_mod.path.exists(s)]"
    )(os, PythonObject(path))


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

def test_pool_warms_min_size_connections() raises:
    """``min_size`` connections must exist once ``connect`` returns.

    SQLite and MySQL share this pool: one connection per executor worker
    thread, opened lazily into that thread.  Warming them one at a time
    lets ``ThreadPoolExecutor`` hand every warm-up task to the same idle
    thread, so a pool asked for ``min_size=3`` came back holding a
    single connection on a single thread — the pool then paid a fresh
    TCP + handshake (and, for MySQL, a ``SET SESSION sql_mode``) per
    connection on the first concurrent burst, which is exactly the cost
    ``min_size`` exists to pay up front.

    Driven through the real worker helpers against a real sqlite file —
    no fault injection, and no MySQL server needed for the MySQL half of
    the behaviour.
    """
    var ns = _py_helpers()
    var path = "/tmp/nova_async_orm_warm.db"
    _remove_db(path)

    var min_size = 3
    var st = _py_call(ns, "_new_sync")(
        PythonObject("sqlite"), PythonObject(path),
        Python.int(min_size), Python.int(min_size), Python.float(10.0),
    )
    try:
        var conns = st["conns"]
        assert_true(
            _py_len(conns) == min_size,
            "min_size connections are open when connect returns: "
            + String(_py_len(conns)) + " of " + String(min_size),
        )
        # Distinct connections, not one connection counted three times.
        var distinct = Python.evaluate("lambda l: len({id(c) for c in l})")(conns)
        assert_true(
            Int(py=Python.int(distinct)) == min_size,
            "and they are distinct connections: "
            + String(Int(py=Python.int(distinct))),
        )
        # A warmed connection is a usable one.
        var c0 = _py_idx(conns, 0)
        _ = c0.execute("CREATE TABLE IF NOT EXISTS warm (id INTEGER PRIMARY KEY)")
        _ = _py_call(ns, "_close_sync")(st, Python.float(10.0))
        assert_true(
            _py_len(st["conns"]) == 0,
            "close() closes every pooled connection",
        )
    except e:
        _ = _py_call(ns, "_close_sync")(st, Python.float(10.0))
        _remove_db(path)
        raise e
    _remove_db(path)


def test_pool_serialises_connection_opening() raises:
    """Opening a connection must not overlap with another opening.

    A SQLite connection is opened with ``PRAGMA journal_mode=WAL``, and
    switching journal mode wants the file to itself.  Two openings at
    the same moment race it and the loser fails with "database is
    locked" — the pool either loses a warm-up connection or, under a
    burst, loses a request.  Observed by counting how many openings are
    in flight at once (the fake sleeps, so an unprotected pool shows
    ``peak > 1`` deterministically).
    """
    var ns = _py_helpers()
    _ = Python.evaluate("lambda code, ns: exec(code, ns)")(
        PythonObject("""
import time

peak = [0, 0]      # [in flight now, highest seen]
original_open = _open_conn


class FakeConn:
    def close(self):
        pass


def slow_open(st):
    peak[0] += 1
    peak[1] = max(peak[1], peak[0])
    time.sleep(0.05)
    peak[0] -= 1
    c = FakeConn()
    with st['lock']:
        st['conns'].append(c)
    return c


_open_conn = slow_open
opened = None
try:
    st = _new_sync('sqlite', '/tmp/nova_async_orm_open.db', 3, 3, 10.0)
    opened = list(st['conns'])
    _close_sync(st, 10.0)
finally:
    _open_conn = original_open
assert len(opened) == 3, 'three connections opened, got %d' % len(opened)
assert peak[1] == 1, 'openings must not overlap, peak was %d' % peak[1]
"""),
        ns,
    )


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


def test_dead_connection_recovery() raises:
    """Exercise the real worker helpers with a server-free fault driver."""
    var ns = _py_helpers()
    _ = Python.evaluate("lambda code, ns: exec(code, ns)")(
        PythonObject("""
class Fault(Exception):
    def __init__(self, errno):
        self.errno = errno
        super().__init__(str(errno))

class Cursor:
    rowcount = 1
    def __init__(self, conn):
        self.conn = conn
    def execute(self, sql, params=()):
        self.conn.executions += 1
        if self.conn.executions == 2:
            self.conn.fail('second_execute')
        self.conn.fail('execute')
    def fetchone(self):
        self.conn.fail('fetch')
        return (7,)
    def fetchall(self):
        self.conn.fail('fetch')
        return [(7,)]
    def close(self):
        self.conn.cursor_closes += 1

class Connection:
    def __init__(self, stage=None, errno=2013, rollback_fails=False):
        self.stage = stage
        self.errno = errno
        self.rollback_fails = rollback_fails
        self.executions = self.commits = self.rollbacks = 0
        self.closes = self.cursor_closes = 0
    def fail(self, stage):
        if self.stage == stage:
            self.stage = None
            raise Fault(self.errno)
    def cursor(self):
        if self.commits:
            self.fail('second_cursor')
        self.fail('cursor')
        return Cursor(self)
    def commit(self):
        self.commits += 1
        self.fail('commit')
    def rollback(self):
        self.rollbacks += 1
        if self.rollback_fails:
            raise Fault(2013)
    def close(self):
        self.closes += 1

original_open = _open_conn
try:
    for operation in ('exec', 'fetch_all', 'fetch_one', 'fetch_val', 'save', 'txn'):
        for stage in ('cursor', 'execute', 'commit', 'fetch', 'second_cursor', 'second_execute'):
            if stage.startswith('second_') and operation != 'save':
                continue
            if stage == 'fetch' and operation in ('exec', 'txn'):
                continue
            dead = Connection(stage)
            healthy = Connection()
            opened = []
            def replacement(st):
                opened.append(healthy)
                with st['lock']:
                    st['conns'].append(healthy)
                return healthy
            _open_conn = replacement
            st = _new_sync('mysql', 'unused', 0, 1, 2)
            def install():
                st['local'].conn = dead
                st['conns'].append(dead)
            st['executor'].submit(install).result()
            def invoke():
                if operation == 'save':
                    return _run_save(st, 'INSERT x VALUES (?)', [1], 2)
                if operation == 'txn':
                    return _txn_sync(st, [('INSERT x VALUES (?)', [1])], 2)
                return _run_sync(st, operation, 'SELECT ?', [1], 2)
            try:
                try:
                    invoke()
                except Fault as error:
                    if error.errno != 2013:
                        raise AssertionError('original error changed')
                else:
                    raise AssertionError('fault must propagate')
                if dead.closes != 1 or st['conns'] or opened:
                    raise AssertionError('dead connection retained or operation replayed')
                if dead.executions > (2 if operation == 'save' else 1):
                    raise AssertionError('failed write replayed')
                invoke()
                if opened != [healthy] or st['conns'] != [healthy]:
                    raise AssertionError('next operation did not reconnect')
            finally:
                _close_sync(st, 2)
            if dead.closes != 1 or healthy.closes != 1:
                raise AssertionError('close tracking leaked')
    for rollback_fails in (False, True):
        st = _new_sync('mysql', 'unused', 0, 1, 2)
        conn = Connection('execute', errno=1064, rollback_fails=rollback_fails)
        def install():
            st['local'].conn = conn
            st['conns'].append(conn)
        st['executor'].submit(install).result()
        try:
            try:
                _run_sync(st, 'exec', 'BAD SQL', [], 2)
            except Fault as error:
                if error.errno != 1064:
                    raise AssertionError('rollback masked SQL error')
            else:
                raise AssertionError('SQL error must propagate')
            if rollback_fails:
                if st['conns'] or conn.closes != 1:
                    raise AssertionError('rollback failure retained dirty connection')
            else:
                if st['conns'] != [conn] or conn.closes:
                    raise AssertionError('healthy SQL-error connection evicted')
                _run_sync(st, 'exec', 'SELECT 1', [], 2)
        finally:
            _close_sync(st, 2)
finally:
    _open_conn = original_open
"""), ns,
    )


# ── main ────────────────────────────────────────────────────────────



def test_db_path_from_url() raises:
    """``sqlite:///`` URL to path conversion, all four shapes.

    Absolute URLs strip the ``sqlite:///`` prefix EXACTLY (an
    off-by-one leaves a stray slash); relative paths gain ``./``;
    ``:memory:`` stays untouched; a bare relative path is
    normalised too.  The strip is what points the engine at the
    intended file - drift here silently opens a different DB.
    """
    assert_true(_db_path_from_url("sqlite:////abs/x.db") == "/abs/x.db", "absolute strips exactly")
    assert_true(_db_path_from_url("sqlite:///relative.db") == "./relative.db", "stripped then normalised to ./",)
    assert_true(_db_path_from_url("data.db") == "./data.db", "relative gains ./")
    assert_true(_db_path_from_url(":memory:") == ":memory:", "memory stays untouched")

def main() raises:
    print("=== Nova AsyncEngine Tests (sqlite thread-pool backend) ===")

    var engine = _fresh_engine()

    var tests = List[String]()
    tests.append("test_dead_connection_recovery")
    tests.append("test_pool_warms_min_size_connections")
    tests.append("test_pool_serialises_connection_opening")
    tests.append("test_create_and_save")
    tests.append("test_multi_save_and_delete")
    tests.append("test_create_all_two_models")
    tests.append("test_raw_sql")
    tests.append("test_db_path_from_url")
    tests.append("test_transaction")
    tests.append("test_lifecycle_and_introspection")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_dead_connection_recovery":
                test_dead_connection_recovery()
            elif name == "test_pool_warms_min_size_connections":
                test_pool_warms_min_size_connections()
            elif name == "test_pool_serialises_connection_opening":
                test_pool_serialises_connection_opening()
            elif name == "test_create_and_save":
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
            elif name == "test_db_path_from_url":
                test_db_path_from_url()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    engine.close()

    # Remove the backing file, leaving no residue.
    var os = Python.import_module("os")
    _ = Python.evaluate(
        "lambda os_mod, p: os_mod.remove(p) if os_mod.path.exists(p) else None"
    )(os, PythonObject(_db_path()))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
