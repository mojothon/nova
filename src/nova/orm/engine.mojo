# ── Engine ───────────────────────────────────────────────────────────
# The central database access point in Nova ORM.
#
# ``Engine`` wraps a SQLite driver and provides compile‑time DDL
# generation, CRUD operations, and schema‑aware query building.
#
# The default SQLite driver is the FFI one (``SQLiteFFIDriver``, direct
# libsqlite3 calls — no Python ``sqlite3`` module involved).  Copying an
# Engine shares the connection: the handle lives behind an
# ``ArcPointer``, so every copy sees the same transaction, ``rowcount``
# and ``lastrowid`` — the semantics the ORM was built on.
#
# Usage::
#
#     var engine = Engine.connect("sqlite:///myapp.db")
#     engine.create_all[User, Post]()
#     engine.save(user)

from std.python import Python, PythonObject
from std.time import perf_counter_ns
from nova.core.datetime import now_local_isoformat_naive
from nova.orm.driver import DatabaseDriver
from nova.orm.pyparams import params_to_python, value_to_dbvalue
from nova.orm.rowvalue import DbValue, Row
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.model import (
    NovaModel,
    comptime_column_defs,
    comptime_column_names,
    comptime_all_column_names,
)


struct Engine[
    D: DatabaseDriver & ImplicitlyCopyable & Deinitable = SQLiteFFIDriver
](Copyable, ImplicitlyCopyable):
    """Database engine backed by a concrete ``DatabaseDriver``.

    ``D`` defaults to ``SQLiteFFIDriver`` (raw libsqlite3, no Python
    ``sqlite3`` involved), so programs using the ORM must be linked with
    ``-Xlinker -lsqlite3``.  Any other conforming driver — the Python
    ``SQLiteDriver``, ``PostgresDriver`` (psycopg2) or ``MySQLDriver``
    (mysql.connector) — can be passed to the constructor and is inferred::

        var e = Engine.connect("sqlite:///app.db")        # FFI SQLite
        var p = Engine(SQLiteDriver.connect("sqlite:///app.db"))
        var g = Engine(PostgresDriver.connect("postgresql://..."))
    """

    var driver: Self.D
    var profiler: PythonObject   # profiler sink dict ({"logs": [...], ...}) or None
    var profiling: Bool          # True while an ORM profiler is attached

    def __init__(out self, driver: Self.D) raises:
        """Create an Engine with the given driver.

        The driver is copied, and copies of a driver share the
        underlying connection handle, so the Engine and the original see
        one connection and one transaction.
        """
        self.driver = driver.copy()
        self.profiler = PythonObject(None)
        self.profiling = False

    @staticmethod
    def connect(url: String) raises -> Engine[Self.D]:
        """Create an Engine by connecting to a database.

        ``url`` format: ``sqlite:///path/to/db.sqlite``

        Opens through the driver behind ``Self.D`` — libsqlite3 (FFI)
        by default, so programs using the ORM must be linked with
        ``-Xlinker -lsqlite3``.
        """
        var d = Self.D.connect(url)
        return Engine[Self.D](d)

    # ── Identifier quoting helpers ────────────────────────────────

    @staticmethod
    def _quote_ident(name: String) raises -> String:
        """Double‑quote a SQLite identifier (table or column).

        SQLite standard quoting uses \"identifier" — required
        when names contain spaces, special characters, or match
        reserved words like ``order``, ``group``, ``select``.

        Embedded double‑quotes are escaped by doubling, per SQLite
        quoting rules: ``a"b`` → ``"a""b"``.
        """
        var escaped = PythonObject(name).replace('"', '""')
        return '"' + String(escaped) + '"'

    @staticmethod
    def _quote_idents(py_names: PythonObject) raises -> PythonObject:
        """Return a Python list of double‑quoted identifiers.

        Embedded double‑quotes are escaped by doubling, consistent
        with ``_quote_ident``.
        """
        var q = Python.list()
        var n = len(py_names)
        for i in range(n):
            var raw_name = py_names[i]
            var escaped = raw_name.replace('"', '""')
            var qname = '"' + String(escaped) + '"'
            _ = q.append(qname)
        return q

    # ── Schema DDL ────────────────────────────────────────────────

    def create_table[T: NovaModel](mut self) raises:
        """Create the table for *T* if it does not already exist."""
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var col_defs = comptime_column_defs[T]()
        var sql = (
            "CREATE TABLE IF NOT EXISTS " + qtable
            + " (" + col_defs + ")"
        )
        _ = self._exec(sql, List[DbValue]())

    def create_table_with_fks[T: NovaModel](
        mut self, foreign_keys: PythonObject
    ) raises:
        """Create the table for *T* with explicit foreign-key constraints.

        ``foreign_keys`` is a Python list of FK constraint strings::

            var fks = Python.list()
            fks.append("FOREIGN KEY (user_id) REFERENCES users(id)")
            engine.create_table_with_fks[Post](fks)
        """
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var col_defs = comptime_column_defs[T]()

        var sql_parts = Python.list()
        _ = sql_parts.append(col_defs)
        for i in range(len(foreign_keys)):
            _ = sql_parts.append(", " + String(foreign_keys[i]))

        var sep = PythonObject("")
        var full_defs = sep.join(sql_parts)

        var sql = (
            "CREATE TABLE IF NOT EXISTS " + qtable
            + " (" + String(full_defs) + ")"
        )
        _ = self._exec(sql, List[DbValue]())

    def create_all[*Ts: NovaModel](mut self) raises:
        """Create tables for every model listed.

        Expands at compile time via ``comptime for``::

            engine.create_all[User, Post, Comment]()
        """
        comptime for i in range(len(Ts)):
            self.create_table[Ts[i]]()

    def drop_table[T: NovaModel](mut self) raises:
        """Drop the table for *T* (use with caution!)."""
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var sql = "DROP TABLE IF EXISTS " + qtable
        _ = self._exec(sql, List[DbValue]())

    # ── CRUD operations ───────────────────────────────────────────

    def save[T: NovaModel](mut self, model: T) raises -> Int:
        """Persist *model* and return the auto‑increment id."""
        var py_col_names = T.columns()
        var col_values = model.values()

        var q_col_names = Engine[Self.D]._quote_idents(py_col_names)

        var n_cols = len(py_col_names)
        var py_placeholders = Python.list()
        for _ in range(n_cols):
            _ = py_placeholders.append("?")

        var sep = PythonObject(", ")
        var cols_str_py = sep.join(q_col_names)
        var ph_str_py = sep.join(py_placeholders)
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)

        var sql_template = PythonObject(
            "INSERT INTO {} ({}) VALUES ({})"
        )
        var sql_py = sql_template.format(qtable, cols_str_py, ph_str_py)

        # A model reports its values as Python objects; the driver wants
        # DbValue.  Converted once per save, here at the boundary.
        var params = List[DbValue]()
        for i in range(len(col_values)):
            _ = params.append(value_to_dbvalue(col_values[i]))
        _ = self._exec(String(sql_py), params)
        var last_id = self.driver.last_row_id()
        return last_id

    def batch_save[T: NovaModel](mut self, models: PythonObject) raises -> Int:
        """Persist multiple models via ``executemany`` for better throughput.

        Args:
            models: Python list of ``NovaModel`` instances.

        Returns:
            Number of rows inserted.
        """
        var py_col_names = T.columns()
        var n_cols = len(py_col_names)
        var q_col_names = Engine[Self.D]._quote_idents(py_col_names)

        # Build placeholder list once: (?, ?, ...)
        var py_placeholders = Python.list()
        for _ in range(n_cols):
            _ = py_placeholders.append("?")

        var sep = PythonObject(", ")
        var cols_str_py = sep.join(q_col_names)
        var ph_str_py = sep.join(py_placeholders)
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)

        var sql_template = PythonObject(
            "INSERT INTO {} ({}) VALUES ({})"
        )
        var sql_py = sql_template.format(qtable, cols_str_py, ph_str_py)

        # Collect values from each model into a list of parameter lists
        var all_values = List[List[DbValue]]()
        for i in range(len(models)):
            var model = models[i]
            var values = model.values()
            var row = List[DbValue]()
            for j in range(len(values)):
                _ = row.append(value_to_dbvalue(values[j]))
            _ = all_values.append(row)

        # executemany — single transaction, single SQL parse
        _ = self._exec_many(String(sql_py), all_values)
        return self.driver.row_count()

    def find_all[T: NovaModel](mut self) raises -> List[Row]:
        """Return every row of the table, in the model's column order."""
        var py_cols = comptime_all_column_names[T]()
        var q_cols = Engine[Self.D]._quote_idents(py_cols)
        var sep = PythonObject(", ")
        var cols_str_py = sep.join(q_cols)
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)

        var sql_template = PythonObject("SELECT {} FROM {}")
        var sql_py = sql_template.format(cols_str_py, qtable)

        return self._fetch_all(String(sql_py), List[DbValue]())

    def find_by_id[T: NovaModel](mut self, id: Int) raises -> Row:
        """Look up a single row by primary‑key id.

        An id with no row behind it gives an empty row — ``len(row) == 0``
        — so a caller cannot read a row it did not get.
        """
        var py_cols = comptime_all_column_names[T]()
        var q_cols = Engine[Self.D]._quote_idents(py_cols)
        var sep = PythonObject(", ")
        var cols_str_py = sep.join(q_cols)
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var id_col = T.id_column()
        var qid_col = Engine[Self.D]._quote_ident(id_col)

        var sql_template = PythonObject(
            "SELECT {} FROM {} WHERE {} = ?"
        )
        var sql_py = sql_template.format(cols_str_py, qtable, qid_col)

        var params = List[DbValue]()
        _ = params.append(DbValue.integer(Int64(id)))
        return self._fetch_one(String(sql_py), params)

    def delete_by_id[T: NovaModel](mut self, id: Int) raises -> Int:
        """Delete a row by primary‑key id."""
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var id_col = T.id_column()
        var qid_col = Engine[Self.D]._quote_ident(id_col)

        var sql_template = PythonObject("DELETE FROM {} WHERE {} = ?")
        var sql_py = sql_template.format(qtable, qid_col)

        var params = List[DbValue]()
        _ = params.append(DbValue.integer(Int64(id)))
        _ = self._exec(String(sql_py), params)
        return self.driver.row_count()

    # ── Count ─────────────────────────────────────────────────────

    def count[T: NovaModel](mut self) raises -> Int:
        """Return the total number of rows in the table."""
        var table = T.table_name()
        var qtable = Engine[Self.D]._quote_ident(table)
        var sql_py = PythonObject("SELECT COUNT(*) FROM {}").format(qtable)
        var row = self._fetch_one(String(sql_py), List[DbValue]())
        return row[0].as_int()

    # ── Profiling ─────────────────────────────────────────────────

    @staticmethod
    def _now_ms() raises -> Float64:
        """Monotonic wall-clock milliseconds via ``perf_counter_ns``."""
        return Float64(perf_counter_ns()) / 1_000_000.0

    def _record_query(
        mut self,
        sql: String,
        params: List[DbValue],
        duration_ms: Float64,
        row_count: Int,
    ) raises:
        """Record one executed SQL statement when profiling is active.

        Appends a dict to the shared ``"logs"`` list of the attached
        profiler sink — the same list the DevTools ORM log reads.  The
        log is Python, so the parameters are converted here, at the
        edge; the statement itself got this far as Mojo values.
        """
        if not self.profiling:
            return
        var entry = Python.dict()
        _ = entry.__setitem__("sql", value=PythonObject(sql))
        _ = entry.__setitem__("params", value=params_to_python(params))
        _ = entry.__setitem__("duration_ms", value=Python.float(duration_ms))
        _ = entry.__setitem__("row_count", value=Python.int(row_count))
        _ = entry.__setitem__(
            "timestamp", value=PythonObject(now_local_isoformat_naive())
        )
        _ = self.profiler["logs"].append(entry)

    def enable_profiling(mut self, sink: PythonObject) raises:
        """Attach a profiler sink: a Python dict with a ``"logs"`` list.

        While attached, every SQL statement executed through this
        Engine is timed and appended to ``sink["logs"]``.
        """
        self.profiler = sink
        self.profiling = True

    def disable_profiling(mut self) raises:
        """Detach the profiler; queries stop being recorded."""
        self.profiler = PythonObject(None)
        self.profiling = False

    def _exec(mut self, sql: String, params: List[DbValue]) raises -> Int:
        """Execute a statement, timing and recording it when profiling."""
        var start_ms = Engine._now_ms()
        var result = self.driver.execute(sql, params)
        var dur = Engine._now_ms() - start_ms
        self._record_query(sql, params, dur, self.driver.row_count())
        return result

    def _exec_many(
        mut self, sql: String, seq: List[List[DbValue]]
    ) raises -> Int:
        """Run ``executemany``, timing and recording it when profiling."""
        var start_ms = Engine._now_ms()
        var result = self.driver.executemany(sql, seq)
        var dur = Engine._now_ms() - start_ms
        # The log holds one entry per statement, so the first row's
        # parameters stand in for the batch.
        var sample = List[DbValue]()
        if len(seq) > 0:
            sample = seq[0].copy()
        self._record_query(sql, sample, dur, self.driver.row_count())
        return result

    def _fetch_all(
        mut self, sql: String, params: List[DbValue]
    ) raises -> List[Row]:
        """Fetch all rows, timing and recording the query when profiling."""
        var start_ms = Engine._now_ms()
        var rows = self.driver.fetch_all(sql, params)
        var dur = Engine._now_ms() - start_ms
        self._record_query(sql, params, dur, len(rows))
        return rows^

    def _fetch_one(mut self, sql: String, params: List[DbValue]) raises -> Row:
        """Fetch one row, timing and recording the query when profiling."""
        var start_ms = Engine._now_ms()
        var row = self.driver.fetch_one(sql, params)
        var dur = Engine._now_ms() - start_ms
        self._record_query(sql, params, dur, 0 if len(row) == 0 else 1)
        return row^

    # ── Lifecycle ─────────────────────────────────────────────────

    def close(mut self):
        """Close the underlying driver connection.

        Covenant: idempotent (delegates to the driver, whose ``close()``
        is idempotent) and never raises.  Ownership: *borrowed/shared* —
        copies of this ``Engine`` share the same Python driver
        connection (reference counting).
        """
        self.driver.close()
