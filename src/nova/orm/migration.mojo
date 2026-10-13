# ── Migrations — database schema version management ──────────────
# Tracks applied migrations in a ``_nova_migrations`` table and
# provides schema‑diffing between ``NovaModel`` struct definitions
# and the actual database schema.
#
# Usage::
#
#     var mgr = MigrationManager(engine)
#     mgr.ensure_table()
#     var diffs = mgr.diff[User]()
#     mgr.auto_migrate[User, Post, Comment]()
#
#     # Manual migration (up/down with version tracking)
#     var mig = Migration("001_initial", "Create users table",
#         up   = ["CREATE TABLE users (...)", ...],
#         down = ["DROP TABLE IF EXISTS users", ...])
#     mgr.apply(mig)
#
#     # Alembic‑style autogenerate + versioned script files
#     var n = mgr.autogenerate_to_dir[*User, Post]("migrations")
#     var applied = mgr.migrate_dir("migrations")
#     var rolled = mgr.rollback_dir("migrations", target="001_init")

from std.python import Python, PythonObject
from std.collections import List, Optional
from nova.orm.model import NovaModel, comptime_field_count, comptime_sqlite_type
from nova.orm.driver import DatabaseDriver
from nova.orm.pyparams import value_to_dbvalue
from nova.orm.rowvalue import DbValue, Row
from nova.orm.engine import Engine
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.migration_scripts import (
    MigrationScript,
    load_migration_dir,
    next_migration_number,
)


# ── Migration record ────────────────────────────────────────────────


struct Migration(Copyable, ImplicitlyCopyable):
    """A single migration with up/down SQL and version tracking."""

    var version: String
    var description: String
    var up_stmts: PythonObject    # Python list of SQL strings
    var down_stmts: PythonObject  # Python list of SQL strings

    def __init__(out self, version: String, description: String, up: PythonObject, down: PythonObject):
        self.version = version
        self.description = description
        self.up_stmts = up
        self.down_stmts = down


# ── Column info (from schema introspection) ───────────────────────
# Stored as Python dicts (not Mojo structs) so they can be held in
# Python lists — Mojo 1.0b2 Python lists only accept PythonObject.


def _col_info_from_pragma_row(row: Row) raises -> PythonObject:
    """Parse a ``PRAGMA table_info`` row into a Python dict.

    Row format: (cid, name, type, notnull, dflt_value, pk).  The cells
    are read by the kind the pragma actually reports — name and type as
    text, the two flags as integers.
    """
    var d = Python.dict()
    d["name"] = row[1].as_text() if len(row) > 1 else ""
    d["type"] = row[2].as_text() if len(row) > 2 else ""
    d["notnull"] = PythonObject(row[3].as_int() if len(row) > 3 else 0)
    d["is_pk"] = PythonObject(row[5].as_int() if len(row) > 5 else 0)
    return d


def _col_info_name(ci: PythonObject) raises -> String:
    """Extract the name field from a column info dict."""
    return String(ci["name"])


def _col_info_is_pk(ci: PythonObject) raises -> Bool:
    """Check if a column info dict represents a PK column."""
    return Int(py=ci["is_pk"]) != 0


# ── Schema diff result ────────────────────────────────────────────


struct SchemaDiff(Copyable, ImplicitlyCopyable):
    """Result of comparing a model struct against the actual schema.

    ``new_columns``, ``extra_columns``, and ``type_mismatches`` are
    Python lists of Python dicts.
    """

    var table_name: String
    var new_columns: PythonObject      # Python list of column info dicts
    var extra_columns: PythonObject    # Python list of column info dicts
    var type_mismatches: PythonObject  # Python list of Python dicts {name, model_type, db_type}

    def __init__(out self, table_name: String) raises:
        self.table_name = table_name
        self.new_columns = Python.list()
        self.extra_columns = Python.list()
        self.type_mismatches = Python.list()

    def has_changes(self) raises -> Bool:
        return len(self.new_columns) > 0 or len(self.extra_columns) > 0 or len(self.type_mismatches) > 0


# ── Migration manager ──────────────────────────────────────────────


struct MigrationManager[
    D: DatabaseDriver & ImplicitlyCopyable & Deinitable = SQLiteFFIDriver
](Copyable, ImplicitlyCopyable):
    """Manages schema migrations for a Nova database.

    Tracks applied migration versions in a ``_nova_migrations`` table
    and provides model‑vs‑database schema comparison.
    """

    var engine: Engine[Self.D]

    def __init__(out self, engine: Engine[Self.D]) raises:
        self.engine = engine.copy()

    # ── Infrastructure ────────────────────────────────────────────

    def ensure_table(mut self) raises:
        """Create the ``_nova_migrations`` tracking table if it doesn't exist."""
        var sql = (
            "CREATE TABLE IF NOT EXISTS _nova_migrations ("
            "id INTEGER PRIMARY KEY AUTOINCREMENT, "
            "version TEXT NOT NULL UNIQUE, "
            "description TEXT, "
            "applied_at TEXT NOT NULL DEFAULT (datetime('now'))"
            ")"
        )
        _ = self.engine.driver.execute(sql, List[DbValue]())

    def get_applied(mut self) raises -> PythonObject:
        """Return a Python list of already-applied version strings."""
        self.ensure_table()
        var sql = "SELECT version FROM _nova_migrations ORDER BY id"
        var rows = self.engine.driver.fetch_all(sql, List[DbValue]())
        var versions = Python.list()
        for i in range(len(rows)):
            _ = versions.append(rows[i][0].as_text())
        return versions

    # ── Apply / Rollback ──────────────────────────────────────────

    def apply(mut self, migration: Migration) raises:
        """Run a migration's ``up`` SQL and record the version.

        The migration runs inside a transaction — if any statement
        fails, the whole batch is rolled back.
        """
        self.ensure_table()
        self.engine.driver.begin()
        try:
            for i in range(len(migration.up_stmts)):
                var stmt = String(migration.up_stmts[i])
                _ = self.engine.driver.execute(stmt, List[DbValue]())

            # Record the migration as applied
            var params = List[DbValue]()
            _ = params.append(DbValue.text(migration.version))
            _ = params.append(DbValue.text(migration.description))
            var insert_sql = (
                "INSERT INTO _nova_migrations (version, description) VALUES (?, ?)"
            )
            _ = self.engine.driver.execute(insert_sql, params)
            self.engine.driver.commit()
        except:
            self.engine.driver.rollback()
            raise Error("Migration " + migration.version + " failed — rolled back")

    def rollback(mut self, migration: Migration) raises:
        """Reverse a migration by running its ``down`` SQL and
        removing the version record."""
        self.ensure_table()
        self.engine.driver.begin()
        try:
            for i in range(len(migration.down_stmts)):
                var stmt = String(migration.down_stmts[i])
                _ = self.engine.driver.execute(stmt, List[DbValue]())

            # Remove the version record
            var params = List[DbValue]()
            _ = params.append(DbValue.text(migration.version))
            _ = self.engine.driver.execute(
                "DELETE FROM _nova_migrations WHERE version = ?", params
            )
            self.engine.driver.commit()
        except:
            self.engine.driver.rollback()
            raise Error("Rollback " + migration.version + " failed")

    # ── Schema introspection ──────────────────────────────────────

    def get_columns(mut self, table_name: String) raises -> PythonObject:
        """Introspect actual columns via ``PRAGMA table_info``.

        Returns a Python list of column info dicts.
        """
        var sql = "PRAGMA table_info(" + table_name + ")"
        var rows = self.engine.driver.fetch_all(sql, List[DbValue]())
        var cols = Python.list()
        for i in range(len(rows)):
            var ci = _col_info_from_pragma_row(rows[i])
            _ = cols.append(ci)
        return cols

    def table_exists(mut self, table_name: String) raises -> Bool:
        """Check whether a table exists in the database."""
        var sql = (
            "SELECT name FROM sqlite_master WHERE type='table' AND name=?"
        )
        var params = List[DbValue]()
        _ = params.append(DbValue.text(table_name))
        var row = self.engine.driver.fetch_one(sql, params)
        # No match is an empty row now, so there is no None to test for.
        return len(row) > 0

    # ── Schema diff ───────────────────────────────────────────────

    def diff[T: NovaModel](mut self) raises -> SchemaDiff:
        """Compare the model struct fields against the actual DB schema.

        Returns a ``SchemaDiff`` describing new columns (in model but
        not in DB), extra columns (in DB but not model), and type
        mismatches.
        """
        comptime field_names = reflect[T].field_names()
        comptime field_count = reflect[T].field_count()
        comptime id_col = T.id_column()
        comptime field_ts = reflect[T].field_types()

        var table_name = T.table_name()
        var diff_result = SchemaDiff(table_name)

        # Collect model field names (as a Python list for membership checks)
        var model_fields = Python.list()
        comptime for i in range(field_count):
            comptime name = field_names[i]
            _ = model_fields.append(name)

        # Column name → SQLite type map derived from the Mojo field type
        # (Int → INTEGER, Float64 → REAL, Bool → BOOLEAN, String → TEXT),
        # mirroring comptime_column_defs so ADD COLUMN is type-faithful
        # instead of degrading every new column to TEXT.
        var model_types = Python.dict()
        comptime for i in range(field_count):
            comptime name = field_names[i]
            var sqlite_type = comptime_sqlite_type[field_ts[i]]()
            _ = model_types.__setitem__(
                PythonObject(name), value=PythonObject(sqlite_type)
            )

        # Introspect actual schema
        var db_cols = self.get_columns(table_name)
        var db_col_names = Python.list()
        for i in range(len(db_cols)):
            var ci = db_cols[i]
            _ = db_col_names.append(ci["name"])

        # 1. Find new columns: in model but not in DB
        # Use Python for membership test (Mojo can't call len on PythonObject easily in conditions)
        var _in_list = Python.evaluate("lambda lst, v: int(v in lst)")
        for i in range(len(model_fields)):
            var fname = String(model_fields[i])
            var found = Int(py=_in_list(db_col_names, PythonObject(fname)))
            if found == 0:
                # Skip id column — it's auto-created by DDL
                if fname != String(id_col):
                    var new_ci = Python.dict()
                    new_ci["name"] = fname
                    new_ci["type"] = model_types[PythonObject(fname)]
                    new_ci["notnull"] = 1
                    new_ci["is_pk"] = 0
                    _ = diff_result.new_columns.append(new_ci)

        # 2. Find extra columns: in DB but not in model
        for i in range(len(db_cols)):
            var ci = db_cols[i]
            var ci_name = String(ci["name"])
            var found = Int(py=_in_list(model_fields, PythonObject(ci_name)))
            if found == 0:
                _ = diff_result.extra_columns.append(ci)

        return diff_result

    # ── Auto‑migrate ──────────────────────────────────────────────

    def auto_migrate[*Ts: NovaModel](mut self) raises -> PythonObject:
        """Auto‑generate and execute ``ALTER TABLE ADD COLUMN`` for
        each model that has new fields.

        Returns a Python list of executed SQL statements.
        """
        self.ensure_table()
        var executed = Python.list()

        comptime for i in range(len(Ts)):
            comptime table_name = Ts[i].table_name()

            # Only diff if the table exists
            if not self.table_exists(table_name):
                continue

            var d = self.diff[Ts[i]]()
            if not d.has_changes():
                continue

            for j in range(len(d.new_columns)):
                var col = d.new_columns[j]
                var col_name = String(col["name"])
                # Type comes from the model field (see diff[T]) so ADD COLUMN
                # preserves the declared affinity; a type-appropriate DEFAULT
                # keeps NOT NULL ADD COLUMN valid on non-empty tables.
                var col_type = (
                    String(col["type"]) + " NOT NULL DEFAULT "
                    + _sql_default_for_type(String(col["type"]))
                )

                var sql = (
                    "ALTER TABLE " + _quote_ident(table_name)
                    + " ADD COLUMN " + _quote_ident(col_name)
                    + " " + col_type
                )
                _ = self.engine.driver.execute(sql, List[DbValue]())
                _ = executed.append(sql)

        return executed


    # ── V2: Rollback to version ──────────────────────────────────────

    def rollback_to(mut self, target_version: String, migrations: PythonObject) raises:
        """Roll back migrations in reverse order until ``target_version``
        is reached.

        ``migrations`` must be a Python list of ``Migration`` Python dicts,
        each with keys ``"version"``, ``"description"``, ``"up"``, ``"down"``.

        Migrations **after** ``target_version`` (in application order) are
        rolled back and their version records removed.  ``target_version``
        itself is kept.
        """
        self.ensure_table()
        var applied = self.get_applied()

        # Find the index of target_version in the applied list
        var target_idx = -1
        for i in range(len(applied)):
            var ver = String(applied[i])
            if ver == target_version:
                target_idx = i
                break

        if target_idx < 0:
            # Target not found — nothing to rollback to
            return

        # Collect versions AFTER target (newest first for rollback)
        var to_rollback = Python.list()
        for i in range(len(applied)):
            if i > target_idx:
                _ = to_rollback.append(PythonObject(String(applied[i])))

        # Roll back from newest to oldest
        var _reversed = Python.evaluate("lambda lst: list(reversed(lst))")(to_rollback)
        for i in range(len(_reversed)):
            var ver = String(_reversed[i])
            # Find migration with this version
            for j in range(len(migrations)):
                var mig = migrations[j]
                if String(mig["version"]) == ver:
                    self.engine.driver.begin()
                    try:
                        var down = mig["down"]
                        for k in range(len(down)):
                            var stmt = String(down[k])
                            _ = self.engine.driver.execute(stmt, List[DbValue]())

                        var params = List[DbValue]()
                        _ = params.append(DbValue.text(ver))
                        _ = self.engine.driver.execute(
                            "DELETE FROM _nova_migrations WHERE version = ?", params,
                        )
                        self.engine.driver.commit()
                    except:
                        self.engine.driver.rollback()
                        raise Error("Rollback to " + target_version + " failed at " + ver)
                    break

    # ── V2: Migration history ───────────────────────────────────────

    def get_history(mut self) raises -> PythonObject:
        """Return full migration history as a Python list of dicts with
        ``version``, ``description``, and ``applied_at`` fields."""
        self.ensure_table()
        var sql = (
            "SELECT version, description, applied_at "
            "FROM _nova_migrations ORDER BY id"
        )
        var rows = self.engine.driver.fetch_all(sql, List[DbValue]())
        var history = Python.list()
        for i in range(len(rows)):
            var row = rows[i].copy()
            var entry = Python.dict()
            var desc = row[1].as_text() if len(row) > 1 else String("")
            var applied = row[2].as_text() if len(row) > 2 else String("")
            _ = entry.__setitem__("version", value=PythonObject(row[0].as_text()))
            _ = entry.__setitem__("description", value=PythonObject(desc))
            _ = entry.__setitem__("applied_at", value=PythonObject(applied))
            _ = history.append(entry)
        return history

    def get_latest_version(mut self) raises -> PythonObject:
        """Return the most recently applied version string, or Python None."""
        self.ensure_table()
        var sql = "SELECT version FROM _nova_migrations ORDER BY id DESC LIMIT 1"
        var row = self.engine.driver.fetch_one(sql, List[DbValue]())
        # With no migration applied the query matches nothing, which is
        # an empty row now — there is no Python None left to test for.
        if len(row) == 0:
            return PythonObject(None)
        return PythonObject(row[0].as_text())

    # ── V2: Seed data ───────────────────────────────────────────────

    def seed[T: NovaModel](mut self, mut data: PythonObject) raises -> Int:
        """Insert seed data rows.

        ``data`` must be a Python list of dicts where keys match model
        column names.  Returns the number of rows inserted.
        """
        comptime table_name = T.table_name()
        _ = self.ensure_table()

        if len(data) == 0:
            return 0

        # Build INSERT from first row's keys
        var first_row = data[0]
        var keys = Python.evaluate("lambda d: list(d.keys())")(first_row)
        var n_keys = len(keys)

        # Column list
        var col_names = Python.list()
        for j in range(n_keys):
            _ = col_names.append(keys[j])

        # Placeholder list
        var placeholders = Python.list()
        for _ in range(n_keys):
            _ = placeholders.append("?")

        var cols_joined = Python.evaluate("lambda lst: ','.join(lst)")(col_names)
        var ph_joined = Python.evaluate("lambda lst: ','.join(lst)")(placeholders)

        var sql = (
            "INSERT INTO " + String(table_name)
            + " (" + String(cols_joined) + ") VALUES (" + String(ph_joined) + ")"
        )

        self.engine.driver.begin()
        try:
            var count = 0
            for i in range(len(data)):
                var row = data[i]
                var params = List[DbValue]()
                for j in range(len(keys)):
                    var key = keys[j]
                    _ = params.append(value_to_dbvalue(row[key]))
                _ = self.engine.driver.execute(sql, params)
                count += 1
            self.engine.driver.commit()
            return count
        except:
            self.engine.driver.rollback()
            raise Error("Seed data insert failed for table " + String(table_name))

    # ── V2: Generate DDL SQL ───────────────────────────────────────

    def generate_create_table[T: NovaModel](mut self) raises -> String:
        """Generate a ``CREATE TABLE`` SQL statement for a model.

        Uses ``PRAGMA table_info`` to derive column types if the table
        already exists; otherwise defaults to ``TEXT NOT NULL``.
        """
        comptime table_name = T.table_name()
        comptime field_names = reflect[T].field_names()
        comptime field_count = reflect[T].field_count()
        comptime id_col = T.id_column()
        comptime field_ts = reflect[T].field_types()

        var sql = "CREATE TABLE IF NOT EXISTS " + String(table_name) + " (\n"
        sql += "    " + String(id_col) + " INTEGER PRIMARY KEY AUTOINCREMENT"

        # If table exists, try to get column types from pragma
        var pragma_cols = Python.dict()  # name → type
        if self.table_exists(String(table_name)):
            var cols = self.get_columns(String(table_name))
            for i in range(len(cols)):
                var ci = cols[i]
                _ = pragma_cols.__setitem__(ci["name"], value=ci["type"])

        comptime for i in range(field_count):
            comptime fname = field_names[i]
            if fname == id_col:
                continue
            # Default from the Mojo field type (Int → INTEGER, Float → REAL,
            # Bool → BOOLEAN, String → TEXT) so DDL matches Engine.create_table.
            var col_type = comptime_sqlite_type[field_ts[i]]() + String(" NOT NULL")
            # Try to infer from pragma
            var has_type = pragma_cols.get(String(fname), "")
            # Check if key exists with non-empty value
            if len(has_type) > 0 and String(has_type) != "":
                col_type = String(has_type)

            var type_upper = String(Python.evaluate("lambda s: str(s).upper()")(has_type.copy()))
            var notnull = "" if type_upper.endswith("NULL") else " NOT NULL"
            sql += ",\n    " + String(fname) + " " + col_type + notnull

        sql += "\n)"
        return sql

    def generate_migration_sql[T: NovaModel](mut self) raises -> String:
        """Generate SQL statements for auto-migration of one model.

        Returns SQL as a single multi-line string (ALTER TABLE ADD COLUMN
        for each new column).
        """
        comptime table_name = T.table_name()
        if not self.table_exists(String(table_name)):
            return "-- Table " + String(table_name) + " does not exist. Run generate_create_table first."

        var d = self.diff[T]()
        if not d.has_changes():
            return "-- No schema changes for " + String(table_name)

        var sql_lines = Python.list()
        for j in range(len(d.new_columns)):
            var col = d.new_columns[j]
            var col_name = String(col["name"])
            # Type is derived from the model field (see diff[T]); pick a
            # DEFAULT that satisfies SQLite's NOT NULL ADD COLUMN rule.
            var col_type = String(col["type"])
            var stmt = (
                "ALTER TABLE " + String(table_name)
                + " ADD COLUMN " + col_name + " "
                + col_type + " NOT NULL DEFAULT " + _sql_default_for_type(col_type)
            )
            _ = sql_lines.append(stmt)

        var joined = Python.evaluate("lambda lst: (chr(59)+chr(10)).join(lst)")(sql_lines)
        return String(joined) + ";"


    # ── V2: Autogenerate ─────────────────────────────────────────────

    def autogenerate[*Ts: NovaModel](
        mut self, column_types: Optional[PythonObject] = None
    ) raises -> PythonObject:
        """Autogenerate up/down migrations from model structs.

        For each model, compares the struct against the actual DB schema
        and produces a reversible migration:

        - table missing: ``up = [CREATE TABLE ...]``, ``down =
          [DROP TABLE IF EXISTS ...]``.
        - new columns (model only): ``up = [ALTER TABLE ADD COLUMN ...]``,
          ``down = [ALTER TABLE DROP COLUMN ...]``.
        - extra columns (DB only): ``up = [ALTER TABLE DROP COLUMN ...]``,
          ``down = [ALTER TABLE ADD COLUMN ...]`` (type taken from
          ``PRAGMA table_info``).

        *column_types* is an optional Python dict mapping column names to
        SQL types used for ``ADD COLUMN``; without an override the column
        type is derived from the model field (Int → INTEGER, Float64 →
        REAL, Bool → BOOLEAN, String → TEXT) with a type-appropriate
        DEFAULT (``0`` / ``0.0`` / ``''``).  Returns a Python list of
        dicts with keys ``version`` / ``description`` / ``up`` / ``down``;
        versions are ``auto_<table>`` placeholders — use
        :meth:`autogenerate_to_dir` to assign numbered file versions.
        """
        var result = Python.list()

        comptime for i in range(len(Ts)):
            comptime table_name = Ts[i].table_name()
            comptime id_col = Ts[i].id_column()

            var up = Python.list()
            var down = Python.list()

            if not self.table_exists(String(table_name)):
                _ = up.append(self.generate_create_table[Ts[i]]())
                _ = down.append(
                    "DROP TABLE IF EXISTS " + _quote_ident(String(table_name))
                )
            else:
                var d = self.diff[Ts[i]]()
                # New columns (model only) → ADD COLUMN, reversible.
                for j in range(len(d.new_columns)):
                    var col = d.new_columns[j]
                    var col_name = String(col["name"])
                    # Prefer the model-derived type (diff[T]) so autogenerated
                    # ADD COLUMN keeps the declared affinity; the optional
                    # *column_types* override still wins when provided.
                    var col_type = _column_sql_type(
                        col_name, String(col["type"]), column_types
                    )
                    _ = up.append(
                        "ALTER TABLE " + _quote_ident(String(table_name))
                        + " ADD COLUMN " + _quote_ident(col_name) + " " + col_type
                    )
                    _ = down.append(
                        "ALTER TABLE " + _quote_ident(String(table_name))
                        + " DROP COLUMN " + _quote_ident(col_name)
                    )
                # Extra columns (DB only) → DROP COLUMN, reversible.
                for j in range(len(d.extra_columns)):
                    var ci = d.extra_columns[j]
                    var ci_name = String(ci["name"])
                    if ci_name == String(id_col):
                        continue  # never drop the primary key
                    var ci_type = String(ci["type"])
                    if ci_type == "":
                        ci_type = "TEXT"
                    _ = up.append(
                        "ALTER TABLE " + _quote_ident(String(table_name))
                        + " DROP COLUMN " + _quote_ident(ci_name)
                    )
                    _ = down.append(
                        "ALTER TABLE " + _quote_ident(String(table_name))
                        + " ADD COLUMN " + _quote_ident(ci_name) + " " + ci_type
                    )

            if len(up) == 0 and len(down) == 0:
                continue  # no schema drift for this model

            var entry = Python.dict()
            _ = entry.__setitem__(
                "version", value=PythonObject("auto_" + String(table_name))
            )
            _ = entry.__setitem__(
                "description",
                value=PythonObject("Autogenerated from " + String(table_name)),
            )
            _ = entry.__setitem__("up", value=up)
            _ = entry.__setitem__("down", value=down)
            _ = result.append(entry)

        return result

    def autogenerate_to_dir[*Ts: NovaModel](
        mut self, dir_path: String, column_types: Optional[PythonObject] = None
    ) raises -> Int:
        """Autogenerate migrations and write them as versioned script files.

        Calls :meth:`autogenerate` for the given models, assigns the next
        zero‑padded number per script (:func:`next_migration_number`) and
        writes ``<NNN>_<table>.up.sql`` / ``.down.sql`` pairs into
        *dir_path* (created when missing).  Returns the number of script
        files written; models without schema drift produce nothing.
        """
        var migrations = self.autogenerate[*Ts](column_types)
        var count = 0
        for i in range(len(migrations)):
            var mig = migrations[i]
            var number = next_migration_number(dir_path)
            var slug = _migration_slug(String(mig["version"]))
            var script = MigrationScript(
                _pad_number(number) + "_" + slug, String(mig["description"])
            )
            _ = script.write(dir_path, mig["up"], mig["down"])
            count += 1
        return count

    def migrate_dir(mut self, dir_path: String) raises -> Int:
        """Apply every migration script in *dir_path* not yet applied.

        Loads scripts via :func:`load_migration_dir` (ordered by
        version), runs each missing ``up`` inside a transaction and
        records the version.  Returns the number of migrations applied.
        """
        self.ensure_table()
        var scripts = load_migration_dir(dir_path)
        var applied = self.get_applied()
        var _in_list = Python.evaluate("lambda lst, v: int(v in lst)")
        var count = 0

        for i in range(len(scripts)):
            var mig = scripts[i]
            var ver = String(mig["version"])
            var is_applied = Int(py=_in_list(applied, PythonObject(ver)))
            if is_applied != 0:
                continue
            self.engine.driver.begin()
            try:
                var up = mig["up"]
                for k in range(len(up)):
                    var stmt = String(up[k])
                    _ = self.engine.driver.execute(stmt, List[DbValue]())
                var params = List[DbValue]()
                _ = params.append(DbValue.text(ver))
                _ = params.append(DbValue.text(String(mig["description"])))
                _ = self.engine.driver.execute(
                    "INSERT INTO _nova_migrations (version, description) VALUES (?, ?)",
                    params,
                )
                self.engine.driver.commit()
                count += 1
            except:
                self.engine.driver.rollback()
                raise Error("Migration " + ver + " failed — rolled back")

        return count

    def rollback_dir(
        mut self, dir_path: String, target_version: String = ""
    ) raises -> Int:
        """Roll back applied migration scripts in reverse order.

        When *target_version* is empty, every applied script that exists
        in *dir_path* is rolled back (its ``down`` runs, the version
        record is removed).  With a target, only scripts applied *after*
        it are rolled back — the target itself is kept, mirroring
        :meth:`rollback_to`.  Scripts without a ``.down.sql`` twin are
        skipped.  Returns the number of migrations rolled back.
        """
        self.ensure_table()
        var scripts = load_migration_dir(dir_path)
        var applied = self.get_applied()

        var target_idx = -1
        if target_version != "":
            for i in range(len(applied)):
                if String(applied[i]) == target_version:
                    target_idx = i
                    break
            if target_idx < 0:
                return 0  # target never applied — nothing to do

        var to_rollback = Python.list()
        for i in range(len(applied)):
            if i > target_idx:
                _ = to_rollback.append(PythonObject(String(applied[i])))

        var _reversed = Python.evaluate("lambda lst: list(reversed(lst))")(to_rollback)
        var count = 0
        for i in range(len(_reversed)):
            var ver = String(_reversed[i])
            for j in range(len(scripts)):
                var mig = scripts[j]
                if String(mig["version"]) != ver:
                    continue
                var down = mig["down"]
                if len(down) == 0:
                    break  # no down script — cannot roll back
                self.engine.driver.begin()
                try:
                    for k in range(len(down)):
                        var stmt = String(down[k])
                        _ = self.engine.driver.execute(stmt, List[DbValue]())
                    var params = List[DbValue]()
                    _ = params.append(DbValue.text(ver))
                    _ = self.engine.driver.execute(
                        "DELETE FROM _nova_migrations WHERE version = ?", params,
                    )
                    self.engine.driver.commit()
                    count += 1
                except:
                    self.engine.driver.rollback()
                    raise Error("Rollback " + ver + " failed")
                break

        return count


# ── Internal helpers ────────────────────────────────────────────────


def _quote_ident(name: String) raises -> String:
    """Double‑quote an identifier for SQLite."""
    var escaped = PythonObject(name).replace('"', '""')
    return '"' + String(escaped) + '"'

def _mig_to_py_dict(mig: PythonObject) raises -> PythonObject:
    """Convert a Migration to a Python dict (for rollback_to tracking)."""
    var d = Python.dict()
    _ = d.__setitem__("version", value=Python.evaluate("lambda m: m.version")(mig))
    _ = d.__setitem__("description", value=Python.evaluate("lambda m: m.description")(mig))
    _ = d.__setitem__("up", value=Python.evaluate("lambda m: m.up_stmts")(mig))
    _ = d.__setitem__("down", value=Python.evaluate("lambda m: m.down_stmts")(mig))
    return d


def _column_sql_type(
    col_name: String,
    model_type: String,
    column_types: Optional[PythonObject],
) raises -> String:
    """Resolve the SQL type + DEFAULT for a new column.

    Uses the caller's ``column_types`` dict (column name → SQL type)
    verbatim when it contains *col_name*; otherwise derives the clause
    from *model_type* (the SQLite type diff[T] derived from the model
    field), appending ``NOT NULL`` and a type-appropriate DEFAULT so
    ``ADD COLUMN`` succeeds even on non-empty tables.
    """
    if column_types is not None:
        var ct = column_types.value()
        var has = Int(py=Python.evaluate("lambda d, k: int(k in d)")(
            ct, PythonObject(col_name)
        ))
        if has != 0:
            return String(ct[PythonObject(col_name)])
    return (
        model_type
        + " NOT NULL DEFAULT "
        + _sql_default_for_type(model_type)
    )


def _sql_default_for_type(sql_type: String) raises -> String:
    """Return the SQL literal DEFAULT for a SQLite column type.

    Booleans and integers default to ``0``, real/numeric kinds to
    ``0.0``, and everything else (TEXT et al.) to ``''`` — matching
    what sqlite3 would otherwise coerce under the column affinity.
    """
    var upper = String(Python.evaluate("lambda s: str(s).upper()")(
        PythonObject(sql_type)
    ))
    if upper.find("INT") != -1 or upper.find("BOOL") != -1:
        return "0"
    if (
        upper.find("REAL") != -1
        or upper.find("FLOAT") != -1
        or upper.find("DOUBLE") != -1
        or upper.find("NUMERIC") != -1
        or upper.find("DECIMAL") != -1
    ):
        return "0.0"
    return "''"


def _migration_slug(version: String) raises -> String:
    """Derive a safe file slug from an ``auto_<table>`` version."""
    var stripped = String(
        Python.evaluate("lambda v: v[5:] if v.startswith('auto_') else v")(
            PythonObject(version)
        )
    )
    return String(
        Python.evaluate(
            "lambda s: ''.join(c if c.isalnum() else '_' for c in s.lower())"
        )(PythonObject(stripped))
    )


def _pad_number(n: Int) raises -> String:
    """Zero‑pad a migration number to three digits (``7`` → ``007``)."""
    return String(Python.evaluate("lambda n: f'{n:03d}'")(PythonObject(n)))
