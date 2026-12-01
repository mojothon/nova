# ── Migration script tests ────────────────────────────────────────────
# Tests for Alembic-style script files: MigrationScript write/read,
# load_migration_dir ordering, next_migration_number, autogenerate
# (create table / add column / drop column / no-op), migrate_dir and
# rollback_dir against a real temp directory.

from std.python import Python, PythonObject
from std.collections import List, Optional
from nova.orm.rowvalue import DbValue
from nova.orm import (
    NovaModel,
    SQLiteDriver,
    Engine,
    MigrationManager,
    Migration,
    MigrationScript,
    load_migration_dir,
    next_migration_number,
)


def _test_dir() -> String:
    """Temp directory for script files (isolated per run)."""
    return "/tmp/nova_mig_scripts_test"


# ── Test models ──────────────────────────────────────────────────────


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


struct Post(NovaModel):
    var id: Int
    var title: String

    def __init__(out self):
        self.id = 0
        self.title = ""

    @staticmethod
    def table_name() -> String:
        return "posts"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.title)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("title")
        return v


# ── Helpers ─────────────────────────────────────────────────────────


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
        raise Error("FAIL: " + msg + " (expected '" + a + "' == '" + b + "')")


def _stmt_contains(stmts: PythonObject, needle: String) raises -> Bool:
    var found = Int(py=Python.evaluate(
        "lambda l, n: int(any(n in s for s in l))"
    )(stmts, PythonObject(needle)))
    return found != 0


def _apply_sql(mut engine: Engine, sql: String) raises:
    _ = engine.driver.execute(sql, List[DbValue]())


# ── Tests ───────────────────────────────────────────────────────────


def test_script_write_read() raises:
    _rm_dir(_test_dir())
    var up = Python.list()
    _ = up.append("CREATE TABLE demo (id INTEGER PRIMARY KEY, name TEXT)")
    var down = Python.list()
    _ = down.append("DROP TABLE IF EXISTS demo")
    var script = MigrationScript("007_hello", "demo script")
    var base = script.write(_test_dir(), up, down)
    _assert_equal_str(base, "007_hello", "write returns base name")

    var loaded = script.read(_test_dir())
    _assert_equal_str(String(loaded["version"]), "007_hello", "version round-trip")
    _assert_equal_str(String(loaded["description"]), "demo script", "desc round-trip")
    _assert_equal_int(len(loaded["up"]), 1, "up count")
    _assert_equal_int(len(loaded["down"]), 1, "down count")
    _assert_true(
        String(loaded["up"][0]).find("CREATE TABLE demo") != -1,
        "up content preserved",
    )
    _assert_true(
        String(loaded["down"][0]).find("DROP TABLE IF EXISTS demo") != -1,
        "down content preserved",
    )
    _rm_dir(_test_dir())
    print("[OK] test_script_write_read passed")


def test_next_number() raises:
    _rm_dir(_test_dir())
    _assert_equal_int(next_migration_number(_test_dir()), 1, "empty dir starts at 1")
    var up = Python.list()
    _ = up.append("CREATE TABLE x (id INTEGER PRIMARY KEY)")
    var down = Python.list()
    _ = down.append("DROP TABLE IF EXISTS x")
    var s1 = MigrationScript("001_first", "one")
    _ = s1.write(_test_dir(), up, down)
    var s2 = MigrationScript("007_seventh", "seven")
    _ = s2.write(_test_dir(), up, down)
    _assert_equal_int(next_migration_number(_test_dir()), 8, "max+1 after 007")
    _rm_dir(_test_dir())
    print("[OK] test_next_number passed")


def test_autogenerate_create_table() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)

    var migrations = mgr.autogenerate[User]()
    _assert_equal_int(len(migrations), 1, "one migration for missing table")
    _assert_true(_stmt_contains(migrations[0]["up"], "CREATE TABLE"), "up creates table")
    _assert_true(
        _stmt_contains(migrations[0]["down"], "DROP TABLE IF EXISTS \"users\""),
        "down drops table",
    )

    _rm_dir(_test_dir())
    var written = mgr.autogenerate_to_dir[User](_test_dir())
    _assert_equal_int(written, 1, "one script written")
    var scripts = load_migration_dir(_test_dir())
    _assert_equal_int(len(scripts), 1, "one script loaded")
    _assert_equal_str(String(scripts[0]["version"]), "001_users", "script version")

    var applied = mgr.migrate_dir(_test_dir())
    _assert_equal_int(applied, 1, "one migration applied")
    _assert_true(mgr.table_exists("users"), "users table created")
    var again = mgr.migrate_dir(_test_dir())
    _assert_equal_int(again, 0, "no re-apply")
    _rm_dir(_test_dir())
    engine.close()
    print("[OK] test_autogenerate_create_table passed")


def test_autogenerate_add_column() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    _apply_sql(
        engine,
        "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
    )
    var mgr = MigrationManager(engine)

    var migrations = mgr.autogenerate[User]()
    _assert_equal_int(len(migrations), 1, "one migration for new column")
    _assert_true(
        _stmt_contains(migrations[0]["up"], "ADD COLUMN \"email\""),
        "up adds email",
    )
    _assert_true(
        _stmt_contains(migrations[0]["down"], "DROP COLUMN \"email\""),
        "down drops email",
    )

    _rm_dir(_test_dir())
    var written = mgr.autogenerate_to_dir[User](_test_dir())
    _assert_equal_int(written, 1, "one script written")
    var applied = mgr.migrate_dir(_test_dir())
    _assert_equal_int(applied, 1, "applied add-column script")
    var cols = mgr.get_columns("users")
    var has_email = Int(py=Python.evaluate(
        "lambda l, n: int(any(c['name'] == n for c in l))"
    )(cols, PythonObject("email")))
    _assert_true(has_email != 0, "email column now exists")
    _rm_dir(_test_dir())
    engine.close()
    print("[OK] test_autogenerate_add_column passed")


def test_autogenerate_extra_column() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    _apply_sql(
        engine,
        "CREATE TABLE users ("
        + "id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, "
        + "email TEXT NOT NULL, legacy TEXT)",
    )
    var mgr = MigrationManager(engine)

    var migrations = mgr.autogenerate[User]()
    _assert_equal_int(len(migrations), 1, "one migration for extra column")
    _assert_true(
        _stmt_contains(migrations[0]["up"], "DROP COLUMN \"legacy\""),
        "up drops legacy column",
    )
    _assert_true(
        _stmt_contains(migrations[0]["down"], "ADD COLUMN \"legacy\" TEXT"),
        "down restores legacy with pragma type",
    )

    _rm_dir(_test_dir())
    var written = mgr.autogenerate_to_dir[User](_test_dir())
    _assert_equal_int(written, 1, "one script written")
    var applied = mgr.migrate_dir(_test_dir())
    _assert_equal_int(applied, 1, "drop-column script applied")
    var cols = mgr.get_columns("users")
    var has_legacy = Int(py=Python.evaluate(
        "lambda l, n: int(any(c['name'] == n for c in l))"
    )(cols, PythonObject("legacy")))
    _assert_true(has_legacy == 0, "legacy column dropped")
    _rm_dir(_test_dir())
    engine.close()
    print("[OK] test_autogenerate_extra_column passed")


def test_autogenerate_no_changes() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    var mgr = MigrationManager(engine)

    var migrations = mgr.autogenerate[User]()
    _assert_equal_int(len(migrations), 0, "no drift -> no migration")

    _rm_dir(_test_dir())
    var written = mgr.autogenerate_to_dir[User](_test_dir())
    _assert_equal_int(written, 0, "nothing written")
    engine.close()
    print("[OK] test_autogenerate_no_changes passed")


def test_autogenerate_column_types() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    _apply_sql(
        engine,
        "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
    )
    var mgr = MigrationManager(engine)

    var ct = Python.dict()
    _ = ct.__setitem__("email", value=PythonObject("INTEGER"))
    var migrations = mgr.autogenerate[User](column_types=ct)
    _assert_equal_int(len(migrations), 1, "migration present")
    _assert_true(
        _stmt_contains(migrations[0]["up"], "ADD COLUMN \"email\" INTEGER"),
        "column type override applied",
    )

    # Default (no overrides) uses the safe TEXT NOT NULL DEFAULT ''
    var migrations2 = mgr.autogenerate[User]()
    _assert_true(
        _stmt_contains(migrations2[0]["up"], "TEXT NOT NULL DEFAULT ''"),
        "default type when no override",
    )
    engine.close()
    print("[OK] test_autogenerate_column_types passed")


def test_migrate_dir_rollback_dir() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)

    _rm_dir(_test_dir())
    # 001: create a_t ; 002: create b_t
    var up1 = Python.list()
    _ = up1.append("CREATE TABLE a_t (id INTEGER PRIMARY KEY)")
    var down1 = Python.list()
    _ = down1.append("DROP TABLE IF EXISTS a_t")
    var s1 = MigrationScript("001_init", "create a_t")
    _ = s1.write(_test_dir(), up1, down1)

    var up2 = Python.list()
    _ = up2.append("CREATE TABLE b_t (id INTEGER PRIMARY KEY)")
    var down2 = Python.list()
    _ = down2.append("DROP TABLE IF EXISTS b_t")
    var s2 = MigrationScript("002_add", "create b_t")
    _ = s2.write(_test_dir(), up2, down2)

    var applied = mgr.migrate_dir(_test_dir())
    _assert_equal_int(applied, 2, "two migrations applied in order")
    var applied_list = mgr.get_applied()
    _assert_equal_int(len(applied_list), 2, "two versions recorded")
    _assert_true(mgr.table_exists("a_t"), "a_t created")
    _assert_true(mgr.table_exists("b_t"), "b_t created")

    # Roll back to 001: 002 reverts, 001 stays
    var rolled = mgr.rollback_dir(_test_dir(), "001_init")
    _assert_equal_int(rolled, 1, "one migration rolled back")
    _assert_true(not mgr.table_exists("b_t"), "b_t dropped")
    _assert_true(mgr.table_exists("a_t"), "a_t kept")
    var remaining = mgr.get_applied()
    _assert_equal_int(len(remaining), 1, "one version remains")

    # Full rollback: 001 reverts too
    var rolled2 = mgr.rollback_dir(_test_dir())
    _assert_equal_int(rolled2, 1, "second rollback")
    _assert_true(not mgr.table_exists("a_t"), "a_t dropped")
    _assert_equal_int(len(mgr.get_applied()), 0, "no versions remain")
    _rm_dir(_test_dir())
    engine.close()
    print("[OK] test_migrate_dir_rollback_dir passed")




def test_next_number_ignores_non_numeric_files() raises:
    """A ``.up.sql`` file without a numeric prefix must not count.

    The digit-triple guard falls back to ``0`` for a name like
    ``notes.up.sql``; an ``and``→``or`` flip feeds the raw head to
    ``Int()`` and crashes. The next number stays ``max+1`` of the
    numeric files only.
    """
    _rm_dir(_test_dir())
    var up = Python.list()
    _ = up.append("CREATE TABLE x (id INTEGER PRIMARY KEY)")
    var down = Python.list()
    _ = down.append("DROP TABLE IF EXISTS x")
    var s1 = MigrationScript("001_first", "one")
    _ = s1.write(_test_dir(), up, down)
    var os_mod = Python.import_module("os")
    var saved = String(py=os_mod.getcwd())
    _ = os_mod.chdir(_test_dir())
    var notes = Python.import_module("builtins").open("notes.up.sql", "w")
    _ = notes.write("SELECT 1;")
    _ = notes.close()
    # ``n01_mixed``: head ``n01`` — first byte non-digit, last two
    # digits. Any ``and``→``or`` flip in the digit-triple guard makes
    # the condition True and feeds ``n01`` to ``Int()`` → crash.
    var mixed = Python.import_module("builtins").open("n01_mixed.up.sql", "w")
    _ = mixed.write("SELECT 2;")
    _ = mixed.close()
    # ``901_zzz``: head ``901`` — pins the upper digit boundary. The
    # auto flip ``b0 <= 57``→``< 57`` rejects ``'9'`` and the whole
    # numeric-prefix logic collapses to ``0``; the next number must
    # still be ``max + 1`` = 902.
    var nine = Python.import_module("builtins").open("901_zzz.up.sql", "w")
    _ = nine.write("SELECT 3;")
    _ = nine.close()
    _ = os_mod.chdir(saved)
    _assert_equal_int(
        next_migration_number(_test_dir()),
        902,
        "non-numeric files ignored, 901 is the max",
    )
    _rm_dir(_test_dir())



def _test_auto_migration_waves() raises:
    """Witnesses for the migration.mojo auto-mutant classes.

    Sections: the V1 ``rollback_to`` (target found, later versions
    reverted, target kept), ``get_latest_version`` (None before any
    apply, last version after), ``seed`` with an empty list, and
    the extra-column ``down`` rebuild carrying the DB's own type.
    """
    # -- V1 rollback_to --
    var engine = Engine.connect("sqlite:///:memory:")
    var mgr = MigrationManager(engine)
    var migs = Python.list()
    var up1 = Python.list()
    _ = up1.append("CREATE TABLE a_t (id INTEGER PRIMARY KEY)")
    var down1 = Python.list()
    _ = down1.append("DROP TABLE IF EXISTS a_t")
    var d1 = Python.dict()
    _ = d1.__setitem__("version", value=PythonObject("001"))
    _ = d1.__setitem__("description", value=PythonObject("one"))
    _ = d1.__setitem__("up", value=up1)
    _ = d1.__setitem__("down", value=down1)
    _ = migs.append(d1)
    var up2 = Python.list()
    _ = up2.append("CREATE TABLE b_t (id INTEGER PRIMARY KEY)")
    var down2 = Python.list()
    _ = down2.append("DROP TABLE IF EXISTS b_t")
    var d2 = Python.dict()
    _ = d2.__setitem__("version", value=PythonObject("002"))
    _ = d2.__setitem__("description", value=PythonObject("two"))
    _ = d2.__setitem__("up", value=up2)
    _ = d2.__setitem__("down", value=down2)
    _ = migs.append(d2)
    _ = mgr.apply(Migration("001", "one", up1, down1))
    _ = mgr.apply(Migration("002", "two", up2, down2))
    mgr.rollback_to("001", migs)
    _assert_true(not mgr.table_exists("b_t"), "rollback_to drops later table")
    _assert_true(mgr.table_exists("a_t"), "rollback_to keeps target table")
    _assert_equal_int(len(mgr.get_applied()), 1, "target version stays applied")
    engine.close()

    # -- get_latest_version --
    var engine2 = Engine.connect("sqlite:///:memory:")
    var mgr2 = MigrationManager(engine2)
    var none_check = Python.evaluate(
        "lambda v: v is None"
    )
    var is_none = Int(
        py=Python.int(none_check(mgr2.get_latest_version()))
    )
    _assert_true(is_none == 1, "no history means latest is None")
    var up3 = Python.list()
    _ = up3.append("CREATE TABLE c_t (id INTEGER PRIMARY KEY)")
    var down3 = Python.list()
    _ = down3.append("DROP TABLE IF EXISTS c_t")
    _ = mgr2.apply(Migration("003", "three", up3, down3))
    _assert_equal_str(String(mgr2.get_latest_version()), "003", "latest is last applied")
    engine2.close()

    # -- seed: empty list is a no-op --
    var engine3 = Engine.connect("sqlite:///:memory:")
    var mgr3 = MigrationManager(engine3)
    var empty = Python.list()
    _assert_equal_int(mgr3.seed[User](empty), 0, "empty seed list inserts nothing")
    engine3.close()

    # -- extra column down rebuild keeps the DB type --
    var engine4 = Engine.connect("sqlite:///:memory:")
    _apply_sql(
        engine4,
        "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, "
        + "name TEXT NOT NULL, legacy INTEGER)",
    )
    var mgr4 = MigrationManager(engine4)
    var m4 = mgr4.autogenerate[User]()
    _assert_true(
        _stmt_contains(m4[0]["down"], "ADD COLUMN \"legacy\" INTEGER"),
        "down rebuilds extra column with its DB type",
    )
    engine4.close()

def test_down_filename() raises:
    """The down migration file carries the .down.sql suffix."""
    var script = MigrationScript("007_hello", "demo")
    _assert_true(
        script.down_filename().endswith(".down.sql"),
        "down filename ends with .down.sql: " + script.down_filename(),
    )

def main() raises:
    test_down_filename()
    print("=== Migration Script Tests ===")
    print()
    test_script_write_read()
    test_next_number()
    test_next_number_ignores_non_numeric_files()
    test_autogenerate_create_table()
    test_autogenerate_add_column()
    test_autogenerate_extra_column()
    test_autogenerate_no_changes()
    test_autogenerate_column_types()
    test_migrate_dir_rollback_dir()
    _test_auto_migration_waves()
    print()
    print("─" * 60)
    print("ALL MIGRATION SCRIPT TESTS PASSED (8/8)")
