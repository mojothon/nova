# ── NovaModel trait + schema helpers ────────────────────────────────
# Every struct that maps to a database table must implement
# ``NovaModel``.  The trait declares a contract for table name,
# column discovery, and value serialisation.
#
# NOTE (Mojo 1.0b2): ``field_ref`` is broken in generic contexts
# due to a kgen type‑leakage issue.  Until that is fixed, every
# model MUST implement ``values()`` manually.  The boilerplate is
# minimal and well‑contained (see examples below).

from std.python import Python, PythonObject
from std.collections import List


trait NovaModel:
    """Contract for structs that can be persisted by the Nova ORM."""

    @staticmethod
    def table_name() -> String:
        """Return the database table name (e.g. ``"users"``)."""
        ...

    def values(self) raises -> PythonObject:
        """Return a Python ``list`` of field values in column order.

        **IMPORTANT**: Due to Mojo 1.0b2's ``field_ref`` bug,
        this method MUST be implemented manually.  Example::

            def values(self) raises -> PythonObject:
                var v = Python.list()
                v.append(self.name)
                v.append(self.email)
                v.append(self.role)
                return v
        """
        ...

    @staticmethod
    def id_column() -> String:
        """Override to rename the primary‑key column (default ``"id"``)."""
        return "id"
    
    @staticmethod
    def columns() raises -> PythonObject:
        """Return insert/update column names in the same order as values().        IMPORTANT:
        The order MUST exactly match values().
        The primary key column should be excluded.
        """
        ...



# ── Comptime SQL type mapping ────────────────────────────────────────
# Mojo 1.0 numeric fields (Int/Int64/Float64/...) are aliases of
# one‑lane ``SIMD[DType.x, 1]``, so ``reflect[T].name()`` spells them
# as ``SIMD[DType.<kind>, 1]``.  We match those spellings explicitly and
# fall back to TEXT for String and any unknown Mojo type — preserving
# the historical "everything is TEXT" behaviour for custom types.


def comptime_sqlite_type[F: AnyType]() -> String:
    """Map a Mojo field type to a SQLite column type (comptime).

    Numeric fields become INTEGER/REAL so the Python sqlite3 driver
    returns native int/float instead of text; Bool becomes BOOLEAN
    (NUMERIC affinity, stored as 0/1).  String and unknown types stay
    TEXT.  SQLite types are dynamically typed, so INTEGER safely holds
    any Mojo integer width.
    """
    comptime s = String(reflect[F].name())
    comptime if s == "Bool":
        return "BOOLEAN"
    elif (
        s == "SIMD[DType.int, 1]"
        or s == "SIMD[DType.int8, 1]"
        or s == "SIMD[DType.int16, 1]"
        or s == "SIMD[DType.int32, 1]"
        or s == "SIMD[DType.int64, 1]"
        or s == "SIMD[DType.uint8, 1]"
        or s == "SIMD[DType.uint16, 1]"
        or s == "SIMD[DType.uint32, 1]"
        or s == "SIMD[DType.uint64, 1]"
    ):
        return "INTEGER"
    elif s == "SIMD[DType.float32, 1]" or s == "SIMD[DType.float64, 1]":
        return "REAL"
    else:
        return "TEXT"


def _comptime_pg_type[F: AnyType]() -> String:
    """Map a Mojo field type to a PostgreSQL column type (comptime).

    Uses 8‑byte BIGINT for integer fields (PG ``INTEGER`` is 4 bytes
    and would truncate a 64‑bit Mojo ``Int``) and DOUBLE PRECISION for
    Float64.  Bool becomes BOOLEAN; String and unknown types stay TEXT.
    """
    comptime s = String(reflect[F].name())
    comptime if s == "Bool":
        return "BOOLEAN"
    elif (
        s == "SIMD[DType.int, 1]"
        or s == "SIMD[DType.int8, 1]"
        or s == "SIMD[DType.int16, 1]"
        or s == "SIMD[DType.int32, 1]"
        or s == "SIMD[DType.int64, 1]"
        or s == "SIMD[DType.uint8, 1]"
        or s == "SIMD[DType.uint16, 1]"
        or s == "SIMD[DType.uint32, 1]"
        or s == "SIMD[DType.uint64, 1]"
    ):
        return "BIGINT"
    elif s == "SIMD[DType.float32, 1]":
        return "REAL"
    elif s == "SIMD[DType.float64, 1]":
        return "DOUBLE PRECISION"
    else:
        return "TEXT"


# ── Comptime schema helpers ──────────────────────────────────────────
# These helpers use ``reflect[T]`` to generate DDL at compile time.


def comptime_column_defs[T: NovaModel]() raises -> String:
    """Generate the column‑definition portion of a CREATE TABLE DDL.

    Uses ``reflect[T]`` to discover field names at compile time.
    The ``id`` column (``T.id_column()``) is treated as
    ``INTEGER PRIMARY KEY AUTOINCREMENT``.  All other columns are
    typed from their Mojo field type (Int → INTEGER, Float64 → REAL,
    Bool → BOOLEAN, String → TEXT) so results come back as native
    values instead of text.  Unknown/custom Mojo types fall back to
    TEXT — the historical safe default.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_count = reflect[T].field_count()
    comptime id_col = T.id_column()
    comptime field_ts = reflect[T].field_types()

    # Build column defs using Python list (avoids comptime var issue)
    var parts = Python.list()
    comptime for i in range(field_count):
        comptime name = field_names[i]
        comptime if name == id_col:
            _ = parts.append(name + " INTEGER PRIMARY KEY AUTOINCREMENT")
        else:
            var coltype = comptime_sqlite_type[field_ts[i]]()
            _ = parts.append(
                String(name) + " " + coltype + String(" NOT NULL")
            )

    var sep = PythonObject(", ")
    return String(sep.join(parts))


def comptime_pg_column_defs[T: NovaModel]() raises -> String:
    """Generate PostgreSQL‑dialect column definitions for CREATE TABLE.

    Same reflection approach as ``comptime_column_defs``, but emits
    PostgreSQL syntax: the id column becomes ``GENERATED BY DEFAULT
    AS IDENTITY`` (SQLite's ``AUTOINCREMENT`` is not valid PG), and
    every other column is typed from its Mojo field type (Int →
    BIGINT, Float64 → DOUBLE PRECISION, Bool → BOOLEAN, String →
    TEXT), falling back to TEXT for unknown/custom types.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_count = reflect[T].field_count()
    comptime id_col = T.id_column()
    comptime field_ts = reflect[T].field_types()

    var parts = Python.list()
    comptime for i in range(field_count):
        comptime name = field_names[i]
        comptime if name == id_col:
            _ = parts.append(
                name + " INTEGER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY"
            )
        else:
            var coltype = _comptime_pg_type[field_ts[i]]()
            _ = parts.append(
                String(name) + " " + coltype + String(" NOT NULL")
            )

    var sep = PythonObject(", ")
    return String(sep.join(parts))


def comptime_mysql_column_defs[T: NovaModel]() raises -> String:
    """Generate MySQL-dialect column definitions for CREATE TABLE.

    Same reflection approach as ``comptime_column_defs``, but emits
    MySQL syntax.  MySQL auto-increment columns must be a key, so the
    id column becomes ``BIGINT NOT NULL AUTO_INCREMENT`` with a
    trailing ``PRIMARY KEY (...)`` constraint (there is no MySQL
    equivalent of SQLite's ``AUTOINCREMENT``-on-PK or PostgreSQL's
    ``GENERATED BY DEFAULT AS IDENTITY``).  Every other column reuses
    the PostgreSQL type map (BIGINT / REAL / DOUBLE PRECISION /
    BOOLEAN / TEXT), all of which MySQL accepts verbatim.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_count = reflect[T].field_count()
    comptime id_col = T.id_column()
    comptime field_ts = reflect[T].field_types()

    var parts = Python.list()
    comptime for i in range(field_count):
        comptime name = field_names[i]
        comptime if name == id_col:
            _ = parts.append(
                String(name) + " BIGINT NOT NULL AUTO_INCREMENT"
            )
        else:
            var coltype = _comptime_pg_type[field_ts[i]]()
            _ = parts.append(
                String(name) + " " + coltype + String(" NOT NULL")
            )
    _ = parts.append("PRIMARY KEY (" + String(id_col) + ")")

    var sep = PythonObject(", ")
    return String(sep.join(parts))


def comptime_column_names[T: NovaModel]() raises -> PythonObject:
    """Return a Python list of column names (excluding ``id`` for INSERT).

    Uses compile‑time reflection for zero‑overhead column discovery.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_count = reflect[T].field_count()
    comptime id_col = T.id_column()

    var py_cols = Python.list()
    comptime for i in range(field_count):
        comptime name = field_names[i]
        comptime if name == id_col:
            continue
        _ = py_cols.append(name)
    return py_cols


def comptime_all_column_names[T: NovaModel]() raises -> PythonObject:
    """Return a Python list of ALL column names (including ``id``).

    Used for SELECT queries and result mapping.
    """
    comptime field_names = reflect[T].field_names()
    comptime field_count = reflect[T].field_count()

    var py_cols = Python.list()
    comptime for i in range(field_count):
        comptime name = field_names[i]
        _ = py_cols.append(name)
    return py_cols


def comptime_field_count[T: NovaModel]() -> Int:
    """Return the number of fields in the model struct (compile time)."""
    comptime count = reflect[T].field_count()
    return count


# ── TypedRow — typed result access ────────────────────────────────────
# Engine/Query/driver read paths return raw Python tuples (see
# driver.mojo: "Once Mojo gains a first-class Row type...").  The exec
# layer has no T-type metadata, so Bool columns arrive as Python int
# 0/1 and callers write `Int(py=...) != 0` boilerplate.  TypedRow[T]
# is the layer that DOES know T (compile-time reflection), giving
# name-based, type-checked accessors over the same raw cells.


struct TypedRow[T: NovaModel](Copyable, ImplicitlyCopyable):
    """One result row with typed, name-based accessors.

    Wrap a row returned by ``Engine.find_by_id`` / ``Engine.find_all``
    (rows are all-column SELECTs in ``comptime_all_column_names``
    order)::

        var row = engine.find_by_id[User](1)
        var tr = TypedRow[User].from_row(row)
        check(tr.get_bool("is_active"))

    Accessors convert the raw Python cell to the requested Mojo type —
    ``get_bool`` accepts Python bool or int 0/1 — so callers never write
    ``Int(py=...) != 0`` again.  Rows from joins/relationships that
    prepend extra columns (e.g. ``CAST(...) AS _fk``) are out of scope;
    use the raw tuple there.
    """

    var row: PythonObject      # raw row cells (tuple/list), column order
    var col_names: PythonObject  # column-name list in SELECT order

    def __init__(out self, row: PythonObject, col_names: PythonObject):
        """Wrap *row*, using *col_names* to resolve accessor names."""
        self.row = row
        self.col_names = col_names

    @staticmethod
    def from_row(row: PythonObject) raises -> Self:
        """Wrap an all-column row from ``Engine.find_by_id``/``find_all``."""
        return Self(row, comptime_all_column_names[Self.T]())

    def _index_of(self, col_name: String) raises -> Int:
        """Return the 0-based column index for *col_name* (runtime scan)."""
        var n = len(self.col_names)
        for i in range(n):
            if String(self.col_names[i]) == col_name:
                return i
        raise Error(
            "TypedRow[" + Self.T.table_name() + "]: no such column '"
            + col_name + "'"
        )

    def cell(self, col_name: String) raises -> PythonObject:
        """Return the raw Python cell for *col_name* (no conversion)."""
        return self.row[self._index_of(col_name)]

    def get_bool(self, col_name: String) raises -> Bool:
        """Read *col_name* as Bool (accepts Python bool or int 0/1)."""
        return Bool(py=self.cell(col_name))

    def get_int(self, col_name: String) raises -> Int:
        """Read *col_name* as Int."""
        return Int(py=self.cell(col_name))

    def get_float(self, col_name: String) raises -> Float64:
        """Read *col_name* as Float64."""
        return Float64(py=self.cell(col_name))

    def get_float32(self, col_name: String) raises -> Float32:
        """Read *col_name* as Float32 (REAL cells from SQLite/PG)."""
        return Float32(py=self.cell(col_name))

    def get_str(self, col_name: String) raises -> String:
        """Read *col_name* as String."""
        return String(self.cell(col_name))


def typed_rows[T: NovaModel](rows: PythonObject) raises -> List[TypedRow[T]]:
    """Wrap every row of an ``Engine.find_all`` result into ``TypedRow[T]``.

    Rows must be all-column SELECTs (see :meth:`TypedRow.from_row`).
    """
    var out = List[TypedRow[T]]()
    var n = len(rows)
    for i in range(n):
        var tr = TypedRow[T].from_row(rows[i])
        _ = out.append(tr)
    return out^
