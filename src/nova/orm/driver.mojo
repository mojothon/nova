# ── DatabaseDriver trait ─────────────────────────────────────────────
# Every database backend must implement this trait.  This is the
# Nova ORM equivalent of SQLAlchemy\'s ``dialect`` / DB‑API 2.0
# PEP‑249 interface.
#
# Rows cross the boundary as ``Row`` / ``DbValue`` (see rowvalue.mojo)
# instead of Python objects: each driver decides a cell's kind where it
# already knows it, so a fetch needs no Python at all on the SQLite path,
# and a caller never re-parses text to read a number. The two backends
# that still reach Python — PostgreSQL and MySQL — do that conversion
# once, inside the driver, rather than leaving it to every caller.

from std.collections import List

from nova.orm.rowvalue import DbValue, Row


trait DatabaseDriver:
    """Contract that every database backend must fulfil.

    Implementations currently expected:
        - ``SQLiteFFIDriver`` (libsqlite3 FFI — the ORM default today)
        - ``SQLiteDriver`` (delegates to the FFI driver; kept as a
          public name — the pool, the AsyncEngine sqlite backend and
          the Agent persistence layer open their own connections)
        - ``PostgresDriver`` (Python psycopg2 — converts to ``Row`` at
          the boundary. The pure-Mojo libpq client in ``nova.orm.pg`` is
          a separate connection/results layer and does not implement
          this trait)
        - ``MySQLDriver`` (Python mysql.connector — converts to ``Row``
          at the boundary. With ``PostgresDriver`` these are the two
          backends still on the Python side, there being no pure-Mojo
          MySQL client)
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
    def execute(mut self, sql: String, params: List[DbValue]) raises -> Int:
        """Execute a SQL statement and return the rows it affected.

        The inserted row id is not part of the result — `last_row_id`
        is a separate call, and keeping it out of the return value is
        what lets the whole path stay off the Python side.
        """
        ...

    def executemany(
        mut self, sql: String, seq_of_params: List[List[DbValue]]
    ) raises -> Int:
        """Execute the same SQL once per parameter list.

        Cheaper than `execute` in a loop: the statement is prepared
        once and rebound per row.  Returns the total rows affected.
        """
        ...

    def fetch_all(
        mut self, sql: String, params: List[DbValue]
    ) raises -> List[Row]:
        """Execute *sql* and return every row, in result order."""
        ...

    def fetch_one(
        mut self, sql: String, params: List[DbValue]
    ) raises -> Row:
        """Execute *sql* and return the first row.

        A query that matches nothing gives an empty row —
        ``len(row) == 0`` — rather than a null, so that a caller
        cannot read a row it did not get.
        """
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
