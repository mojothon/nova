# ── SQLiteDriver ────────────────────────────────────────────────────
# Concrete ``DatabaseDriver`` implementation: SQLite over libsqlite3.
#
# Delegates to ``SQLiteFFIDriver`` — the same raw-FFI driver the ORM
# uses by default — so this path no longer opens a Python ``sqlite3``
# connection. The struct name and the ``connect(url)`` surface are
# unchanged: it is exported from ``nova.orm`` and pinned by the test
# suite, so callers keep compiling and working.
#
# Connection URL format: ``sqlite:///path/to/db.sqlite``

from std.collections import List
from nova.orm.driver import DatabaseDriver
from nova.orm.rowvalue import DbValue, Row
from nova.orm.sqlite_ffi import SQLiteFFIDriver


struct SQLiteDriver(DatabaseDriver, Copyable, ImplicitlyCopyable):
    """SQLite driver — a thin delegation to the libsqlite3 FFI driver."""

    var _db_path: String
    var _inner: SQLiteFFIDriver

    def __init__(out self, db_path: String, inner: SQLiteFFIDriver):
        """Internal constructor — use ``connect()`` instead."""
        self._db_path = db_path
        self._inner = inner

    # ── Connection lifecycle ──────────────────────────────────────
    @staticmethod
    def connect(url: String) raises -> SQLiteDriver:
        """Parse a ``sqlite:///...`` URL and open a connection.

        Handles three URL forms::

            sqlite:///abs/path.db    -> /abs/path.db
            sqlite:///rel/path.db    -> ./rel/path.db  (relative)
            sqlite:///:memory:       -> :memory:

        WAL mode and foreign keys are enabled by ``SQLiteFFIDriver``,
        and there is no implicit transaction management (the driver
        owns BEGIN/COMMIT/ROLLBACK), matching the old ``isolation_level
        = None`` behaviour.
        """
        var db_path = _db_path_from_url(url)
        return SQLiteDriver(db_path, SQLiteFFIDriver.connect(url))

    def close(mut self):
        """Close the SQLite connection.

        Covenant: idempotent and never raises.  Ownership: *shared* —
        every copy sees the closed connection, same as before.
        """
        self._inner.close()

    # ── Execution ─────────────────────────────────────────────────
    def execute(mut self, sql: String, params: List[DbValue]) raises -> Int:
        """Execute SQL and return the rows it affected.

        A failed statement rolls the connection back before the error
        propagates, so the caller never gets a dirty connection back —
        the FFI driver raises without rolling back, so this wrap is
        what preserves the old behaviour.
        """
        try:
            return self._inner.execute(sql, params)
        except e:
            try:
                self._inner.rollback()
            except:
                pass  # nothing open to roll back
            raise e^

    def executemany(
        mut self, sql: String, seq_of_params: List[List[DbValue]]
    ) raises -> Int:
        """Execute the same SQL with many parameter lists.

        SQL is prepared once; the bind/step loop runs in Mojo.
        """
        return self._inner.executemany(sql, seq_of_params)

    def fetch_all(
        mut self, sql: String, params: List[DbValue]
    ) raises -> List[Row]:
        """Execute *sql* and return all rows."""
        return self._inner.fetch_all(sql, params)

    def fetch_one(mut self, sql: String, params: List[DbValue]) raises -> Row:
        """Execute *sql* and return the first row (empty if none)."""
        return self._inner.fetch_one(sql, params)

    # ── Transaction control ───────────────────────────────────────
    def begin(mut self) raises:
        """Explicit BEGIN TRANSACTION."""
        self._inner.begin()

    def commit(mut self) raises:
        """Commit the current transaction."""
        self._inner.commit()

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        self._inner.rollback()

    # ── Introspection ─────────────────────────────────────────────
    def last_row_id(mut self) raises -> Int:
        """Return the rowid of the last ``INSERT``."""
        return self._inner.last_row_id()

    def row_count(mut self) raises -> Int:
        """Return the number of rows changed by the last operation."""
        return self._inner.row_count()

    # ── Internal helpers ──────────────────────────────────────────
    def _db_path_ref(self) -> String:
        """Expose the database path for introspection."""
        return self._db_path


def _db_path_from_url(url: String) -> String:
    """``sqlite:///path`` → path, with relative paths normalised."""
    var db_path = url
    var prefix = "sqlite:///"
    if url.startswith(prefix):
        db_path = String(url[byte=prefix.byte_length():])
    if not db_path.startswith("/") and db_path != ":memory:":
        db_path = "./" + db_path
    return db_path
