# ── Nova AsyncEngine integration test ────────────────────────────────
# Verifies the asyncpg-backed ``AsyncEngine`` end-to-end against a real
# PostgreSQL server.
#
# If asyncpg is missing OR no reachable PostgreSQL is found, the whole
# file prints SKIP and exits 0 (so CI without a PG service stays green).
#
# Candidate DSNs are probed in order:
#   1. NOVA_TEST_PG_URL  env var
#   2. unix socket, current OS user (peer auth):  postgresql:///postgres?host=/var/run/postgresql
#   3. unix socket, explicit common users
#   4. TCP localhost, user postgres (trust/md5 with no password)
#
# Each test drops and recreates its own table, leaving no residue.

from std.collections import List
from std.python import Python, PythonObject

from nova.orm.async_engine import (
    _py_helpers,
    _quote_ident,
    _quote_idents,
)
from nova.orm import (
    AsyncEngine,
    NovaModel,
)


# ── Test model ─────────────────────────────────────────────────────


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
        return "async_users"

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
        return "async_posts"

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


# ── Assertion helpers ──────────────────────────────────────────────


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _py_len(obj: PythonObject) raises -> Int:
    return Int(py=Python.int(Python.evaluate("lambda o: len(o)")(obj)))


def _py_idx(obj: PythonObject, i: Int) raises -> PythonObject:
    return Python.evaluate("lambda o, i: o[i]")(obj, Python.int(i))


def _py_is_none(obj: PythonObject) raises -> Bool:
    return (
        Int(py=Python.int(Python.evaluate("lambda o: int(o is None)")(obj)))
        == 1
    )


# ── Connectivity probing ────────────────────────────────────────────


def _candidate_dsns() raises -> PythonObject:
    """Return an ordered Python list of candidate DSN strings."""
    var dsn = Python.list()
    var env = Python.import_module("os").environ
    var env_url = Python.evaluate("lambda e: e.get('NOVA_TEST_PG_URL', '')")(
        env
    )
    if not _py_is_none(env_url):
        var s = String(env_url)
        if s != "":
            _ = dsn.append(env_url)

    # unix socket + peer auth: current OS user
    _ = dsn.append("postgresql:///postgres?host=/var/run/postgresql")
    _ = dsn.append("postgresql://root@/postgres?host=/var/run/postgresql")
    # TCP localhost, common default users
    _ = dsn.append("postgresql://postgres@127.0.0.1:5432/postgres")
    _ = dsn.append("postgresql://postgres@localhost:5432/postgres")
    return dsn


def _try_connect(dsn: String) raises -> AsyncEngine:
    """Attempt an AsyncEngine.connect; raise the underlying Error."""
    return AsyncEngine.connect(dsn, min_size=1, max_size=3, timeout=8.0)


def _find_engine() raises -> AsyncEngine:
    """Probe candidate DSNs; return the first working engine.

    Raises:
        Error: if no DSN connects (caller maps this to SKIP).
    """
    var dsns = _candidate_dsns()
    var last_err = "no candidates"
    for i in range(_py_len(dsns)):
        var dsn = String(_py_idx(dsns, i))
        try:
            return _try_connect(dsn)
        except e:
            last_err = dsn + ": " + String(e)
    raise Error("AsyncEngine: no reachable PostgreSQL (" + last_err + ")")


def _try_find() raises -> Optional[AsyncEngine]:
    """Probe candidate DSNs; None means no server reachable."""
    try:
        return Optional[AsyncEngine](_find_engine())
    except e:
        return Optional[AsyncEngine]()


# ── Tests ───────────────────────────────────────────────────────────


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
    assert_true(String(_py_idx(row, 1)) == "Alice", "name round-trips")
    assert_true(
        String(_py_idx(row, 2)) == "alice@example.com", "email round-trips"
    )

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
    for i in range(3):
        var u = User()
        u.name = String(names[i])
        u.email = String(names[i]) + "@example.com"
        u.role = "user"
        _ = engine.async_save[User](u)

    var n = engine.async_count[User]()
    assert_true(n == 3, "count == 3, got " + String(n))

    # Delete one row, verify it's gone and others remain.
    var first = engine.async_find_by_id[User](1)
    _ = first  # sanity: row exists (checked via count)
    var deleted = engine.async_delete_by_id[User](1)
    assert_true(
        deleted == 1, "delete returns 1 affected, got " + String(deleted)
    )
    var missing = engine.async_find_by_id[User](1)
    assert_true(_py_is_none(missing), "deleted row is gone")
    var n2 = engine.async_count[User]()
    assert_true(n2 == 2, "count == 2 after delete, got " + String(n2))
    engine.async_drop_table[User]()


def test_create_all(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_drop_table[Post]()
    engine.async_create_all[User, Post]()

    var p = Post()
    p.title = "Hello Nova"
    var pid = engine.async_save[Post](p)
    assert_true(pid >= 1, "post saved with id " + String(pid))
    var rows = engine.async_find_all[Post]()
    assert_true(_py_len(rows) == 1, "one post row")
    assert_true(
        String(_py_idx(_py_idx(rows, 0), 1)) == "Hello Nova", "post title"
    )

    engine.async_drop_table[User]()
    engine.async_drop_table[Post]()


def test_raw_sql(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    # Placeholder translation: ? -> $1 (asyncpg numbering).
    var st = engine.async_exec(
        "INSERT INTO async_users (name, email, role) VALUES (?, ?, ?)",
        _mk_params(["Zoe", "zoe@example.com", "viewer"]),
    )
    assert_true(
        String(st).find("INSERT") >= 0,
        "exec returns INSERT status, got " + String(st),
    )

    var val = engine.async_fetch_val("SELECT COUNT(*) FROM async_users")
    assert_true(Int(py=Python.int(val)) == 1, "fetch_val returns count")

    var one = engine.async_fetch_one(
        "SELECT name FROM async_users WHERE email = ?",
        _mk_params(["zoe@example.com"]),
    )
    assert_true(not _py_is_none(one), "fetch_one returns a row")
    assert_true(String(_py_idx(one, 0)) == "Zoe", "param binding works")
    engine.async_drop_table[User]()


def test_transaction_rollback(mut engine: AsyncEngine) raises:
    engine.async_drop_table[User]()
    engine.async_create_table[User]()

    # Successful multi-statement transaction.
    var stmts = Python.list()
    var s1 = Python.list()
    _ = s1.append(
        "INSERT INTO async_users (name, email, role) VALUES (?, ?, ?)"
    )
    _ = s1.append(_mk_params(["T1", "t1@example.com", "user"]))
    _ = stmts.append(s1)
    var s2 = Python.list()
    _ = s2.append(
        "INSERT INTO async_users (name, email, role) VALUES (?, ?, ?)"
    )
    _ = s2.append(_mk_params(["T2", "t2@example.com", "user"]))
    _ = stmts.append(s2)
    var results = engine.async_transaction(stmts)
    assert_true(
        _py_len(results) == 2, "transaction returns per-statement statuses"
    )
    var n = engine.async_count[User]()
    assert_true(n == 2, "both inserts committed, got " + String(n))

    # Failing statement rolls back the whole transaction.
    var bad = Python.list()
    var b1 = Python.list()
    _ = b1.append(
        "INSERT INTO async_users (name, email, role) VALUES (?, ?, ?)"
    )
    _ = b1.append(_mk_params(["T3", "t3@example.com", "user"]))
    _ = bad.append(b1)
    var b2 = Python.list()
    _ = b2.append(
        "INSERT INTO async_users (name, email, role) VALUES (?, ?, ?)"
    )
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
    assert_true(
        n2 == 2, "failed transaction rolled back (still 2), got " + String(n2)
    )
    engine.async_drop_table[User]()


def _mk_params(values: PythonObject) raises -> PythonObject:
    """Build a Python list of params (identity wrapper)."""
    return values


# ── main ────────────────────────────────────────────────────────────


def test_pure_helpers_dsn_quote_and_conn_error() raises:
    """The pure helpers, unit-pinned, driver-free.

    ``_mysql_params`` (URL -> connection kwargs), ``_quote_ident``
    (double-quote escaping) and ``_is_connection_error`` (retry
    triage) were only ever exercised through a live backend — the
    mysql suite needs a real server, so a driver-less CI never ran
    them at all.  All three are pure and must run before the asyncpg
    probe (this file returns early without drivers).
    """
    # The Python helper runtime (exec'd once per process) owns the URL
    # parser and the connection-error triage; drive them by name.
    var ns = _py_helpers()
    var mp = ns["_mysql_params"]
    var ice = ns["_is_connection_error"]

    # 1. The DSN parser: explicit port, defaults, colon-bearing password.
    var d = mp("mysql://u:p@localhost:3307/db1")
    assert_true(String(d["host"]) == "localhost", "host parsed")
    assert_true(Int(py=Python.int(d["port"])) == 3307, "explicit port parsed")
    assert_true(String(d["user"]) == "u", "user parsed")
    assert_true(String(d["password"]) == "p", "password parsed")
    assert_true(String(d["database"]) == "db1", "database parsed")

    var d2 = mp("mysql://u@host/db")
    assert_true(
        Int(py=Python.int(d2["port"])) == 3306, "the port defaults to 3306"
    )
    assert_true(String(d2["password"]) == "", "no password reads as empty")

    var d3 = mp("user:pa:ss@h/db")
    assert_true(
        String(d3["password"]) == "pa:ss",
        "the password keeps its colons (split ONCE)",
    )

    var d4 = mp("u:p@h/db")
    assert_true(String(d4["host"]) == "h", "the scheme prefix is optional")

    var raised = False
    try:
        _ = mp("mysql://no-at-sign.com/db")
    except e:
        raised = True
    assert_true(raised, "a URL without @ must raise")

    raised = False
    try:
        _ = mp("mysql://u@no-database")
    except e:
        raised = True
    assert_true(raised, "a URL without a database must raise")

    # 2. Identifier quoting: the double quote is doubled, not dropped.
    assert_true(
        _quote_ident("plain") == '"plain"', "a plain name wraps in quotes"
    )
    assert_true(
        _quote_ident('we"ird') == '"we""ird"',
        "an embedded quote doubles",
    )

    # the async module has its own plural quoter — pinned like the
    # singular one
    var names = Python.list()
    names.append('a"b')
    names.append("plain")
    var quoted = _quote_idents(names)
    assert_true(
        String(quoted[0]) == '"a""b"' and String(quoted[1]) == '"plain"',
        "the async plural quoter escapes and keeps call order",
    )

    # 3. Connection-error triage: retryable vs. healthy-connection SQL errors.
    var mkerrno = Python.evaluate(
        "lambda name, errno: type(name, (Exception,), {'errno': errno})()"
    )
    assert_true(
        Bool(py=ice(mkerrno("OperationalError", 2006))),
        "errno 2006 (server gone) is a connection error",
    )
    assert_true(
        not Bool(py=ice(mkerrno("OperationalError", 1054))),
        "errno 1054 (bad column) is NOT — the connection is healthy",
    )
    assert_true(
        Bool(py=ice(mkerrno("OperationalError", None))),
        "OperationalError without errno is a connection error",
    )
    assert_true(
        Bool(py=ice(mkerrno("OperationalError", -1))),
        "errno -1 (DBAPI unknown) is a connection error",
    )
    var reset = Python.evaluate(
        "lambda: __import__('builtins').ConnectionResetError()"
    )
    assert_true(
        Bool(py=ice(reset())),
        "ConnectionResetError is a connection error by class name",
    )
    assert_true(
        not Bool(py=ice(Python.evaluate('lambda: ValueError("x")')())),
        "an ordinary ValueError is NOT a connection error",
    )

    print("[OK] test_pure_helpers_dsn_quote_and_conn_error passed")


def test_engine_pure_surface() raises:
    """SQLite path mapping and scheme rejections, driver-free."""
    assert_true(
        AsyncEngine._sqlite_db_path("sqlite:///data/app.db") == "./data/app.db",
        "the three-slash path maps to a cwd-relative file path",
    )

    var err_mem = ""
    try:
        var _ = AsyncEngine._sqlite_db_path("sqlite:///:memory:")
    except e:
        err_mem = String(e)
    assert_true(
        err_mem.find("sqlite:///:memory: is not supported") != -1,
        "the in-memory rejection names the rule: " + err_mem,
    )

    var err_scheme = ""
    try:
        var _ = AsyncEngine.connect("bad://whatever")
    except e:
        err_scheme = String(e)
    assert_true(
        err_scheme.find("expected postgresql://, sqlite:/// or mysql://") != -1,
        "the unsupported scheme names the three dialects: " + err_scheme,
    )


def main() raises:
    test_engine_pure_surface()
    print("=== Nova AsyncEngine Tests (asyncpg) ===")
    test_pure_helpers_dsn_quote_and_conn_error()

    # Probe asyncpg availability first (import failure == SKIP).
    # Note: the compiler warns "try body doesn't raise an exception" here —
    # a false positive: Python.import_module on a missing module does raise
    # at runtime (verified with a standalone probe, 2026-09-04). Keep the
    # try/except shape; the SKIP path is what keeps driver-less CI green.
    try:
        _ = Python.import_module("asyncpg")
    except:
        print("SKIP: asyncpg not installed — AsyncEngine tests skipped")
        return

    # Probe PostgreSQL connectivity; no reachable server == SKIP.
    var maybe = _try_find()
    if not maybe:
        print("SKIP: no reachable PostgreSQL")
        return
    var eng = maybe.take()

    var tests = List[String]()
    tests.append("test_create_and_save")
    tests.append("test_multi_save_and_delete")
    tests.append("test_create_all")
    tests.append("test_raw_sql")
    tests.append("test_transaction_rollback")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_create_and_save":
                test_create_and_save(eng)
            elif name == "test_multi_save_and_delete":
                test_multi_save_and_delete(eng)
            elif name == "test_create_all":
                test_create_all(eng)
            elif name == "test_raw_sql":
                test_raw_sql(eng)
            elif name == "test_transaction_rollback":
                test_transaction_rollback(eng)
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    # close() 不抛异常(签名里没有 raises),包 try 只会得到一条「try body doesn't
    # raise」告警和一个走不到的分支 —— 掩盖它反而会让人以为关闭失败被兜住了。
    eng.close()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
