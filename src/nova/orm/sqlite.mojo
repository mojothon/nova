# ── SQLiteDriver ────────────────────────────────────────────────────
# Concrete ``DatabaseDriver`` implementation backed by Python \'s
# ``sqlite3`` module.
#
# This can be swapped out for a pure‑Mojo FFI driver (e.g.
# ``ehsanmok/sqlite``) later — the ``DatabaseDriver`` trait
# contract ensures zero changes to the rest of the ORM.
#
# Connection URL format: ``sqlite:///path/to/db.sqlite``

from std.python import Python, PythonObject
from nova.orm.driver import DatabaseDriver


struct SQLiteDriver(DatabaseDriver, Copyable, ImplicitlyCopyable):
    """SQLite driver using Python sqlite3 interop."""

    var _db_path: String
    var _conn: PythonObject  # Python sqlite3.Connection
    var _last_cursor: PythonObject  # cursor from last execute()

    def __init__(out self, db_path: String, conn: PythonObject):
        """Internal constructor — use ``connect()`` instead."""
        self._db_path = db_path
        self._conn = conn
        self._last_cursor = PythonObject()

    # ── Connection lifecycle ──────────────────────────────────────
    @staticmethod
    def connect(url: String) raises -> SQLiteDriver:
        """Parse a ``sqlite:///...`` URL and open a connection.

        Handles three URL forms::

            sqlite:///abs/path.db    -> /abs/path.db
            sqlite:///rel/path.db    -> ./rel/path.db  (relative)
            sqlite:///:memory:       -> :memory:
        """
        var db_path = url
        var prefix = "sqlite:///"
        if url.startswith(prefix):
            var path_start = prefix.byte_length()
            # Build path byte‑by‑byte from StringSlice
            # (Mojo 1.0b2: direct slicing returns StringSlice, not String)
            var raw_slice = url[byte=path_start:]
            db_path = String(raw_slice)

        # Normalise relative paths
        if not db_path.startswith("/") and db_path != ":memory:":
            db_path = "./" + db_path

        var sqlite3 = Python.import_module("sqlite3")
        # isolation_level=None disables Python's implicit transaction
        # management so the driver has full control over BEGIN/COMMIT/ROLLBACK.
        var conn = sqlite3.connect(db_path, timeout=5.0, isolation_level=None)
        # Enable WAL mode for better concurrent read/write
        _ = conn.execute("PRAGMA journal_mode=WAL")
        _ = conn.execute("PRAGMA foreign_keys=ON")

        return SQLiteDriver(db_path, conn)

    def close(mut self):
        """Close the SQLite connection.

        Covenant: idempotent (Python ``sqlite3`` tolerates repeated
        ``close()``) and never raises.  Ownership: *borrowed/shared* —
        all copies share the same Python ``sqlite3`` connection.
        """
        try:
            _ = self._conn.close()
        except:
            pass

    # ── Execution ─────────────────────────────────────────────────
    def execute(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute SQL and return the cursor."""
        var cursor = self._conn.cursor()
        try:
            _ = cursor.execute(sql, params)
            self._last_cursor = cursor
            return cursor
        except e:
            # Critical fix: roll back immediately on failure to avoid a dirty connection
            try:
                _ = self._conn.rollback()
            except:
                pass  # ignore rollback failure silently
            raise e^   # re-raise so the caller sees the original error

    def executemany(
        mut self, sql: String, seq_of_params: PythonObject
    ) raises -> PythonObject:
        """Execute the same SQL with many parameter sequences.

        Uses ``cursor.executemany()`` — SQL is parsed once,
        parameters are bound in a tight C loop.
        """
        var cursor = self._conn.cursor()
        _ = cursor.executemany(sql, seq_of_params)
        self._last_cursor = cursor
        return cursor

    def fetch_all(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute *sql* and return all rows."""
        var cursor = self._conn.cursor()
        _ = cursor.execute(sql, params)
        return cursor.fetchall()

    def fetch_one(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute *sql* and return one row (or ``None``)."""
        var cursor = self._conn.cursor()
        _ = cursor.execute(sql, params)
        return cursor.fetchone()

    # ── Transaction control ───────────────────────────────────────
    def begin(mut self) raises:
        """Explicit BEGIN TRANSACTION."""
        _ = self._conn.execute("BEGIN")

    def commit(mut self) raises:
        """Commit the current transaction."""
        _ = self._conn.commit()

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        _ = self._conn.rollback()

    # ── Introspection ─────────────────────────────────────────────
    def last_row_id(mut self) raises -> Int:
        """Return the rowid of the last ``INSERT``."""
        var cursor = self._conn.cursor()
        _ = cursor.execute("SELECT last_insert_rowid()")
        var row = cursor.fetchone()
        return Int(py=row[0])

    def row_count(mut self) raises -> Int:
        """Return the number of rows changed by the last operation."""
        return Int(py=self._last_cursor.rowcount)

    # ── Internal helpers ──────────────────────────────────────────
    def _db_path_ref(self) -> String:
        """Expose the database path for introspection."""
        return self._db_path
