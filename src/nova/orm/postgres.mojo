# ── PostgresDriver ────────────────────────────────────────────────────
# Concrete ``DatabaseDriver`` implementation backed by Python's
# ``psycopg2`` (PostgreSQL adapter).
#
# Proves that the ``DatabaseDriver`` trait is truly multi‑backend —
# swap ``SQLiteDriver`` for ``PostgresDriver`` with zero changes
# to ``Engine``, ``Query``, or ``Session``.  The trait contract
# handles everything.
#
# Connection URL format::
#
#     postgresql://user:password@host:port/dbname
#     postgresql://user:password@host/dbname      (port defaults to 5432)
#     postgresql://user:password@/dbname           (unix socket)
#
# Prerequisites::
#
#     pip install psycopg2-binary
#
# Usage::
#
#     from nova.orm.postgres import PostgresDriver
#     from nova.orm.engine import Engine
#
#     var driver = PostgresDriver.connect(
#         "postgresql://user:pass@localhost:5432/mydb"
#     )
#     var engine = Engine(driver)
#     engine.create_all[User]()
#     engine.save(user)
#     driver.close()

from std.collections import List
from std.ffi import external_call
from std.python import Python, PythonObject
from nova.core.optional_deps import require_python_module
from nova.orm.driver import DatabaseDriver
from nova.orm.pyparams import params_to_python, rows_from_cursor
from nova.orm.rowvalue import DbValue, Row


struct PostgresDriver(DatabaseDriver, Copyable, ImplicitlyCopyable):
    """PostgreSQL driver using Python psycopg2 interop."""

    var _db_url: String
    var _conn: PythonObject       # Python psycopg2 connection
    var _last_cursor: PythonObject
    var _last_row_id: Int         # cached lastrowid

    def __init__(
        out self, db_url: String, conn: PythonObject
    ):
        """Internal constructor — use ``connect()`` instead."""
        self._db_url = db_url
        self._conn = conn
        self._last_cursor = PythonObject()
        self._last_row_id = 0

    # ── Connection lifecycle ──────────────────────────────────────

    @staticmethod
    def connect(url: String) raises -> PostgresDriver:
        """Open a connection from a URL **or** a libpq conninfo string.

        Both standard forms pass straight through to ``psycopg2``, which
        parses them with libpq's own rules::

            postgresql://user:password@host:port/dbname
            host=/var/run/postgresql dbname=app user=svc

        The conninfo form is not a courtesy — it is the only way to reach
        a peer-auth unix socket (``host=/var/run/postgresql``) or a
        non-default socket directory, neither of which a URL can express.
        A URL with a password is the wrong tool for peer auth: TCP
        ``user=rontom`` gets ``fe_sendauth: no password supplied`` even
        though ``psql`` as the same OS user connects fine, because peer
        authentication only applies to local sockets.

        Auto‑commits are disabled so that transactions are
        explicit — matching the ``DatabaseDriver`` contract.
        """
        var conn_str = url

        var psycopg2 = require_python_module(
        "psycopg2",
        "the PostgreSQL ORM backend",
        "pip install psycopg2-binary (or: pixi add psycopg2-binary)",
    )
        var conn = psycopg2.connect(conn_str)
        # Disable autocommit — transactions are explicit
        conn.autocommit = False

        return PostgresDriver(url, conn)

    def close(mut self):
        """Close the PostgreSQL connection.

        Covenant: idempotent (``psycopg2`` tolerates repeated
        ``close()``) and never raises.  Ownership: *borrowed/shared* —
        all copies share the same Python connection.
        """
        try:
            _ = self._conn.close()
        except:
            pass

    # ── Execution ─────────────────────────────────────────────────

    def execute(mut self, sql: String, params: List[DbValue]) raises -> Int:
        """Execute SQL and return the cursor.

        Uses ``%s``‑style placeholders by converting ``?`` → ``%s``
        so that SQL authored for SQLite works unchanged.  This is
        transparent to callers — ``Engine`` and ``Query`` always
        emit ``?`` placeholders.
        """
        var pg_sql = _sqlite_to_pg_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(pg_sql, params_to_python(params))
        self._last_cursor = cursor
        return Int(py=cursor.rowcount)

    def executemany(
        mut self, sql: String, seq_of_params: List[List[DbValue]]
    ) raises -> Int:
        """Execute the same SQL with many parameter sequences.

        Translates ``?`` → ``%s`` placeholders, then calls
        ``cursor.executemany()`` for batch INSERT.
        """
        var pg_sql = _sqlite_to_pg_placeholders(sql)
        var cursor = self._conn.cursor()
        var seq = Python.list()
        for i in range(len(seq_of_params)):
            _ = seq.append(params_to_python(seq_of_params[i]))
        _ = cursor.executemany(pg_sql, seq)
        self._last_cursor = cursor
        return Int(py=cursor.rowcount)

    def fetch_all(
        mut self, sql: String, params: List[DbValue]
    ) raises -> List[Row]:
        """Execute *sql* and return all rows."""
        var pg_sql = _sqlite_to_pg_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(pg_sql, params_to_python(params))
        self._last_cursor = cursor
        return rows_from_cursor(cursor)

    def fetch_one(
        mut self, sql: String, params: List[DbValue]
    ) raises -> Row:
        """Execute *sql* and return one row (or ``None``)."""
        var pg_sql = _sqlite_to_pg_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(pg_sql, params_to_python(params))
        self._last_cursor = cursor
        var rows = rows_from_cursor(cursor)
        if len(rows) == 0:
            return Row()
        return rows.pop(0)

    # ── Transaction control ───────────────────────────────────────

    def begin(mut self) raises:
        """Explicit BEGIN — starts a new transaction block.

        Because ``autocommit`` is disabled, every statement
        implicitly starts a transaction.  This method provides
        an explicit savepoint‑style boundary for nested usage.
        """
        _ = self._conn.cursor().execute("SAVEPOINT nova_begin")

    def commit(mut self) raises:
        """Commit the current transaction."""
        _ = self._conn.commit()

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        _ = self._conn.rollback()

    # ── Introspection ─────────────────────────────────────────────

    def last_row_id(mut self) raises -> Int:
        """Return the id of the last ``INSERT``.

        Uses the cached ``_last_row_id`` which is populated by
        the ``INSERT ... RETURNING id`` pattern in ``Engine.save()``.
        Falls back to ``cursor.lastrowid`` for psycopg2‑native
        sequences.
        """
        if self._last_row_id > 0:
            var rid = self._last_row_id
            self._last_row_id = 0
            return rid

        # Fallback: psycopg2 cursor attribute
        # Note: this only works for single‑row INSERTs with a
        # RETURNING clause or an auto‑increment column backed
        # by a SEQUENCE.
        if hasattr_cursor(self._last_cursor, "lastrowid"):
            var lastrowid = self._last_cursor.lastrowid
            if not _is_py_none(lastrowid):
                return Int(py=lastrowid)
        return 0

    def row_count(mut self) raises -> Int:
        """Return the number of rows changed by the last operation."""
        return Int(py=self._last_cursor.rowcount)

    # ── Internal helpers ──────────────────────────────────────────

    def _db_url_ref(self) -> String:
        """Expose the connection URL for introspection."""
        return self._db_url

    def _fetch_last_id(mut self, table: String) raises:
        """Capture the last inserted id via PostgreSQL SERIAL sequence.

        Called after INSERT statements by ``Engine.save()`` when
        the INSERT does not include a RETURNING clause.
        """
        var cursor = self._conn.cursor()
        var seq_name = table + "_id_seq"
        var params = Python.list()
        _ = params.append(seq_name)
        _ = cursor.execute("SELECT currval(%s)", params)
        var row = cursor.fetchone()
        if not _is_py_none(row):
            self._last_row_id = Int(py=row[0])


# ── Placeholder translation ──────────────────────────────────────────
# SQLite uses ``?`` placeholders; psycopg2 uses ``%s``.  ``Engine``
# and ``Query`` always emit ``?``, so we translate on the fly.
# This is invisible to all ORM consumers.


def _sqlite_to_pg_placeholders(sql: String) raises -> String:
    """Replace ``?`` placeholders with ``%s`` for psycopg2.

    Handles the simple (and most common) case.  Does NOT handle
    ``?`` inside string literals — the ORM never generates those.
    """
    var pg_sql = PythonObject(sql).replace("?", "%s")
    return String(pg_sql)


# ── Cursor helper ────────────────────────────────────────────────────


def hasattr_cursor(cursor: PythonObject, attr: String) raises -> Bool:
    """Check whether a psycopg2 cursor has a given attribute.

    ``hasattr`` is a builtin, so asking costs one call on a module we
    already hold — not a ``Python.evaluate`` source compile per call.
    """
    var builtins = Python.import_module("builtins")
    return Int(py=Python.int(builtins.hasattr(cursor, attr))) == 1


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None`` (``Py_IsNone``, no source compile).

    ``None`` is a singleton, so the C API answers by identity. Cheaper
    than compiling ``lambda o: int(o is None)`` on every call, and it
    does not depend on what ``bool(obj)`` happens to mean for the object.
    """
    return Int(external_call["Py_IsNone", Int32](obj)) != 0
