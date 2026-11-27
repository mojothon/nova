"""Tests for ConnectionPool and PooledSession.

Covers:
    - SQLite pool creation + basic CRUD
    - Connection reuse (acquire / release cycles)
    - Pool exhaustion (max_size < demand)
    - Pool close / double-close safety
    - PooledSession as full CRUD interface
    - Returned connections come back clean
    - max_size is reachable from min_size
    - begin() holds the connection it starts the transaction on
    - statements between begin() and commit() run on that connection
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.orm.pool import ConnectionPool
from nova.orm.pool import _url_to_path
from nova.orm.pool_session import PooledSession, _quote_ident, _quote_py_list
from nova.orm.model import NovaModel
from nova.testing.check import check


# ── Test model ───────────────────────────────────────────────────────


struct User(NovaModel):
    var id: Int
    var name: String
    var email: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""

    @staticmethod
    def table_name() -> String:
        return "pool_users"

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        return v

    @staticmethod
    def id_column() -> String:
        return "id"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        return v


struct Post(NovaModel):
    """A second model, so ``create_all[*Ts]`` is asked for two tables.

    With one model the variadic call degenerates into ``create_table`` and
    the comptime loop over the model list is never exercised.
    """

    var id: Int
    var title: String
    var body: String

    def __init__(out self):
        self.id = 0
        self.title = ""
        self.body = ""

    @staticmethod
    def table_name() -> String:
        return "pool_posts"

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("title")
        _ = v.append("body")
        return v

    @staticmethod
    def id_column() -> String:
        return "id"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.title)
        _ = v.append(self.body)
        return v


# ── Helpers ──────────────────────────────────────────────────────────


def _assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def _assert_eq_int(a: Int, b: Int, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg + " — expected " + String(b) + " got " + String(a))


# ── Tests ────────────────────────────────────────────────────────────


def test_pool_session_quoter_escapes() raises:
    """The pool_session quoter is a THIRD copy of the identifier
    quoter — its escaping is pinned independently of the query and
    relationships copies.
    """
    check(_quote_ident('my"stmt') == '"my""stmt"',
          "the pool_session quoter escapes embedded quotes")

    # the plural sibling in the same module — pinned like the
    # singular copy
    var names = Python.list()
    names.append("a\"b")
    names.append("plain")
    var quoted = _quote_py_list(names)
    check(String(quoted[0]) == '"a""b"' and String(quoted[1]) == '"plain"',
          "the pool plural quoter escapes and keeps call order")

def test_pool_create_sqlite() raises:
    """Create a SQLite connection pool and verify it opens."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    _assert_true(not pool.is_closed(), "pool not closed after create")
    _assert_true(pool.dialect() == "sqlite", "dialect is sqlite")
    pool.close()
    _assert_true(pool.is_closed(), "pool closed")
    print("[PASS] pool_create_sqlite")


def test_pool_acquire_release() raises:
    """Acquire and release connections from a SQLite pool."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    var conn1 = pool.acquire()
    # Connection works — create a table on it
    _ = conn1.execute("CREATE TABLE t (x INTEGER)")
    pool.release(conn1)

    # Re-acquire (may be same or different conn) — table must exist
    var conn2 = pool.acquire()
    _ = conn2.execute("INSERT INTO t VALUES (42)")
    pool.release(conn2)

    pool.close()
    print("[PASS] pool_acquire_release")


def test_pool_sqlite_acquire_closed() raises:
    """Acquiring from a closed pool must raise."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    pool.close()

    var raised = False
    try:
        _ = pool.acquire()
    except e:
        raised = True
    _assert_true(raised, "acquire on closed pool raises")

    # the closed-pool error carries its named prefix
    var msg = ""
    try:
        _ = pool.acquire()
    except e:
        msg = String(e)
    _assert_true(
        msg.startswith("ConnectionPool.acquire:"),
        "acquire-closed names the pool: " + msg,
    )
    print("[PASS] pool_acquire_closed")


def test_pool_sqlite_release_closed() raises:
    """Releasing into a closed pool must raise with its own name."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    var conn = pool.acquire()
    pool.close()
    var raised = ""
    try:
        pool.release(conn)
    except e:
        raised = String(e)
    _assert_true(
        raised.startswith("ConnectionPool.release:"),
        "release-closed names the pool: " + raised,
    )
    print("[PASS] pool_release_closed")


def test_pool_sqlite_double_close() raises:
    """Calling close() twice must be safe."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    pool.close()
    try:
        pool.close()
        _assert_true(True, "double close is safe")
    except e:
        _assert_true(False, "double close should not throw: " + String(e))
    print("[PASS] pool_double_close")


def test_pooled_session_crud() raises:
    """PooledSession: create table, save, find, count, delete."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    var sess = PooledSession.from_pool(pool)

    sess.create_table[User]()

    var u = User()
    u.name = "Alice"
    u.email = "alice@test.com"
    var id1 = sess.save(u)
    _assert_true(id1 > 0, "save returns positive id")

    var u2 = User()
    u2.name = "Bob"
    u2.email = "bob@test.com"
    var id2 = sess.save(u2)
    _assert_true(id2 > 0, "second save returns positive id")

    var c = sess.count[User]()
    _assert_eq_int(c, 2, "count after two saves")

    var rows = sess.find_all[User]()
    _assert_eq_int(Int(py=len(rows)), 2, "find_all returns 2 rows")

    var row = sess.find_by_id[User](id1)
    # row is a Python tuple: (id, name, email)
    var found_name = String(row[1])
    _assert_true(found_name == "Alice", "find_by_id returns correct name")

    var deleted = sess.delete_by_id[User](id1)
    _assert_eq_int(deleted, 1, "delete_by_id deletes 1 row")
    _assert_eq_int(sess.count[User](), 1, "count after delete")

    pool.close()
    print("[PASS] pooled_session_crud")


def test_pool_reuse_connections() raises:
    """Verify connections are reused across many operations."""
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=2,
    )
    var sess = PooledSession.from_pool(pool)
    sess.create_table[User]()

    for i in range(20):
        var u = User()
        # Build name/email via Python str() to avoid Int→String issues
        var py_i = PythonObject(i)
        var py_str_fn = Python.evaluate("lambda x: str(x)")
        var py_name = PythonObject("User") + py_str_fn(py_i)
        var py_email = PythonObject("u") + py_str_fn(py_i) + PythonObject("@t.com")
        u.name = String(py_name)
        u.email = String(py_email)
        _ = sess.save(u)

    var c = sess.count[User]()
    _assert_eq_int(c, 20, "20 users saved via pooled session")

    pool.close()
    print("[PASS] pool_reuse_connections")


def test_pool_sqlite_file_backed() raises:
    """Pool backed by a file‑based SQLite database — data persists."""
    var db_path = "/tmp/nova_test_pool_file.db"

    var os_mod = Python.import_module("os")
    try:
        _ = os_mod.remove(db_path)
    except:
        pass

    var pool = ConnectionPool.connect(
        "sqlite:///" + db_path, min_size=1, max_size=2,
    )
    var sess = PooledSession.from_pool(pool)
    sess.create_table[User]()

    var u = User()
    u.name = "Persist"
    u.email = "p@test.com"
    _ = sess.save(u)

    pool.close()

    var pool2 = ConnectionPool.connect(
        "sqlite:///" + db_path, min_size=1, max_size=2,
    )
    var sess2 = PooledSession.from_pool(pool2)
    var c2 = sess2.count[User]()
    _assert_eq_int(c2, 1, "data persists across pool reopen")

    pool2.close()
    _ = os_mod.remove(db_path)
    print("[PASS] pool_sqlite_file_backed")


def test_pool_unsupported_scheme() raises:
    """Unsupported URL scheme must raise."""
    var raised = False
    try:
        var pool = ConnectionPool.connect(
            "mysql://localhost/db", min_size=1, max_size=2,
        )
    except e:
        raised = True
    _assert_true(raised, "unsupported scheme raises")
    print("[PASS] pool_unsupported_scheme")


def _unlink(path: String) raises:
    """Delete *path* if it is there (fixture cleanup — never fatal)."""
    var os_mod = Python.import_module("os")
    try:
        _ = os_mod.remove(path)
    except:
        pass


def test_pool_release_returns_clean_connection() raises:
    """A connection returned mid-transaction must not carry it over.

    The transaction belongs to the work that opened it. Riding along
    into the pool hands the next borrower somebody else's uncommitted
    writes and their row locks — which is how this shows up once more
    than one worker is using the pool.
    """
    var db = "/tmp/nova_test_pool_dirty.db"
    var os_mod = Python.import_module("os")
    try:
        _ = os_mod.remove(db)
    except:
        pass

    var pool = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=2, timeout=1.0,
    )
    var in_tx = Python.evaluate("lambda c: 1 if c.in_transaction else 0")

    var c1 = pool.acquire()
    _ = c1.execute("CREATE TABLE t (x INTEGER)")
    _ = c1.execute("BEGIN")
    _ = c1.execute("INSERT INTO t VALUES (1)")
    check(
        Int(py=in_tx(c1)) == 1,
        "control: the connection really is inside an open transaction",
    )
    pool.release(c1)

    var c2 = pool.acquire()
    check(
        Int(py=in_tx(c2)) == 0,
        "a connection released mid-transaction comes back with no "
        "transaction left on it",
    )
    var seen = c2.execute("SELECT COUNT(*) FROM t").fetchall()
    check(
        Int(py=seen[0][0]) == 0,
        "…and its uncommitted row does not follow it to the next borrower",
    )
    pool.release(c2)
    pool.close()

    try:
        _ = os_mod.remove(db)
    except:
        pass
    print("[PASS] pool_release_returns_clean_connection")


def test_pool_grows_past_min_size() raises:
    """The max_size ceiling is one the pool can actually reach.

    Seeding min_size connections and then never calling the factory
    again made the real concurrency min_size: request number
    min_size+1 sat on the queue until it timed out, instead of getting
    a connection of its own.
    """
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3, timeout=1.0,
    )
    var distinct = Python.evaluate("lambda *cs: len({id(x) for x in cs})")

    var a = pool.acquire()
    var b = pool.acquire()
    var c = pool.acquire()
    check(
        Int(py=distinct(a, b, c)) == 3,
        "a pool seeded with one connection opens more on demand",
    )

    var blocked = False
    try:
        var d = pool.acquire()
        _ = d
    except:
        blocked = True
    check(
        blocked,
        "…but max_size is still the ceiling, not a number to grow past",
    )

    pool.release(a)
    pool.release(b)
    pool.release(c)
    pool.close()
    print("[PASS] pool_grows_past_min_size")


def test_pooled_session_transaction_holds_its_connection() raises:
    """The connection begin() starts on stays held until it is finished.

    Returning it straight away meant commit() could land on a
    different connection than the one BEGIN ran on, and that the open
    transaction went back into the pool for the next borrower to find.
    """
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=1, timeout=1.0,
    )
    var sess = PooledSession.from_pool(pool)

    check(not sess.in_transaction(), "control: no transaction before begin")
    sess.begin()
    check(sess.in_transaction(), "begin() reports an open transaction")

    var exhausted = False
    try:
        var x = pool.acquire()
        _ = x
    except:
        exhausted = True
    check(
        exhausted,
        "…and holds the connection: a pool of one has nothing left to lend",
    )

    sess.rollback()
    check(not sess.in_transaction(), "rollback() closes the transaction")
    var y = pool.acquire()
    pool.release(y)
    sess.close()
    print("[PASS] pooled_session_transaction_holds_its_connection")


def test_pooled_session_crud_joins_the_open_transaction() raises:
    """Statements between begin() and commit() run where BEGIN ran.

    Each one used to borrow a connection of its own, so the
    transaction was only as atomic as begin()'s single connection.
    Pool connections are autocommit, so those writes landed
    immediately and permanently — which is why the check that bites
    today is the rollback: the write is visible either way, but only a
    write that rode the transaction's connection can be taken back.
    """
    var db = "/tmp/nova_test_pool_txn.db"
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")

    var pool = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=2, timeout=1.0,
    )
    var sess = PooledSession.from_pool(pool)
    sess.create_table[User]()

    var u = User()
    u.name = "Txn"
    u.email = "txn@test.com"

    sess.begin()
    var id = sess.save(u)
    check(
        sess.count[User]() == 1,
        "the transaction's own read sees the row written since begin()",
    )
    var row = sess.find_by_id[User](id)
    var is_none = Python.evaluate("lambda o: o is None")
    check(
        Int(py=Python.int(is_none(row))) == 0,
        "…and find_by_id finds it, because it looks on the same connection",
    )
    sess.rollback()
    check(
        sess.count[User]() == 0,
        "rollback() takes the in-transaction write back with it",
    )

    sess.begin()
    _ = sess.save(u)
    sess.commit()
    check(
        sess.count[User]() == 1,
        "control: commit() keeps the row — the write is not simply hidden",
    )

    sess.close()
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    print("[PASS] pooled_session_crud_joins_the_open_transaction")


def test_pooled_session_transaction_fits_a_one_connection_pool() raises:
    """A whole transaction runs on the one connection begin() took.

    With a single connection in the pool there is nothing left to
    lend, so any statement that still went shopping for its own
    stalled until the pool timed out. Running the transaction on the
    held connection is what makes max_size=1 usable at all.
    """
    var db = "/tmp/nova_test_pool_txn1.db"
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")

    var pool = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=1, timeout=1.0,
    )
    var sess = PooledSession.from_pool(pool)
    sess.create_table[User]()

    var u = User()
    u.name = "Solo"
    u.email = "solo@test.com"

    # Control: with no transaction open, a statement still borrows a
    # connection and gives it back — the pool is not left holding it.
    var loose_id = sess.save(u)
    check(loose_id > 0, "control: save outside any transaction works")
    var probe = pool.acquire()
    pool.release(probe)
    _ = sess.delete_by_id[User](loose_id)

    sess.begin()
    var id = sess.save(u)
    check(id > 0, "save inside the transaction runs on the held connection")
    check(
        sess.count[User]() == 1,
        "count inside the transaction runs on the held connection",
    )
    sess.commit()
    check(sess.count[User]() == 1, "commit() keeps the row")

    sess.close()
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    print("[PASS] pooled_session_transaction_fits_a_one_connection_pool")


def test_pooled_session_create_all() raises:
    """PooledSession.create_all builds one table per listed model.

    Engine has the same call and it is covered there; PooledSession's had
    no caller, no test and no doc entry — so nothing was watching the
    comptime loop that walks the model list.
    """
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=3,
    )
    var sess = PooledSession.from_pool(pool)

    sess.create_all[User, Post]()

    _assert_eq_int(sess.count[User](), 0, "create_all made the users table")
    _assert_eq_int(sess.count[Post](), 0, "create_all made the posts table")

    var p = Post()
    p.title = "hello"
    p.body = "world"
    _assert_true(sess.save(p) > 0, "save into a create_all table works")
    _assert_eq_int(sess.count[Post](), 1, "row lands in the posts table")

    pool.close()
    print("[PASS] pooled_session_create_all")


def test_pooled_session_drop_table() raises:
    """PooledSession.drop_table removes the table for one model.

    File-backed rather than ``:memory:``, and that is the whole trick.
    Every connection a SQLite pool opens gets its own private in-memory
    database, so a ``drop_table`` that borrowed a connection and forgot
    to hand it back would push the next statement onto a *different*,
    empty database — "the table is gone" would then pass for the wrong
    reason, and the test could not tell that from a real drop. One file
    means every connection sees the same tables. (This is what the
    mutation check caught: the first version of this test passed against
    a ``drop_table`` reduced to ``return``.)
    """
    var db = "/tmp/nova_test_pool_drop.sqlite"
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")

    var pool = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=3,
    )
    var sess = PooledSession.from_pool(pool)

    sess.create_table[User]()
    var u = User()
    u.name = "Alice"
    u.email = "alice@test.com"
    _ = sess.save(u)
    _assert_eq_int(sess.count[User](), 1, "row is there before the drop")

    sess.drop_table[User]()

    var raised = False
    try:
        _ = sess.count[User]()
    except e:
        raised = True
    _assert_true(raised, "counting a dropped table raises")

    pool.close()
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    print("[PASS] pooled_session_drop_table")


# ── Runner ───────────────────────────────────────────────────────────


def test_pooled_session_double_begin_and_close_with_open_txn() raises:
    """Two refusals and one cleanup that no other test exercises.

    ``begin`` twice must raise *and keep the first connection held* —
    the error text must name the situation, because the wrong failure
    here is a pool stall, not a stderr line.  ``close`` with a
    transaction open must roll it back: closing is not a commit.
    """
    var db = "/tmp/nova_test_pool_double_begin.db"
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")

    # A pool of exactly one: any statement that quietly borrows a
    # second connection shows up as an exhaustion, not as slow code.
    var pool = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=1, timeout=1.0,
    )
    var sess = PooledSession.from_pool(pool)
    sess.create_table[User]()

    var u = User()
    u.name = "Held"
    u.email = "held@test.com"

    sess.begin()
    _ = sess.save(u)
    check(
        sess.count[User]() == 1,
        "statements inside the transaction reuse the held connection",
    )

    var refused = ""
    try:
        sess.begin()
    except e:
        refused = String(e)
    check(
        refused.find("already open") >= 0,
        "a second begin() is refused by name, got: " + refused,
    )
    check(
        sess.in_transaction(),
        "the refusal leaves the first transaction running",
    )
    check(
        sess.count[User]() == 1,
        "…on its still-held connection (the pool was not stranded)",
    )
    sess.rollback()
    check(
        sess.count[User]() == 0,
        "rollback still reaches the first transaction after the refusal",
    )

    # commit on a pool of one must give the connection back.
    sess.begin()
    _ = sess.save(u)
    sess.commit()
    check(
        sess.count[User]() == 1,
        "commit() releases the connection: a pool of one can be borrowed again",
    )

    # close() with a transaction open rolls it back — closing is not a
    # commit, and it must not raise on the way out.
    sess.begin()
    _ = sess.save(u)
    sess.close()

    var pool_again = ConnectionPool.connect(
        "sqlite:///" + db, min_size=1, max_size=1, timeout=1.0,
    )
    var sess_again = PooledSession.from_pool(pool_again)
    check(
        sess_again.count[User]() == 1,
        "close() rolled back the open transaction (one row, not two)",
    )
    sess_again.close()
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    print("[PASS] pooled_session_double_begin_and_close_with_open_txn")


def test_pool_url_pragmas_and_closed_release() raises:
    """The URL round-trip, the factory PRAGMAs, and the release guard.

    A pool seeded with ``min_size=0`` makes the first acquire a
    factory-made connection, so the helper's PRAGMAs are observable
    instead of being masked by the seed loop.  ``db_url()`` must give
    back the URL the caller passed — the pool is the only place that
    still knows it.  And releasing into a closed pool must raise, not
    quietly queue a connection nobody will ever drain.
    """
    var db = "/tmp/nova_pool_pragma.db"
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    var url = "sqlite:///" + db
    var pool = ConnectionPool.connect(url, min_size=0, max_size=2, timeout=1.0)

    check(
        pool.db_url() == url,
        "db_url() returns the URL the caller passed, got " + pool.db_url(),
    )
    check(
        _url_to_path(url, "sqlite:///") == db,
        "the sqlite scheme strips to the file path",
    )
    check(
        _url_to_path("postgresql://u:p@h/db", "postgresql://") == "u:p@h/db",
        "the postgres scheme keeps the conninfo body",
    )

    var conn = pool.acquire()  # factory-made: the seed loop never ran
    var fk = Python.evaluate(
        "lambda c: c.execute('PRAGMA foreign_keys').fetchone()[0]"
    )
    check(
        Int(py=fk(conn)) == 1,
        "factory connections enforce foreign keys",
    )
    var jm = Python.evaluate(
        "lambda c: c.execute('PRAGMA journal_mode').fetchone()[0]"
    )
    check(
        String(jm(conn)) == "wal",
        "factory connections run WAL, got " + String(jm(conn)),
    )
    pool.release(conn)
    pool.close()

    var raised = False
    var refusal = ""
    try:
        pool.release(conn)
    except e:
        raised = True
        refusal = String(e)
    check(
        raised,
        "releasing into a closed pool raises instead of queueing silently",
    )
    check(
        refusal.find("pool is closed") >= 0,
        "the refusal names the pool state, not some deeper accident: "
        + refusal,
    )
    _unlink(db)
    _unlink(db + "-wal")
    _unlink(db + "-shm")
    print("[PASS] pool_url_pragmas_and_closed_release")


def test_pool_max_cap_and_memory_identity() raises:
    """The cap is real, and ``:memory:`` is one shared database.

    At ``max_size`` the pool stops growing: the next acquire waits out
    its timeout and raises instead of opening connection number
    ``max_size + 1``.  And ``sqlite:///:memory:`` must keep its
    ``":memory:"`` spelling — the relative-path normalizer must not
    turn it into a *file* named ``./:memory:``, or a freshly-created
    pool connection lands in an empty database of its own.
    """
    # 1. Exhaustion at the cap raises.
    var pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=1, timeout=0.2,
    )
    var c1 = pool.acquire()
    var raised = False
    try:
        var _ = pool.acquire()
    except e:
        raised = True
    _assert_true(
        raised,
        "an exhausted pool raises instead of growing past max_size",
    )
    pool.release(c1)
    var c2 = pool.acquire()
    _assert_true(
        Int(py=Python.int(c2.execute("SELECT 1").fetchone()[0])) == 1,
        "a released slot is acquirable again",
    )
    pool.release(c2)
    pool.close()

    # 2. ``:memory:`` stays in-memory: per-connection private, never a file.
    #
    # sqlite's ``":memory:"`` is per-connection, so a *fresh* pool
    # connection opens an empty private database — and that is exactly
    # what the relative-path normalizer's ``":memory:"`` guard protects:
    # turning it into ``"./:memory:"`` would make connections share a
    # FILE, so a fresh connection would suddenly see another
    # connection's table.
    var mem_pool = ConnectionPool.connect(
        "sqlite:///:memory:", min_size=1, max_size=2,
    )
    var m1 = mem_pool.acquire()
    _ = m1.execute("CREATE TABLE mt (x INTEGER)")
    _ = m1.execute("INSERT INTO mt VALUES (7)")
    mem_pool.release(m1)

    var m2 = mem_pool.acquire()
    var seen = m2.execute("SELECT COUNT(*) FROM mt").fetchall()
    _assert_true(
        Int(py=seen[0][0]) == 1,
        "a reused connection sees its own memory db",
    )

    # m2 is still out, so this acquire opens a *fresh* connection.
    var m3 = mem_pool.acquire()
    var fresh_raised = False
    try:
        var _ = m3.execute("SELECT COUNT(*) FROM mt").fetchall()
    except e:
        fresh_raised = True
    _assert_true(
        fresh_raised,
        "a fresh connection's memory db is private — no table leaks "
        "across connections, and none is parked in a file",
    )
    mem_pool.release(m3)
    mem_pool.release(m2)
    mem_pool.close()

    var os_mod = Python.import_module("os")
    _assert_true(
        not os_mod.path.exists("./:memory:"),
        "the :memory: guard kept memory dbs out of the filesystem",
    )


def main() raises:
    test_pool_session_quoter_escapes()
    test_pool_create_sqlite()
    test_pool_acquire_release()
    test_pool_sqlite_acquire_closed()
    test_pool_sqlite_double_close()
    test_pool_sqlite_release_closed()
    test_pooled_session_crud()
    test_pool_reuse_connections()
    test_pool_sqlite_file_backed()
    test_pool_unsupported_scheme()
    test_pool_release_returns_clean_connection()
    test_pool_grows_past_min_size()
    test_pool_url_pragmas_and_closed_release()
    test_pool_max_cap_and_memory_identity()
    test_pooled_session_transaction_holds_its_connection()
    test_pooled_session_crud_joins_the_open_transaction()
    test_pooled_session_transaction_fits_a_one_connection_pool()
    test_pooled_session_create_all()
    test_pooled_session_drop_table()
    test_pooled_session_double_begin_and_close_with_open_txn()
    print("\n=== Connection Pool: ALL TESTS PASSED ===")
