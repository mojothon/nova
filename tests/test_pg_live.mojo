"""Live libpq integration tests for ``nova.orm.pg`` (skips gracefully).

The FFI half of the package needs a real server.  This file is the
regression net ``tests/test_pg_pure.mojo`` cannot be: it exercises
``Connection``/``Statement``/``Transaction``/``Result`` end to end over
the actual wire, including the paths where the server, not the encoder,
decides the outcome (SQLSTATE mapping, statement_timeout, the NULL
distinction, parameter type inference).

Environment:
    NOVA_TEST_PG_CONNINFO  libpq conninfo for the test server.  Defaults
        to the peer-auth unix socket (``host=/var/run/postgresql
        dbname=rontom``), which is what a local dev install offers
        without a password.  Overridable for docker/k8s setups.

A server that cannot be reached prints ``SKIP:`` and exits 0 -- never a
silent pass in CI (run_tests.sh treats SKIP as a skip).
"""

from std.python import Python

from nova.orm.pg.config import ConnectionConfig
from nova.orm.pg.connection import Connection
from nova.orm.pg.params import Params
from nova.orm.pg.sqlstate import (
    is_connection_error,
    is_retryable,
    sqlstate_class,
    sqlstate_of,
)
from nova.testing.check import check


def _conninfo() raises -> String:
    """The test server's conninfo, or the peer-auth socket default."""
    var os = Python.import_module("os")
    var value = os.environ.get("NOVA_TEST_PG_CONNINFO", "")
    var s = String(value)
    if s.byte_length() > 0:
        return s
    return String(DEFAULT_CONNINFO)


comptime DEFAULT_CONNINFO: StaticString = (
    "host=/var/run/postgresql dbname=rontom"
)


# ── connectivity ──────────────────────────────────────────────────


def case_refused_connection_maps_to_08001() raises:
    """A refused endpoint surfaces as SQLSTATE 08001 (class 08)."""
    var cfg = ConnectionConfig(port=1, connect_timeout=2)
    var raised_state = ""
    try:
        var _ = Connection(cfg)
    except e:
        raised_state = sqlstate_of(String(e))
    check(
        raised_state == "08001",
        "refused connection maps to 08001, got '" + raised_state + "'",
    )
    check(is_connection_error(raised_state), "class 08 predicate agrees")


def case_connect_via_config() raises:
    """ConnectionConfig lands in the server; close is idempotent."""
    # Build the conninfo from the typed config, then append the env's
    # conninfo: libpq lets later keys win, so the env picks the host
    # while the config still carries application_name.
    var conn = Connection(
        ConnectionConfig(application_name="nova_pg_live").to_conninfo()
        + " "
        + _conninfo()
    )
    check(conn.is_open(), "connection reports open")
    var res = conn.query("SELECT 1 AS one")
    check(res.num_rows() == 1, "one row")
    check(res.row(0).int64("one") == Int64(1), "SELECT 1 over libpq")
    conn.close()
    check(not conn.is_open(), "closed connection reports closed")
    conn.close()  # idempotent, never raises


# ── queries, params, NULL ─────────────────────────────────────────


def case_params_and_wire_types() raises:
    """Typed params round-trip through the server's own casts."""
    var conn = Connection(_conninfo())

    var res = conn.query(
        "SELECT $1::int8 + $2::int8 AS sum, $3::text || $4::text AS joined",
        Params().int64(Int64(2)).int64(Int64(3)).text("pg").text(" live"),
    )
    var row = res.row(0)
    check(row.int64("sum") == Int64(5), "int8 params compute server-side")
    check(row.text("joined") == "pg live", "text params concatenate")

    var bin = List[UInt8]()
    bin.append(UInt8(0))
    bin.append(UInt8(255))
    var res2 = conn.query(
        "SELECT $1::bytea AS b, $2::bool AS flag",
        Params().bytea(Span(bin)).bool(True),
    )
    var row2 = res2.row(0)
    var back = row2.bytea("b")
    check(
        len(back) == 2 and back[0] == UInt8(0) and back[1] == UInt8(255),
        "bytea survives the wire",
    )
    check(row2.bool("flag"), "bool param")

    var res3 = conn.query(
        "SELECT $1::timestamptz AS ts, $2::date AS d",
        Params().timestamptz_micros(Int64(0)).date_days(Int32(0)),
    )
    var row3 = res3.row(0)
    check(row3.timestamptz_micros("ts") == Int64(0), "epoch timestamptz")
    check(row3.date_days("d") == Int32(0), "epoch date")
    conn.close()


def case_null_vs_empty_over_libpq() raises:
    """NULL and the empty string arrive byte-identical; only the flag
    separates them -- the exact trap ``Row``'s docstring warns about."""
    var conn = Connection(_conninfo())
    var res = conn.query(
        "SELECT NULL::text AS n, ''::text AS e, 'x'::text AS v"
    )
    var row = res.row(0)
    check(row.is_null("n"), "server NULL flagged")
    check(not row.is_null("e"), "empty string not flagged NULL")
    check(row.opt_text("n").or_else("MISSING") == "MISSING", "NULL opt")
    check(row.opt_text("e").or_else("MISSING") == "", "empty opt passthrough")
    var msg = ""
    try:
        var _ = row.text("n")
    except err:
        msg = String(err)
    check(msg.find("is NULL") >= 0, "reading NULL raises with guidance")
    conn.close()


# ── transactions ──────────────────────────────────────────────────


def case_transaction_commit_rollback_savepoint() raises:
    """Begin/commit, begin/rollback, and a savepoint partial undo."""
    var conn = Connection(_conninfo())
    _ = conn.execute(
        "CREATE TEMP TABLE pg_temp.acc (amount int8)"
    )

    var tx = conn.begin()
    _ = tx.execute("INSERT INTO acc VALUES (10)")
    _ = tx.commit()
    check(
        conn.query("SELECT count(*) AS n FROM acc").row(0).int64("n")
        == Int64(1),
        "commit persists",
    )

    var tx2 = conn.begin()
    _ = tx2.execute("INSERT INTO acc VALUES (5)")
    _ = tx2.rollback()
    check(
        conn.query("SELECT count(*) AS n FROM acc").row(0).int64("n")
        == Int64(1),
        "rollback discards",
    )

    var tx3 = conn.begin()
    _ = tx3.execute("INSERT INTO acc VALUES (1)")
    _ = tx3.savepoint("s1")
    _ = tx3.execute("INSERT INTO acc VALUES (2)")
    _ = tx3.rollback_to("s1")
    _ = tx3.release("s1")
    _ = tx3.commit()
    check(
        conn.query("SELECT sum(amount) AS n FROM acc").row(0).int64("n")
        == Int64(11),
        "savepoint keeps the outer insert, drops the inner one",
    )
    conn.close()


# ── prepared statements ───────────────────────────────────────────


def case_prepare_and_reuse() raises:
    """Prepare once, execute with different params."""
    var conn = Connection(_conninfo())
    var stmt = conn.prepare("pg_live_by_v", "SELECT $1::int8 AS v")
    check(stmt.sql().find("$1") >= 0, "statement keeps its SQL")
    for i in range(3):
        var res = stmt.query(Params().int64(Int64(40 + i)))
        check(
            res.row(0).int64("v") == Int64(40 + i),
            "prepared param " + String(i),
        )
    _ = stmt.deallocate()
    conn.close()


# ── server-decided outcomes ───────────────────────────────────────


def case_sqlstate_integrity() raises:
    """A real unique violation surfaces as 23505, non-retryable."""
    var conn = Connection(_conninfo())
    _ = conn.execute(
        "CREATE TEMP TABLE pg_temp.u (id int8 PRIMARY KEY)"
    )
    _ = conn.execute("INSERT INTO u VALUES (1)")
    var state = ""
    try:
        _ = conn.execute("INSERT INTO u VALUES (1)")
    except err:
        state = sqlstate_of(String(err))
    check(state == "23505", "unique violation is 23505, got " + state)
    check(sqlstate_class(state) == "23", "integrity class")
    check(not is_retryable(state), "unique violation is not retryable")
    # The connection is fine after a statement error.
    check(
        conn.query("SELECT 1 AS ok").row(0).int64("ok") == Int64(1),
        "connection usable after a statement error",
    )
    conn.close()


def case_division_by_zero_maps() raises:
    var conn = Connection(_conninfo())
    var state = ""
    try:
        var _ = conn.query("SELECT 1/0")
    except err:
        state = sqlstate_of(String(err))
    check(state == "22012", "division by zero is 22012, got " + state)
    conn.close()


def case_statement_timeout_and_recovery() raises:
    """A fired timeout yields 57014 and the connection stays usable."""
    var conn = Connection(_conninfo())
    _ = conn.execute("SET statement_timeout = '60ms'")
    var state = ""
    try:
        var _ = conn.query("SELECT pg_sleep(1)")
    except err:
        state = sqlstate_of(String(err))
    check(state == "57014", "timeout is 57014, got " + state)
    check(not is_retryable(state), "cancel is not transaction-retryable")
    # The session survives a canceled statement.
    _ = conn.execute("RESET statement_timeout")
    check(
        conn.query("SELECT 1 AS ok").row(0).int64("ok") == Int64(1),
        "connection usable after a timeout",
    )
    conn.close()


def case_affected_rows() raises:
    """INSERT/UPDATE row counts land through ``affected_rows``."""
    var conn = Connection(_conninfo())
    _ = conn.execute("CREATE TEMP TABLE pg_temp.c (id int8)")
    var ins = conn.execute("INSERT INTO c SELECT generate_series(1, 7)")
    check(ins == 7, "INSERT affected 7, got " + String(ins))
    var upd = conn.execute("UPDATE c SET id = id WHERE id <= 3")
    check(upd == 3, "UPDATE affected 3, got " + String(upd))
    conn.close()


# ── main ──────────────────────────────────────────────────────────


def main() raises:
    var info = _conninfo()

    # Probe: an unreachable server is a SKIP, never a silent pass.
    try:
        var probe = Connection(info)
        probe.close()
    except e:
        print("SKIP: PostgreSQL unreachable at '" + info + "': " + String(e))
        return

    print()
    print("=== nova.orm.pg live libpq integration ===")
    print()

    case_refused_connection_maps_to_08001()
    case_connect_via_config()
    case_params_and_wire_types()
    case_null_vs_empty_over_libpq()
    case_transaction_commit_rollback_savepoint()
    case_prepare_and_reuse()
    case_sqlstate_integrity()
    case_division_by_zero_maps()
    case_statement_timeout_and_recovery()
    case_affected_rows()

    print()
    print("all nova.orm.pg live cases passed")
