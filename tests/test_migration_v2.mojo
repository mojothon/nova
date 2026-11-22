# ── Migration V2 tests ───────────────────────────────────────────────
# Tests for rollback_to, get_history, seed, generate_create_table,
# generate_migration_sql.

from std.collections import List
from std.python import Python, PythonObject
from nova.orm.rowvalue import DbValue
from nova.orm.migration import (
    MigrationScript,
    _column_sql_type,
    _migration_slug,
    _pad_number,
    _quote_ident,
    _sql_default_for_type,
)
from nova.orm import (
    NovaModel,
    SQLiteDriver,
    Engine,
    Migration,
    MigrationManager,
    TypedRow,
)


# ── Test model ──────────────────────────────────────────────────────


struct User(NovaModel):
    var id: Int
    var name: String
    var email: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        return v


# Typed model: ADD COLUMN must preserve the declared affinity (not TEXT).
struct Product(NovaModel):
    var id: Int
    var name: String
    var qty: Int
    var price: Float64
    var active: Bool

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.qty = 0
        self.price = 0.0
        self.active = False

    @staticmethod
    def table_name() -> String:
        return "products"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(Python.int(self.qty))
        _ = v.append(Python.float(self.price))
        _ = v.append(PythonObject(Bool(self.active)))
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("qty")
        _ = v.append("price")
        _ = v.append("active")
        return v


# ── Helpers ─────────────────────────────────────────────────────────


def _make_migration(ver: String, desc: String) raises -> PythonObject:
    var d = Python.dict()
    _ = d.__setitem__("version", value=PythonObject(ver))
    _ = d.__setitem__("description", value=PythonObject(desc))
    var up = Python.list()
    var up_sql = "CREATE TABLE IF NOT EXISTS " + ver + "_t (id INTEGER PRIMARY KEY)"
    _ = up.append(PythonObject(up_sql))
    _ = d.__setitem__("up", value=up)
    var down = Python.list()
    var down_sql = "DROP TABLE IF EXISTS " + ver + "_t"
    _ = down.append(PythonObject(down_sql))
    _ = d.__setitem__("down", value=down)
    return d


def _rm_dir(path: String) raises:
    _ = Python.evaluate(
        "lambda p: __import__('shutil').rmtree(p, ignore_errors=True)"
    )(PythonObject(path))


def _assert_true(v: Bool, msg: String) raises:
    if not v:
        raise Error("FAIL: " + msg)


def _assert_equal_int(a: Int, b: Int, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg + " (expected " + String(
            Python.evaluate("lambda x: str(x)")(Python.int(a))
        ) + " == " + String(
            Python.evaluate("lambda x: str(x)")(Python.int(b))
        ) + ")")


def _assert_equal_str(a: String, b: String, msg: String) raises:
    if a != b:
        raise Error("FAIL: " + msg)


def _check(v: Bool) raises:
    _assert_true(v, "check failed")


# ── Tests ───────────────────────────────────────────────────────────


def test_get_history() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()

    var up = Python.list()
    _ = up.append("CREATE TABLE IF NOT EXISTS hist_test (id INTEGER PRIMARY KEY)")
    var down = Python.list()
    _ = down.append("DROP TABLE IF EXISTS hist_test")
    var m = Migration("001_hist", "history test", up, down)
    mgr.apply(m)

    var history = mgr.get_history()
    _assert_equal_int(len(history), 1, "history count")
    var entry = history[0]
    _assert_equal_str(String(entry["version"]), "001_hist", "history version")
    _assert_equal_str(String(entry["description"]), "history test", "history desc")
    _assert_true(String(entry["applied_at"]).byte_length() > 0, "applied_at not empty")

    engine.close()
    print("[OK] test_get_history passed")


def test_get_latest_version() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()

    var up = Python.list()
    _ = up.append("CREATE TABLE IF NOT EXISTS v1_t (id INTEGER PRIMARY KEY)")
    var down = Python.list()
    _ = down.append("DROP TABLE IF EXISTS v1_t")
    mgr.apply(Migration("001_v", "v1", up, down))
    mgr.apply(Migration("002_v", "v2", up, down))

    var latest = mgr.get_latest_version()
    _assert_true(len(latest) > 0, "latest not empty")
    _assert_equal_str(String(latest), "002_v", "latest version")

    engine.close()
    print("[OK] test_get_latest_version passed")


def test_rollback_to() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()

    # Create tables with distinct names using raw SQL (no PythonObject round-trip issues)
    var up1 = Python.list()
    _ = up1.append(PythonObject("CREATE TABLE IF NOT EXISTS rb1_t (id INTEGER PRIMARY KEY)"))
    var down1 = Python.list()
    _ = down1.append(PythonObject("DROP TABLE IF EXISTS rb1_t"))
    var up2 = Python.list()
    _ = up2.append(PythonObject("CREATE TABLE IF NOT EXISTS rb2_t (id INTEGER PRIMARY KEY)"))
    var down2 = Python.list()
    _ = down2.append(PythonObject("DROP TABLE IF EXISTS rb2_t"))
    var up3 = Python.list()
    _ = up3.append(PythonObject("CREATE TABLE IF NOT EXISTS rb3_t (id INTEGER PRIMARY KEY)"))
    var down3 = Python.list()
    _ = down3.append(PythonObject("DROP TABLE IF EXISTS rb3_t"))

    var m1 = Migration("001_rb", "RB test 1", up1, down1)
    var m2 = Migration("002_rb", "RB test 2", up2, down2)
    var m3 = Migration("003_rb", "RB test 3", up3, down3)
    mgr.apply(m1)
    mgr.apply(m2)
    mgr.apply(m3)
    _assert_equal_int(len(mgr.get_applied()), 3, "3 migrations applied")

    # Build dict list for rollback_to (matching the above SQL)
    var mig_list = Python.list()
    var d1 = Python.dict()
    _ = d1.__setitem__("version", value=PythonObject("001_rb"))
    _ = d1.__setitem__("description", value=PythonObject("RB test 1"))
    _ = d1.__setitem__("up", value=up1)
    _ = d1.__setitem__("down", value=down1)
    _ = mig_list.append(d1)
    var d2 = Python.dict()
    _ = d2.__setitem__("version", value=PythonObject("002_rb"))
    _ = d2.__setitem__("description", value=PythonObject("RB test 2"))
    _ = d2.__setitem__("up", value=up2)
    _ = d2.__setitem__("down", value=down2)
    _ = mig_list.append(d2)
    var d3 = Python.dict()
    _ = d3.__setitem__("version", value=PythonObject("003_rb"))
    _ = d3.__setitem__("description", value=PythonObject("RB test 3"))
    _ = d3.__setitem__("up", value=up3)
    _ = d3.__setitem__("down", value=down3)
    _ = mig_list.append(d3)

    # Rollback to 001_rb: should keep 001, remove 002 and 003
    mgr.rollback_to("001_rb", mig_list)
    var applied = mgr.get_applied()
    _assert_equal_int(len(applied), 1, "rolled back to 1")
    var _in_list = Python.evaluate("lambda lst, v: int(v in lst)")
    _assert_true(Int(py=_in_list(applied, "001_rb")) == 1, "001_rb kept")
    _assert_true(Int(py=_in_list(applied, "002_rb")) == 0, "002_rb removed")
    _assert_true(Int(py=_in_list(applied, "003_rb")) == 0, "003_rb removed")

    engine.close()
    print("[OK] test_rollback_to passed")


def test_seed_data() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    var mgr = MigrationManager(engine)

    var data = Python.list()
    var row1 = Python.dict()
    _ = row1.__setitem__("name", value=PythonObject("Alice"))
    _ = row1.__setitem__("email", value=PythonObject("alice@x.com"))
    _ = data.append(row1)
    var row2 = Python.dict()
    _ = row2.__setitem__("name", value=PythonObject("Bob"))
    _ = row2.__setitem__("email", value=PythonObject("bob@x.com"))
    _ = data.append(row2)

    var count = mgr.seed[User](data)
    _assert_equal_int(count, 2, "seed count")

    var all_rows = engine.find_all[User]()
    _assert_equal_int(len(all_rows), 2, "users count after seed")
    _assert_equal_str(all_rows[0][1].as_text(), "Alice", "first user name")
    _assert_equal_str(all_rows[1][1].as_text(), "Bob", "second user name")

    engine.close()
    print("[OK] test_seed_data passed")


def test_generate_create_table() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()

    # Table doesn't exist yet → default column types
    var sql = mgr.generate_create_table[User]()
    _assert_true(sql.byte_length() > 0, "generate_create_table non-empty")

    # Verify table name
    var has_create = Int(py=Python.int(
        Python.evaluate("lambda s: int(s.find('CREATE TABLE') != -1)")(PythonObject(sql))
    ))
    _assert_true(has_create != 0, "contains CREATE TABLE")

    # Create the table using the generated SQL
    _ = engine.driver.execute(sql, List[DbValue]())
    _assert_true(mgr.table_exists("users"), "table created from SQL")

    engine.close()
    print("[OK] test_generate_create_table passed")


def test_generate_create_table_pragma_types_wins() raises:
    """A pre-existing table's PRAGMA types override the Mojo defaults.

    When the table already exists, ``generate_create_table`` derives
    each column type from ``PRAGMA table_info`` — a column stored as
    ``VARCHAR(30)`` must re-emit ``VARCHAR(30)``, not the comptime
    ``TEXT`` default. The pragma-branch guard was never executed with
    types that DIFFER from the defaults, so disabling it was invisible.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()

    _ = engine.driver.execute(
        "CREATE TABLE users (id INTEGER PRIMARY KEY, name VARCHAR(30) NOT NULL)",
        List[DbValue](),
    )
    var regen = mgr.generate_create_table[User]()
    _assert_true(
        Int(
            py=Python.int(
                Python.evaluate(
                    "lambda s: int(s.find('VARCHAR(30)') != -1)"
                )(PythonObject(regen))
            )
        )
            != 0,
        "the pragma type re-emits verbatim: " + String(regen),
    )

    engine.close()
    print("[OK] test_generate_create_table_pragma_types_wins passed")


def test_generate_migration_sql_no_table() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    var sql = mgr.generate_migration_sql[User]()
    var found = Int(py=Python.int(
        Python.evaluate("lambda s: int(s.find('does not exist') != -1)")(PythonObject(sql))
    ))
    _assert_true(found != 0, "table not exist hint")

    engine.close()
    print("[OK] test_generate_migration_sql_no_table passed")


def test_generate_migration_sql_no_changes() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    var mgr = MigrationManager(engine)
    var sql = mgr.generate_migration_sql[User]()
    var found = Int(py=Python.int(
        Python.evaluate("lambda s: int(s.find('No schema changes') != -1)")(PythonObject(sql))
    ))
    _assert_true(found != 0, "no changes hint")

    engine.close()
    print("[OK] test_generate_migration_sql_no_changes passed")


def test_generate_migration_sql_with_changes() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    # Create table with manually specified columns (not using model)
    _ = engine.driver.execute(
        "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
        List[DbValue](),
    )
    var mgr = MigrationManager(engine)

    var sql = mgr.generate_migration_sql[User]()
    # Verify non-empty SQL result
    _assert_true(sql.byte_length() > 0, "migration SQL non-empty")

    engine.close()
    print("[OK] test_generate_migration_sql_with_changes passed")


def test_generate_migration_sql_typed_add_column() raises:
    """ADD COLUMN keeps model-derived type (Int/REAL/Bool), not TEXT."""
    var engine = Engine.connect("sqlite:///:memory:")
    # Older schema: products table without qty/price/active yet.
    _ = engine.driver.execute(
        "CREATE TABLE products (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
        List[DbValue](),
    )
    var mgr = MigrationManager(engine)
    var sql = mgr.generate_migration_sql[Product]()
    _assert_true(
        Int(py=Python.evaluate("lambda s: int('qty INTEGER NOT NULL DEFAULT 0' in s)")(PythonObject(sql))) != 0,
        "ADD COLUMN qty INTEGER (got: " + sql + ")",
    )
    _assert_true(
        Int(py=Python.evaluate("lambda s: int('price REAL NOT NULL DEFAULT 0.0' in s)")(PythonObject(sql))) != 0,
        "ADD COLUMN price REAL",
    )
    _assert_true(
        Int(py=Python.evaluate("lambda s: int('active BOOLEAN NOT NULL DEFAULT 0' in s)")(PythonObject(sql))) != 0,
        "ADD COLUMN active BOOLEAN",
    )

    # Executing auto_migrate applies the typed columns for real.
    var executed = mgr.auto_migrate[Product]()
    _assert_equal_int(len(executed), 3, "auto_migrate ran 3 ALTERs")

    # Round-trip a typed row: sqlite stores BOOLEAN as 0/1; TypedRow reads Bool.
    var params = List[DbValue]()
    _ = params.append(DbValue.text("widget"))
    _ = params.append(DbValue.integer(Int64(7)))
    _ = params.append(DbValue.real(3.5))
    _ = params.append(DbValue.integer(Int64(1)))  # BOOLEAN is stored 0/1
    _ = engine.driver.execute(
        "INSERT INTO products (name, qty, price, active) VALUES (?, ?, ?, ?)", params
    )
    # Second row omits active → BOOLEAN DEFAULT 0 → False.
    var p2 = List[DbValue]()
    _ = p2.append(DbValue.text("plain"))
    _ = p2.append(DbValue.integer(Int64(1)))
    _ = p2.append(DbValue.real(0.0))
    _ = engine.driver.execute(
        "INSERT INTO products (name, qty, price) VALUES (?, ?, ?)", p2
    )

    var rows = engine.find_all[Product]()
    _assert_equal_int(len(rows), 2, "two rows after migration")
    var tr = TypedRow[Product].from_row(rows[0].copy())
    _assert_true(tr.get_bool("active"), "active round-trip True through BOOLEAN col")
    _assert_equal_int(tr.get_int("qty"), 7, "qty round-trip")
    var tr2 = TypedRow[Product].from_row(rows[1].copy())
    _assert_true(not tr2.get_bool("active"), "missing active uses DEFAULT 0 → False")

    engine.close()
    print("[OK] test_generate_migration_sql_typed_add_column passed")


def test_seed_empty_data() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    var mgr = MigrationManager(engine)
    var data = Python.list()
    var count = mgr.seed[User](data)
    _assert_equal_int(count, 0, "seed empty = 0")
    engine.close()
    print("[OK] test_seed_empty_data passed")


def test_get_history_empty() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()
    var history = mgr.get_history()
    _assert_equal_int(len(history), 0, "empty history")
    engine.close()
    print("[OK] test_get_history_empty passed")


def test_migration_sql_helpers() raises:
    """The SQL-literal helpers the schema diff leans on, pinned directly.

    The typed ADD COLUMN test covers INT/REAL/BOOLEAN through real
    models — but the TEXT default (an empty string literal), the
    remaining numeric kinds (DOUBLE/NUMERIC), the ``column_types``
    override winning verbatim, the file slug sanitizer, and the
    three-digit padding were never looked at.
    """
    # type-appropriate DEFAULT literals
    _assert_true(_sql_default_for_type("TEXT") == "''", "TEXT defaults to an empty literal")
    _assert_true(_sql_default_for_type("VARCHAR(255)") == "''", "VARCHAR defaults to an empty literal")
    _assert_true(_sql_default_for_type("BOOLEAN") == "0", "BOOLEAN defaults to 0")
    _assert_true(_sql_default_for_type("BIGINT") == "0", "BIGINT defaults to 0")
    _assert_true(_sql_default_for_type("DOUBLE PRECISION") == "0.0", "DOUBLE defaults to 0.0")
    _assert_true(_sql_default_for_type("NUMERIC") == "0.0", "NUMERIC defaults to 0.0")

    # a caller-supplied column_types entry wins verbatim — no NOT NULL
    # or DEFAULT is appended to it
    var ct = Python.dict()
    _ = ct.__setitem__(PythonObject("qty"), value=PythonObject("INTEGER"))
    _assert_true(
        _column_sql_type("qty", "TEXT", Optional[PythonObject](ct)) == "INTEGER",
        "the caller's column type is used verbatim",
    )
    # and a name not in the dict falls back to the model-derived clause
    _assert_true(
        _column_sql_type("other", "INTEGER", Optional[PythonObject](ct))
        == "INTEGER NOT NULL DEFAULT 0",
        "the model-derived clause appends NOT NULL DEFAULT",
    )

    # slug: the auto_ prefix is stripped, everything non-alnum becomes _
    _assert_true(_migration_slug("auto_users_v2") == "users_v2", "the auto_ prefix is stripped")
    _assert_true(
        _migration_slug("Auto Backup 2!") == "auto_backup_2_",
        "case is lowered and non-alnum becomes _",
    )

    # three-digit padding
    _assert_true(_pad_number(7) == "007", "7 pads to 007")
    _assert_true(_pad_number(42) == "042", "42 pads to 042")
    _assert_true(_pad_number(137) == "137", "137 stays 137")

    # identifier quoting doubles embedded quotes
    _assert_true(
        _quote_ident('my"stmt') == '\"my\""stmt\"',
        "an embedded quote is doubled per SQLite rules"
    )


def test_rollback_dir_target_is_first() raises:
    """The rollback_dir twin with the FIRST version as target reverts
    exactly the versions applied after it. The target-index guard is
    ``< 0`` — at index 0 it must NOT read 'never applied', and the
    scan must pick up versions strictly after the target, not
    before it. The v2 suite only ever exercised rollback_to; the
    directory-based twin was blind.
    """
    _rm_dir("/tmp/nova_mig_v2_rb_dir")
    var d = "/tmp/nova_mig_v2_rb_dir"
    var up1 = Python.list()
    _ = up1.append("CREATE TABLE rbv1_t (id INTEGER PRIMARY KEY)")
    var down1 = Python.list()
    _ = down1.append("DROP TABLE IF EXISTS rbv1_t")
    var s1 = MigrationScript("001_v2rb", "create rbv1_t")
    _ = s1.write(d, up1, down1)
    var up2 = Python.list()
    _ = up2.append("CREATE TABLE rbv2_t (id INTEGER PRIMARY KEY)")
    var down2 = Python.list()
    _ = down2.append("DROP TABLE IF EXISTS rbv2_t")
    var s2 = MigrationScript("002_v2rb", "create rbv2_t")
    _ = s2.write(d, up2, down2)

    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    _assert_equal_int(mgr.migrate_dir(d), 2, "two scripts applied")

    # target IS the first version — index 0, not 'never applied'
    _assert_equal_int(mgr.rollback_dir(d, "001_v2rb"), 1,
        "exactly the version after the target rolled back")
    _assert_true(not mgr.table_exists("rbv2_t"), "rbv2_t dropped")
    _assert_true(mgr.table_exists("rbv1_t"), "rbv1_t kept")
    _assert_equal_int(len(mgr.get_applied()), 1, "target remains")

    _rm_dir(d)
    engine.close()
    print("[OK] test_rollback_dir_target_is_first passed")


def main() raises:
    print("=== Migration V2 Tests ===")
    print()
    test_rollback_dir_target_is_first()
    test_generate_create_table_pragma_types_wins()
    test_get_history()
    test_get_latest_version()
    test_rollback_to()
    test_seed_data()
    test_seed_empty_data()
    test_get_history_empty()
    test_generate_create_table()
    test_generate_migration_sql_no_table()
    test_generate_migration_sql_no_changes()
    test_generate_migration_sql_with_changes()
    test_generate_migration_sql_typed_add_column()
    test_migration_sql_helpers()
    print()
    print("─" * 60)
    print("ALL MIGRATION V2 TESTS PASSED (11/11)")
