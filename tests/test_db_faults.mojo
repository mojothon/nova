# ── External-DB fault injection (PostgreSQL + MySQL) ────────────────
# Closes the fault-injection half of gap #2 ("PG/MySQL 只跑过 docker 冒烟"):
# scripts/db_smoke.sh exercises the happy path only -- connect, DDL, CRUD,
# commit/rollback, close.  Everything here is what happens when the server
# goes away mid-flight instead of cooperating.
#
# Every fault is a before/after pair on the *same* statement:
#
#     before the fault: the statement succeeds   <- positive control
#     after  the fault: the same statement raises
#
# Without the control, "SELECT 1 raises" proves nothing -- an unreachable
# server, a dead driver or a bad URL produces the same observable.  The
# control is what makes this injection rather than a connectivity check.
#
# Faults covered:
#   PG    backend killed (pg_terminate_backend)  -> raises, server still up
#   PG    statement_timeout fires                -> raises, connection usable
#   PG    killed mid-transaction                 -> nothing half-applied
#   PG    unreachable port                       -> raises, no crash
#   PG    pool exhausted (max_size)              -> acquire raises, no bad conn
#   PG    dead connection returned to the pool   -> next acquire is usable
#   MySQL KILL CONNECTION                        -> raises, server still up
#   MySQL unreachable port                       -> raises, no crash
#
# Backends are individually optional: a missing Python driver or an
# unreachable server prints "SKIP:" for that backend.  A failed assertion
# aborts non-zero.
#
# Environment:
#   NOVA_TEST_PG_URL     default postgresql://nova:nova@127.0.0.1:15432/nova_db
#   NOVA_TEST_MYSQL_URL  default mysql://nova:nova@127.0.0.1:13306/nova_db
#
# Run: pixi run mojo run -I src tests/test_db_faults.mojo

from std.collections import List
from std.python import Python, PythonObject
from nova.orm.rowvalue import DbValue, Row

from nova.orm.postgres import PostgresDriver
from nova.orm.mysql import MySQLDriver
from nova.orm.pool import ConnectionPool
from nova.testing.check import check


def _env_or(key: String, fallback: String) raises -> String:
    """Read an env var as a Mojo String with a fallback default."""
    var os = Python.import_module("os")
    var s = Python.evaluate("lambda a: str(a)")
    return String(s(os.environ.get(key, fallback)))


def _empty_params() -> List[DbValue]:
    return List[DbValue]()


def _one_int(v: Int) -> List[DbValue]:
    var p = List[DbValue]()
    p.append(DbValue.integer(Int64(v)))
    return p^


def _scalar_int(row: Row) raises -> Int:
    return row[0].as_int()


def _scalar_int(row: PythonObject) raises -> Int:
    return Int(py=row[0])


def _reachable(url: String, driver_name: String) raises -> Bool:
    """Probe: can we import the driver and reach the server?"""
    try:
        if driver_name == "psycopg2":
            _ = Python.import_module("psycopg2")
            var probe = PostgresDriver.connect(url)
            probe.close()
        else:
            _ = Python.import_module("mysql.connector")
            var probe = MySQLDriver.connect(url)
            probe.close()
        return True
    except:
        return False


# The "did it raise" checks are inlined rather than factored into a helper:
# PostgresDriver and MySQLDriver are distinct structs, and Mojo 1.0 wants a
# parameter type spelled out, so a shared `raises_fetch_one(drv, sql)` would
# have to be written twice anyway.


# ── PostgreSQL ──────────────────────────────────────────────────────


def _pg_fault_killed_backend(url: String) raises:
    """pg_terminate_backend: the next statement raises and the server lives on."""
    var drv = PostgresDriver.connect(url)
    # Positive control: the statement must succeed before we break anything.
    _ = drv.fetch_one("SELECT 1", _empty_params())

    var pid = _scalar_int(drv.fetch_one("SELECT pg_backend_pid()", _empty_params()))

    # The kill has to come from a *different* connection -- a backend cannot
    # terminate itself.
    var killer = PostgresDriver.connect(url)
    _ = killer.execute("SELECT pg_terminate_backend(?)", _one_int(pid))
    killer.commit()

    var raised = False
    try:
        _ = drv.fetch_one("SELECT 1", _empty_params())
    except:
        raised = True
    check(raised, "pg: a killed backend must raise on the next statement")
    killer.close()

    # The server itself is fine -- only that one backend died.
    var fresh = PostgresDriver.connect(url)
    _ = fresh.fetch_one("SELECT 1", _empty_params())
    fresh.close()
    print("PASS: pg killed backend raises, server still serving")


def _pg_fault_timeout(url: String) raises:
    """statement_timeout fires, and the connection survives it."""
    var drv = PostgresDriver.connect(url)
    _ = drv.fetch_one("SELECT 1", _empty_params())  # control

    _ = drv.execute("SET statement_timeout = 100", _empty_params())  # ms

    var raised = False
    try:
        _ = drv.fetch_one("SELECT pg_sleep(3)", _empty_params())
    except:
        raised = True
    check(raised, "pg: pg_sleep(3) must be cut off by a 100ms statement_timeout")
    drv.rollback()

    # A cancelled statement must not poison the session.
    _ = drv.execute("SET statement_timeout = 0", _empty_params())
    check(
        _scalar_int(drv.fetch_one("SELECT 42", _empty_params())) == 42,
        "pg: the connection must stay usable after a timeout",
    )
    drv.close()
    print("PASS: pg statement_timeout fires, connection still usable")


def _pg_fault_killed_mid_transaction(url: String) raises:
    """A backend killed with an open transaction must leave nothing behind."""
    var drv = PostgresDriver.connect(url)
    _ = drv.execute('DROP TABLE IF EXISTS "fault_tx"', _empty_params())
    _ = drv.execute(
        'CREATE TABLE "fault_tx" ("id" INT PRIMARY KEY, "note" TEXT)',
        _empty_params(),
    )
    drv.commit()

    # Insert and deliberately do NOT commit.
    var row_params = List[DbValue]()
    row_params.append(DbValue.integer(1))
    row_params.append(DbValue.text("never committed"))
    _ = drv.execute(
        'INSERT INTO "fault_tx" ("id", "note") VALUES (?, ?)'
        ' ON CONFLICT ("id") DO NOTHING',
        row_params,
    )
    var pid = _scalar_int(drv.fetch_one("SELECT pg_backend_pid()", _empty_params()))

    var killer = PostgresDriver.connect(url)
    _ = killer.execute("SELECT pg_terminate_backend(?)", _one_int(pid))
    killer.commit()
    killer.close()

    # The uncommitted row must not be visible to anyone else.
    var reader = PostgresDriver.connect(url)
    var count = _scalar_int(
        reader.fetch_one('SELECT COUNT(*) FROM "fault_tx"', _empty_params())
    )
    check(
        count == 0,
        "pg: an uncommitted insert must vanish with its killed backend"
        " (got " + String(count) + " rows)",
    )
    _ = reader.execute('DROP TABLE IF EXISTS "fault_tx"', _empty_params())
    reader.commit()
    reader.close()
    print("PASS: pg killed mid-transaction leaves nothing half-applied")


def _pg_fault_unreachable(url: String) raises:
    """A closed port must raise, not crash or hand back a broken handle."""
    var dead = _env_or("NOVA_TEST_PG_DEAD_URL", "postgresql://nova:nova@127.0.0.1:1/nova_db")
    var raised = False
    try:
        var drv = PostgresDriver.connect(dead)
        _ = drv.fetch_one("SELECT 1", _empty_params())
        drv.close()
    except:
        raised = True
    check(raised, "pg: connecting to a closed port must raise")
    print("PASS: pg unreachable port raises instead of crashing")


def _pg_fault_pool_exhausted(url: String) raises:
    """Borrowing past max_size must raise rather than over-issue connections."""
    var pool = ConnectionPool.connect(url, min_size=1, max_size=2, timeout=1.0)
    var a = pool.acquire()
    var b = pool.acquire()

    var raised = False
    try:
        _ = pool.acquire()
    except:
        raised = True
    check(
        raised,
        "pg: a third acquire() past max_size=2 must raise, not return a"
        " connection the server never agreed to",
    )

    pool.release(b)
    pool.release(a)
    pool.close()
    print("PASS: pg pool exhaustion raises instead of over-issuing")


def _pg_fault_dead_conn_in_pool(url: String) raises:
    """A connection killed while leased must not come back around the pool.

    This is the one that matters for a long-lived service: kill a leased
    backend, return it, borrow again.  If the pool hands the dead one back,
    the next request fails with an error that looks like the application's
    fault rather than the outage's.
    """
    var pool = ConnectionPool.connect(url, min_size=1, max_size=1, timeout=1.0)
    var leased = pool.acquire()

    # Control: the leased connection works before we break it.
    var cur = leased.cursor()
    cur.execute("SELECT pg_backend_pid()")
    var pid = _scalar_int(cur.fetchone())
    cur.execute("SELECT 1")
    _ = cur.fetchone()

    var killer = PostgresDriver.connect(url)
    _ = killer.execute("SELECT pg_terminate_backend(?)", _one_int(pid))
    killer.commit()
    killer.close()

    # Return it dead.  The pool cannot tell from here, and must not throw
    # about it either: the caller has already survived the outage, and an
    # error pointing at release() sends the next reader looking in the
    # wrong place.
    var release_raised = False
    try:
        pool.release(leased)
    except:
        release_raised = True
    check(
        not release_raised,
        "pg: releasing a connection that died while leased must not raise",
    )

    var reacquired = pool.acquire()
    var probe = reacquired.cursor()
    var raised = False
    try:
        probe.execute("SELECT 1")
        _ = probe.fetchone()
    except:
        raised = True
    check(
        not raised,
        "pg: a connection killed while leased must not be handed out again"
        " -- the pool recycled a dead backend",
    )
    pool.release(reacquired)
    pool.close()
    print("PASS: pg pool does not recycle a connection killed while leased")


def _pg_fault_idle_conn_killed_in_pool(url: String) raises:
    """A connection killed while it sat IDLE in the pool is handed out as-is.

    This pins down current behaviour rather than aspirational behaviour:
    the pool does not probe on acquire, because a probe costs a round trip
    on every single borrow and the caller has to handle a failed statement
    anyway.  So the dead connection reaches the caller and its first
    statement raises -- an OperationalError the caller can catch, not a
    crash inside nova.  What must NOT happen is the pool staying poisoned:
    once that connection is returned it is dropped, and the next borrow is
    healthy again.

    The contrast with _pg_fault_dead_conn_in_pool is the timing: that one
    is killed while leased (so release() sees it), this one while idle (so
    acquire() hands it out).
    """
    var pool = ConnectionPool.connect(url, min_size=1, max_size=2, timeout=1.0)

    var leased = pool.acquire()
    var cur = leased.cursor()
    cur.execute("SELECT pg_backend_pid()")
    var pid = _scalar_int(cur.fetchone())
    pool.release(leased)  # idle in the pool from here on

    var killer = PostgresDriver.connect(url)
    _ = killer.execute("SELECT pg_terminate_backend(?)", _one_int(pid))
    killer.commit()
    killer.close()

    var reacquired = pool.acquire()
    var probe = reacquired.cursor()
    var raised = False
    try:
        probe.execute("SELECT 1")
        _ = probe.fetchone()
    except:
        raised = True
    check(
        raised,
        "pg: a connection killed while idle is handed out unprobed, so the"
        " first statement raises -- the pool deliberately does not pay a"
        " round trip per acquire",
    )

    var release_raised = False
    try:
        pool.release(reacquired)
    except:
        release_raised = True
    check(
        not release_raised,
        "pg: returning that dead connection must not raise either",
    )

    # Dropped on return, so the next borrow is a fresh, healthy one.
    var again = pool.acquire()
    var c3 = again.cursor()
    var ok: Bool
    try:
        c3.execute("SELECT 1")
        _ = c3.fetchone()
        ok = True
    except:
        ok = False
    check(ok, "pg: the pool must recover after returning a dead connection")
    pool.release(again)
    pool.close()
    print("PASS: pg idle-killed connection is handed out unprobed, pool recovers")


def _pg_faults(url: String) raises:
    if not _reachable(url, "psycopg2"):
        print("SKIP: psycopg2 missing or PostgreSQL unreachable at " + url)
        return
    _pg_fault_killed_backend(url)
    _pg_fault_timeout(url)
    _pg_fault_killed_mid_transaction(url)
    _pg_fault_unreachable(url)
    _pg_fault_pool_exhausted(url)
    _pg_fault_dead_conn_in_pool(url)
    _pg_fault_idle_conn_killed_in_pool(url)


# ── MySQL ───────────────────────────────────────────────────────────


def _mysql_fault_killed_connection(url: String) raises:
    """KILL CONNECTION: the next statement raises and the server lives on."""
    var drv = MySQLDriver.connect(url)
    _ = drv.fetch_one("SELECT 1", _empty_params())  # control

    var conn_id = _scalar_int(drv.fetch_one("SELECT CONNECTION_ID()", _empty_params()))

    # KILL cannot be parameterised; conn_id is an Int we just read, so there
    # is nothing to escape.
    var killer = MySQLDriver.connect(url)
    _ = killer.execute("KILL " + String(conn_id), _empty_params())
    killer.commit()

    var raised = False
    try:
        _ = drv.fetch_one("SELECT 1", _empty_params())
    except:
        raised = True
    check(raised, "mysql: a killed connection must raise on the next statement")
    killer.close()

    var fresh = MySQLDriver.connect(url)
    _ = fresh.fetch_one("SELECT 1", _empty_params())
    fresh.close()
    print("PASS: mysql killed connection raises, server still serving")


def _mysql_fault_unreachable(url: String) raises:
    var dead = _env_or(
        "NOVA_TEST_MYSQL_DEAD_URL", "mysql://nova:nova@127.0.0.1:1/nova_db"
    )
    var raised = False
    try:
        var drv = MySQLDriver.connect(dead)
        _ = drv.fetch_one("SELECT 1", _empty_params())
        drv.close()
    except:
        raised = True
    check(raised, "mysql: connecting to a closed port must raise")
    print("PASS: mysql unreachable port raises instead of crashing")


def _mysql_faults(url: String) raises:
    if not _reachable(url, "mysql.connector"):
        print("SKIP: mysql.connector missing or MySQL unreachable at " + url)
        return
    _mysql_fault_killed_connection(url)
    _mysql_fault_unreachable(url)


def main() raises:
    var pg_url = _env_or(
        "NOVA_TEST_PG_URL", "postgresql://nova:nova@127.0.0.1:15432/nova_db"
    )
    var my_url = _env_or("NOVA_TEST_MYSQL_URL", "mysql://nova:nova@127.0.0.1:13306/nova_db")

    _pg_faults(pg_url)
    _mysql_faults(my_url)
    print("PASS: PG + MySQL fault injection (kill / timeout / pool / unreachable)")
