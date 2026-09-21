# ── DatabaseDriver trait ─────────────────────────────────────────────
# Every database backend must implement this trait.  This is the
# Nova ORM equivalent of SQLAlchemy\'s ``dialect`` / DB‑API 2.0
# PEP‑249 interface.
#
# The row result type is ``PythonObject`` for maximum interop with
# the existing Python‑heavy Nova codebase.  Once Mojo gains a
# first‑class ``Row`` type with column‑name mapping, the return
# types can be tightened without changing the trait contract.

from std.python import PythonObject


trait DatabaseDriver:
    """Contract that every database backend must fulfil.

    Implementations currently expected:
        - ``SQLiteFFIDriver`` (libsqlite3 FFI — the ORM default today)
        - ``SQLiteDriver`` (delegates to the FFI driver; kept as a
          public name — the pool, the AsyncEngine sqlite backend and
          the Agent persistence layer open their own connections)
        - ``PostgresDriver`` (Python psycopg2 — today)
        - ``MySQLDriver`` (Python mysql.connector — today)
    """

    # ── Connection lifecycle ──────────────────────────────────────
    @staticmethod
    def connect(url: String) raises -> Self:
        """Open a connection to the database.

        The *url* follows SQLAlchemy's scheme:
            - ``sqlite:///path/to/db.sqlite``
            - ``postgresql://user:pass@host:port/dbname``
            - ``mysql://user:pass@host:port/dbname``
        """
        ...

    def close(mut self):
        """Release the underlying connection resources.

        Covenant: idempotent (safe to call multiple times) and never
        raises (backend errors are swallowed).  Implementations own
        their connection exclusively (or share it via Python reference
        counting).
        """
        ...

    # ── Execution ─────────────────────────────────────────────────
    def execute(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute a SQL statement and return a Cursor‑like result.

        Returns:
            A Python Cursor object whose ``lastrowid``,
            ``rowcount`` and ``description`` attributes are
            available for inspection.
        """
        ...

    def executemany(
        mut self, sql: String, seq_of_params: PythonObject
    ) raises -> PythonObject:
        """Execute the same SQL with many parameter sequences.

        Equivalent to Python ``cursor.executemany(sql, seq_of_params)``.
        More efficient than calling ``execute()`` in a loop — the
        SQL is parsed only once.

        Returns:
            The cursor after execution (``rowcount`` reflects
            total rows inserted).
        """
        ...

    def fetch_all(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute *sql* and return all rows as a list‑of‑tuples."""
        ...

    def fetch_one(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        """Execute *sql* and return the first row (or ``None``)."""
        ...

    # ── Transaction control ───────────────────────────────────────
    def begin(mut self) raises:
        """Start a new transaction."""
        ...

    def commit(mut self) raises:
        """Commit the current transaction."""
        ...

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        ...

    # ── Introspection ─────────────────────────────────────────────
    def last_row_id(mut self) raises -> Int:
        """Return the rowid of the last inserted row."""
        ...

    def row_count(mut self) raises -> Int:
        """Return the number of rows affected by the last operation."""
        ...
