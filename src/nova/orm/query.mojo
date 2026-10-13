# ── QueryBuilder ─────────────────────────────────────────────────────
# Type‑safe, composable query builder for Nova ORM.
#
# ``Query[T]`` is parameterised on a ``NovaModel``-implementing
# struct so that column names are known at compile time.
#
# Two usage modes — standalone (pass engine explicitly) and
# session‑bound (engine injected automatically)::
#
#     # Standalone (use all_with / first_with / count_with)
#     var q = Query[User]()
#     q.filter_eq("role", "admin")
#     var rows = q.all_with(engine)
#
#     # Session‑bound (assign to var for chaining)
#     var q = session.query[User]()
#     q.filter_eq("role", "admin")
#     q.order_by("name")
#     q.limit(10)
#     var rows = q.all()               # engine auto‑injected

from std.python import Python, PythonObject
from nova.orm.model import NovaModel, comptime_all_column_names
from std.collections import Optional
from nova.orm.driver import DatabaseDriver
from nova.orm.engine import Engine
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.pyparams import params_from_python
from nova.orm.rowvalue import DbValue, Row


# ── Identifier quoting helper ────────────────────────────────────────
# Module‑level free function so it does not require inferring the
# generic ``T`` parameter of ``Query[T]``.


def _quote_ident(name: String) raises -> String:
    """Double‑quote an identifier (table or column name).

    Protects against SQL reserved‑word collisions (e.g. a column
    named ``"order"`` or ``"group"``).  Embedded double‑quotes
    are escaped by doubling per SQLite rules.
    """
    var escaped = PythonObject(name).replace('"', '""')
    return '"' + String(escaped) + '"'


struct Query[
    T: NovaModel,
    D: DatabaseDriver & ImplicitlyCopyable & Deinitable = SQLiteFFIDriver,
](Copyable, ImplicitlyCopyable):
    """Compile‑time‑aware query builder for model *T*.

    When bound to an engine (via ``bind()`` or ``Session.query()``),
    execution methods ``all()``, ``first()``, and ``count()`` can be
    called without passing an engine explicitly.
    Assign to a ``var`` before chaining::

        var q = session.query[User]()
        q.filter_eq("role", "admin")
        var rows = q.all()

    Standalone (unbound) usage still requires an explicit engine::

        Query[User]().filter_eq("role", "admin").all(engine)

    **New in V1.0**: OR conditions, GROUP BY/HAVING, partial column
    selection, bulk UPDATE/DELETE via Query, ``exists()``, and raw
    WHERE fragments.
    """

    var _filter_cols: PythonObject   # Python list of column names
    var _filter_ops: PythonObject    # Python list of operators
    var _filter_vals: PythonObject   # Python list of values
    var _filter_joins: PythonObject  # Python list of "AND" / "OR"
    var _select_cols: PythonObject   # Python list of column names (empty = *)
    var _order_cols: PythonObject    # Python list of column names
    var _order_descs: PythonObject   # Python list of 0/1 ints
    var _group_cols: PythonObject    # Python list of GROUP BY columns
    var _having_clause: PythonObject # HAVING SQL string
    var _having_params: PythonObject # HAVING parameter list
    var _limit_value: Int            # 0 = no limit
    var _offset_value: Int           # 0 = no offset
    var _engine: Optional[Engine[Self.D]]   # bound engine (None if unbound)
    var _has_engine: Bool            # ``True`` when engine is bound

    def __init__(out self) raises:
        self._filter_cols = Python.list()
        self._filter_ops = Python.list()
        self._filter_vals = Python.list()
        self._filter_joins = Python.list()
        self._select_cols = Python.list()
        self._order_cols = Python.list()
        self._order_descs = Python.list()
        self._group_cols = Python.list()
        self._having_clause = PythonObject("")
        self._having_params = Python.list()
        self._limit_value = 0
        self._offset_value = 0
        # Placeholder — MUST call ``bind()`` before using engine‑less
        # execution methods (``all()``, ``first()``, ``count()``).
        self._engine = Optional[Engine[Self.D]]()
        self._has_engine = False

    # ── Table name helper ─────────────────────────────────────────

    def _quote_table(self) raises -> String:
        """Return the double‑quoted table name for this query's model."""
        return _quote_ident(Self.T.table_name())

    # ------------------------------------------------------------------
    # AND filter methods (existing, backward‑compatible)
    # ------------------------------------------------------------------

    def _add_filter(mut self, column: String, op: String, value: PythonObject) raises:
        """Internal: append a filter condition."""
        _ = self._filter_cols.append(String(column))
        _ = self._filter_ops.append(String(op))
        _ = self._filter_vals.append(value)
        # First condition has no join; subsequent AND ones get "AND".
        # OR conditions override via ``_add_or_filter``.
        if len(self._filter_joins) > 0:
            _ = self._filter_joins.append("AND")

    def _add_or_filter(mut self, column: String, op: String, value: PythonObject) raises:
        """Internal: append an OR‑joined filter condition."""
        _ = self._filter_cols.append(String(column))
        _ = self._filter_ops.append(String(op))
        _ = self._filter_vals.append(value)
        _ = self._filter_joins.append("OR")

    # ── AND filter methods ────────────────────────────────────────

    def filter_eq(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, "=", value)

    def filter_neq(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, "!=", value)

    def filter_gt(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, ">", value)

    def filter_lt(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, "<", value)

    def filter_gte(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, ">=", value)

    def filter_lte(mut self, column: String, value: PythonObject) raises:
        self._add_filter(column, "<=", value)

    def filter_in(mut self, column: String, values: PythonObject) raises:
        self._add_filter(column, "IN", values)

    def filter_like(mut self, column: String, pattern: String) raises:
        self._add_filter(column, "LIKE", pattern)

    # ── OR filter methods (new) ────────────────────────────────────

    def or_filter_eq(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, "=", value)

    def or_filter_neq(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, "!=", value)

    def or_filter_gt(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, ">", value)

    def or_filter_lt(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, "<", value)

    def or_filter_gte(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, ">=", value)

    def or_filter_lte(mut self, column: String, value: PythonObject) raises:
        self._add_or_filter(column, "<=", value)

    def or_filter_in(mut self, column: String, values: PythonObject) raises:
        self._add_or_filter(column, "IN", values)

    def or_filter_like(mut self, column: String, pattern: String) raises:
        self._add_or_filter(column, "LIKE", pattern)

    # ── Convenience filters ───────────────────────────────────────

    def filter_between(
        mut self, column: String, low: PythonObject, high: PythonObject
    ) raises:
        """Shortcut: ``col >= low AND col <= high``."""
        self._add_filter(column, ">=", low)
        self._add_filter(column, "<=", high)

    def filter_raw(mut self, condition: String, params: PythonObject) raises:
        """Inject a raw SQL WHERE fragment with its own parameter list.

        Args:
            condition: Raw SQL fragment (e.g. ``"created_at > ?"``).
            params:   Python list of parameter values.

        Example::

            q.filter_raw("created_at > datetime('now', '-7 days')", Python.list())
        """
        _ = self._filter_cols.append(String(condition))
        _ = self._filter_ops.append("RAW")
        _ = self._filter_vals.append(params)
        if len(self._filter_joins) > 0:
            _ = self._filter_joins.append("AND")

    # ── Column selection ──────────────────────────────────────────

    def select_col(mut self, column: String) raises:
        """Add a column to the SELECT list.

        Call multiple times for partial column selection.
        If never called, ``SELECT *`` is used::

            q.select_col("id").select_col("name").select_col("email")
        """
        _ = self._select_cols.append(String(column))

    # ── Ordering ──────────────────────────────────────────────────

    def order_by(mut self, column: String) raises:
        _ = self._order_cols.append(String(column))
        _ = self._order_descs.append(0)

    def order_by_desc(mut self, column: String) raises:
        _ = self._order_cols.append(String(column))
        _ = self._order_descs.append(1)

    # ── Pagination ────────────────────────────────────────────────

    def limit(mut self, n: Int):
        self._limit_value = n

    def offset(mut self, n: Int):
        self._offset_value = n

    # ── GROUP BY / HAVING ────────────────────────────────────────

    def group_by(mut self, column: String) raises:
        """Add a GROUP BY column.

        Multiple calls append additional grouping columns::

            q.group_by("role")._exec_count()   # COUNT per role
        """
        _ = self._group_cols.append(String(column))

    def having(mut self, condition: String, value: PythonObject) raises:
        """Add a HAVING clause with one parameterised value.

        ``condition`` should contain a single ``?`` placeholder::

            q.group_by("role").having("COUNT(*) > ?", 3)
        """
        self._having_clause = String(condition)
        _ = self._having_params.append(value)

    # ── Engine binding ───────────────────────────────────────────

    def bind(mut self, engine: Engine[Self.D]):
        """Inject an engine so this query can execute without one.

        After binding, ``all()``, ``first()``, and ``count()`` can
        be called with zero arguments — enabling fluent chaining::

            session.query[User]().filter_eq("role", "admin").all()
        """
        self._engine = Optional[Engine[Self.D]](engine.copy())
        self._has_engine = True

    def _check_bound(self) raises:
        """Guard: raise if the query has not been bound to an engine."""
        if not self._has_engine:
            raise Error(
                "Query is not bound to an engine. "
                "Call ``bind(engine)`` first, or use "
                "``all(engine)`` / ``first(engine)`` / "
                "``count(engine)`` to pass an engine explicitly."
            )

    # ── Internal execution helpers ──────────────────────────────

    def _exec_all(mut self) raises -> List[Row]:
        """Core SELECT logic — shared by bound and explicit paths."""
        var result = self._build()
        var sql_py = result[0]
        var params = params_from_python(result[1])
        return self._engine.value().driver.fetch_all(String(sql_py), params)

    def _exec_first(mut self) raises -> Row:
        """Core single‑row SELECT — shared by bound and explicit paths."""
        if self._limit_value == 0:
            self._limit_value = 1
        var result = self._build()
        var sql_py = result[0]
        var params = params_from_python(result[1])
        return self._engine.value().driver.fetch_one(String(sql_py), params)

    def _exec_count(mut self) raises -> Int:
        """Core COUNT(*) — shared by bound and explicit paths."""
        var table = self._quote_table()
        var where_result = self._build_where()
        var where_py = where_result[0]
        var where_params = params_from_python(where_result[1])

        # GROUP BY support for count queries
        var group_sql = self._build_group_by()

        var sql_py: PythonObject
        if len(where_params) > 0:
            sql_py = PythonObject(
                "SELECT COUNT(*) FROM {} WHERE {}"
            ).format(table, where_py)
        else:
            sql_py = PythonObject(
                "SELECT COUNT(*) FROM {}"
            ).format(table)

        if len(group_sql) > 0:
            sql_py = PythonObject(String(sql_py) + " " + String(group_sql))

        var row = self._engine.value().driver.fetch_one(String(sql_py), where_params)
        return row[0].as_int()

    def _exec_update(mut self, data: PythonObject) raises -> Int:
        """Core UPDATE — execute UPDATE ... SET ... [WHERE ...]."""
        var result = self._build_update(data)
        var sql_py = result[0]
        var params = params_from_python(result[1])
        _ = self._engine.value().driver.execute(String(sql_py), params)
        return self._engine.value().driver.row_count()

    def _exec_delete(mut self) raises -> Int:
        """Core DELETE — execute DELETE FROM ... [WHERE ...]."""
        var result = self._build_delete()
        var sql_py = result[0]
        var params = params_from_python(result[1])
        _ = self._engine.value().driver.execute(String(sql_py), params)
        return self._engine.value().driver.row_count()

    # ── Execution: bound (engine‑less) ──────────────────────────

    def all(mut self) raises -> List[Row]:
        """Execute with the bound engine — no engine argument needed."""
        _ = self._check_bound()
        return self._exec_all()

    def first(mut self) raises -> Row:
        """Return the first matching row using the bound engine."""
        _ = self._check_bound()
        return self._exec_first()

    def count(mut self) raises -> Int:
        """Count matching rows using the bound engine."""
        _ = self._check_bound()
        return self._exec_count()

    def update(mut self, data: PythonObject) raises -> Int:
        """Execute ``UPDATE ... SET ... [WHERE ...]`` and return row count.

        ``data`` is a Python dict of column → value::

            affected = q.filter_eq("role", "viewer")     \
                        .limit(100)                       \
                        .update({"role": "upgraded"})

        Requires engine binding (via ``Session.query()`` or ``bind()``).
        """
        _ = self._check_bound()
        return self._exec_update(data)

    def delete(mut self) raises -> Int:
        """Execute ``DELETE FROM ... [WHERE ...]`` and return row count.

        Requires engine binding (via ``Session.query()`` or ``bind()``).

        Example::

            deleted = q.filter_eq("id", 5).delete()
        """
        _ = self._check_bound()
        return self._exec_delete()

    def exists(mut self) raises -> Bool:
        """Return True if any row matches the query conditions.

        Wraps the query in ``SELECT EXISTS(...)`` for efficient
        short‑circuit evaluation::

            if q.filter_eq("email", "dup@x.com").exists():
                # already registered
        """
        _ = self._check_bound()
        var table = self._quote_table()
        var where_result = self._build_where()
        var where_py = where_result[0]
        var where_params = params_from_python(where_result[1])

        var sql_py: PythonObject
        if len(where_params) > 0:
            sql_py = PythonObject(
                "SELECT EXISTS(SELECT 1 FROM {} WHERE {})"
            ).format(table, where_py)
        else:
            sql_py = PythonObject(
                "SELECT EXISTS(SELECT 1 FROM {})"
            ).format(table)

        var row = self._engine.value().driver.fetch_one(String(sql_py), where_params)
        return row[0].as_int() == 1

    # ── Execution: explicit engine (standalone) ───────

    def all_with(mut self, mut engine: Engine[Self.D]) raises -> List[Row]:
        var saved = self._engine.copy()
        self._engine = Optional[Engine[Self.D]](engine.copy())
        var result = self._exec_all()
        self._engine = saved
        return result^

    def first_with(mut self, mut engine: Engine[Self.D]) raises -> Row:
        var saved = self._engine.copy()
        self._engine = Optional[Engine[Self.D]](engine.copy())
        var result = self._exec_first()
        self._engine = saved
        return result^

    def count_with(mut self, mut engine: Engine[Self.D]) raises -> Int:
        var saved = self._engine.copy()
        self._engine = Optional[Engine[Self.D]](engine.copy())
        var result = self._exec_count()
        self._engine = saved
        return result

    def update_with(mut self, mut engine: Engine[Self.D], data: PythonObject) raises -> Int:
        """Bulk UPDATE with an explicit engine."""
        var saved = self._engine.copy()
        self._engine = Optional[Engine[Self.D]](engine.copy())
        var result = self._exec_update(data)
        self._engine = saved
        return result

    def delete_with(mut self, mut engine: Engine[Self.D]) raises -> Int:
        """Bulk DELETE with an explicit engine."""
        var saved = self._engine.copy()
        self._engine = Optional[Engine[Self.D]](engine.copy())
        var result = self._exec_delete()
        self._engine = saved
        return result

    def exists_with(mut self, mut engine: Engine[Self.D]) raises -> Bool:
        """Existence check with an explicit engine."""
        var saved_engine = self._engine.copy()
        var saved_has_engine = self._has_engine
        self._engine = Optional[Engine[Self.D]](engine.copy())
        self._has_engine = True
        var result = self.exists()
        self._engine = saved_engine
        self._has_engine = saved_has_engine
        return result

    # ── Internal SQL generation ───────────────────────────────────

    def _build_cols(self) raises -> PythonObject:
        """Return the SELECT column list as a joined Python string."""
        if len(self._select_cols) > 0:
            # Quote each column name
            var q_cols = Python.list()
            for i in range(len(self._select_cols)):
                var col = String(self._select_cols[i])
                _ = q_cols.append(_quote_ident(col))
            var sep = PythonObject(", ")
            return sep.join(q_cols)
        else:
            # Default: all columns
            var py_cols = comptime_all_column_names[Self.T]()
            var sep = PythonObject(", ")
            return sep.join(py_cols)

    def _build(mut self) raises -> PythonObject:
        """Build the full SELECT SQL and return [sql_py, params_list]."""
        var table = self._quote_table()
        var cols_str_py = self._build_cols()

        var where_result = self._build_where()
        var where_py = where_result[0]
        var params = where_result[1]

        var group_sql = self._build_group_by()
        var having_sql = self._build_having()

        var parts = Python.list()
        _ = parts.append("SELECT")
        _ = parts.append(cols_str_py)
        _ = parts.append("FROM")
        _ = parts.append(table)

        if len(where_py) > 0:
            _ = parts.append("WHERE")
            _ = parts.append(where_py)

        if len(group_sql) > 0:
            _ = parts.append(group_sql)

        if len(having_sql) > 0:
            _ = parts.append("HAVING")
            _ = parts.append(having_sql)
            # Merge HAVING params into the main param list
            for i in range(len(self._having_params)):
                _ = params.append(self._having_params[i])

        # ORDER BY
        var n_orders = len(self._order_cols)
        if n_orders > 0:
            var order_parts = Python.list()
            for i in range(n_orders):
                if i > 0:
                    _ = order_parts.append(", ")
                var col = _quote_ident(String(self._order_cols[i]))
                var is_desc = self._order_descs[i]
                if is_desc:
                    _ = order_parts.append(col + " DESC")
                else:
                    _ = order_parts.append(col + " ASC")
            _ = parts.append("ORDER BY")
            var sep = PythonObject(", ")
            var order_str = sep.join(order_parts)
            _ = parts.append(order_str)

        # LIMIT
        if self._limit_value > 0:
            _ = parts.append("LIMIT")
            _ = parts.append(String(self._limit_value))

        # OFFSET
        if self._offset_value > 0:
            _ = parts.append("OFFSET")
            _ = parts.append(String(self._offset_value))

        # Join with spaces
        var space = PythonObject(" ")
        var sql_py = space.join(parts)

        var result = Python.list()
        _ = result.append(sql_py)
        _ = result.append(params)
        return result

    def _build_group_by(mut self) raises -> PythonObject:
        """Build the GROUP BY clause string, or empty if none."""
        var n_groups = len(self._group_cols)
        if n_groups == 0:
            return PythonObject("")
        var col_parts = Python.list()
        for i in range(n_groups):
            var col = _quote_ident(String(self._group_cols[i]))
            _ = col_parts.append(col)
        var sep = PythonObject(", ")
        var cols_str = sep.join(col_parts)
        return PythonObject("GROUP BY " + String(cols_str))

    def _build_having(mut self) raises -> PythonObject:
        """Build the HAVING clause string, or empty if none."""
        if String(self._having_clause) == "":
            return PythonObject("")
        var clause = String(self._having_clause)
        # Already has ? placeholder — return as-is
        return PythonObject(clause)

    def _build_where(mut self) raises -> PythonObject:
        """Build the ``WHERE`` clause and parameter list.

        Returns a Python list [where_clause_py, param_list].
        Supports both AND and OR joins between conditions.
        """
        var n_filters = len(self._filter_cols)
        var params = Python.list()

        if n_filters == 0:
            var empty = Python.list()
            _ = empty.append(PythonObject(""))
            _ = empty.append(params)
            return empty

        var clause_parts = Python.list()

        for i in range(n_filters):
            # Add join keyword for conditions after the first
            var n_joins = len(self._filter_joins)
            if i > 0 and n_joins > 0:
                var join_idx = i - 1
                if join_idx < n_joins:
                    _ = clause_parts.append(" " + String(self._filter_joins[join_idx]) + " ")
            elif i > 0:
                _ = clause_parts.append(" AND ")

            var col = String(self._filter_cols[i])
            var op = self._filter_ops[i]
            var val = self._filter_vals[i]

            if String(op) == "RAW":
                # Raw SQL fragment — params are already a list
                _ = clause_parts.append(String(col))
                var raw_params = val  # Python list
                for j in range(len(raw_params)):
                    _ = params.append(raw_params[j])

            elif String(op) == "IN":
                var quoted_col = _quote_ident(col)
                var n_in = len(val)
                var in_ph = Python.list()
                for j in range(n_in):
                    _ = in_ph.append("?")
                    _ = params.append(val[j])

                var in_sep = PythonObject(", ")
                var in_str = in_sep.join(in_ph)
                var clause = (
                    quoted_col + " IN (" + String(in_str) + ")"
                )
                _ = clause_parts.append(clause)
            else:
                var quoted_col = _quote_ident(col)
                _ = params.append(val)
                var clause = quoted_col + " " + String(op) + " ?"
                _ = clause_parts.append(clause)

        var space = PythonObject("")
        var where_str_py = space.join(clause_parts)

        var result = Python.list()
        _ = result.append(where_str_py)
        _ = result.append(params)
        return result

    def _build_update(mut self, data: PythonObject) raises -> PythonObject:
        """Build ``UPDATE "table" SET col=?, ... WHERE ...`` SQL.

        ``data`` is a Python dict — keys are column names, values are
        the new values.

        Returns [sql_py, params_list] where params_list has SET values
        first, then WHERE values.
        """
        var table = self._quote_table()
        var params = Python.list()

        # Build SET clause via Python for reliable dict iteration
        var _py_list = Python.evaluate("lambda d: (list(d.keys()), list(d.values()))")
        var kv = _py_list(data)
        var py_keys = kv[0]
        var py_values = kv[1]
        var set_parts = Python.list()
        for i in range(len(py_keys)):
            var key = py_keys[i]
            var value = py_values[i]
            if i > 0:
                _ = set_parts.append(", ")
            _ = set_parts.append(_quote_ident(String(key)) + " = ?")
            _ = params.append(value)
        var sep = PythonObject("")
        var set_str_py = sep.join(set_parts)

        var where_result = self._build_where()
        var where_py = where_result[0]
        var where_params = where_result[1]

        var parts = Python.list()
        _ = parts.append("UPDATE")
        _ = parts.append(table)
        _ = parts.append("SET")
        _ = parts.append(set_str_py)

        if len(where_py) > 0:
            _ = parts.append("WHERE")
            _ = parts.append(where_py)
            # Append WHERE params after SET params
            for i in range(len(where_params)):
                _ = params.append(where_params[i])

        # LIMIT / OFFSET may apply to UPDATE in SQLite with
        # ENABLE UPDATE DELETE LIMIT compile option
        if self._limit_value > 0:
            _ = parts.append("LIMIT")
            _ = parts.append(String(self._limit_value))
        if self._offset_value > 0:
            _ = parts.append("OFFSET")
            _ = parts.append(String(self._offset_value))

        var space = PythonObject(" ")
        var sql_py = space.join(parts)

        var result = Python.list()
        _ = result.append(sql_py)
        _ = result.append(params)
        return result

    def _build_delete(mut self) raises -> PythonObject:
        """Build ``DELETE FROM "table" WHERE ...`` SQL.

        Returns [sql_py, params_list].
        """
        var table = self._quote_table()

        var where_result = self._build_where()
        var where_py = where_result[0]
        var params = where_result[1]

        var parts = Python.list()
        _ = parts.append("DELETE FROM")
        _ = parts.append(table)

        if len(where_py) > 0:
            _ = parts.append("WHERE")
            _ = parts.append(where_py)

        if self._limit_value > 0:
            _ = parts.append("LIMIT")
            _ = parts.append(String(self._limit_value))
        if self._offset_value > 0:
            _ = parts.append("OFFSET")
            _ = parts.append(String(self._offset_value))

        var space = PythonObject(" ")
        var sql_py = space.join(parts)

        var result = Python.list()
        _ = result.append(sql_py)
        _ = result.append(params)
        return result
