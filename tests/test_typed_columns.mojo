# ── Test: ORM typed column DDL — B1 DX 摩擦修复 ──────────────────────
# SQLite/PG create_table DDL must derive column types from the Mojo
# field type (Int → INTEGER/BIGINT, Float64 → REAL/DOUBLE PRECISION,
# Bool → BOOLEAN, String → TEXT) so driver results come back as native
# int/float/bool instead of text.

from std.python import Python, PythonObject
from nova.orm import Engine, TypedRow, typed_rows
from nova.orm.model import (
    NovaModel,
    comptime_column_defs,
    comptime_pg_column_defs,
    comptime_sqlite_type,
)
from nova.orm.rowvalue import KIND_INT
from nova.testing.check import check

# ── Test model with typed fields ─────────────────────────────────────
struct Item(NovaModel):
    var id: Int
    var name: String
    var qty: Int
    var price: Float64
    var ratio: Float32
    var active: Bool
    var note: String
    var tag: Int64

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.qty = 0
        self.price = 0.0
        self.ratio = 0.0
        self.active = False
        self.note = ""
        self.tag = 0

    @staticmethod
    def table_name() -> String:
        return "b1_items"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.qty)
        _ = v.append(self.price)
        _ = v.append(self.ratio)
        _ = v.append(self.active)
        _ = v.append(self.note)
        _ = v.append(self.tag)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("qty")
        _ = v.append("price")
        _ = v.append("ratio")
        _ = v.append("active")
        _ = v.append("note")
        _ = v.append("tag")
        return v


# ── 1. comptime mapping functions ────────────────────────────────────
def _check_mapping() raises:
    check(String(comptime_sqlite_type[Int]()) == "INTEGER", "Int -> INTEGER")
    check(String(comptime_sqlite_type[Int64]()) == "INTEGER", "Int64 -> INTEGER")
    check(String(comptime_sqlite_type[Float64]()) == "REAL", "Float64 -> REAL")
    check(String(comptime_sqlite_type[Float32]()) == "REAL", "Float32 -> REAL")
    check(String(comptime_sqlite_type[Bool]()) == "BOOLEAN", "Bool -> BOOLEAN")
    check(String(comptime_sqlite_type[String]()) == "TEXT", "String -> TEXT")
    print("[OK] comptime_sqlite_type mapping (Int/Int64/Float64/Float32/Bool/String)")


# ── 2. DDL text carries typed columns ────────────────────────────────
def _check_ddl() raises:
    var sqlite_ddl = comptime_column_defs[Item]()
    check(
        sqlite_ddl.find("name TEXT NOT NULL") >= 0,
        "sqlite: name TEXT, got: " + sqlite_ddl,
    )
    check(
        sqlite_ddl.find("qty INTEGER NOT NULL") >= 0,
        "sqlite: qty INTEGER, got: " + sqlite_ddl,
    )
    check(
        sqlite_ddl.find("price REAL NOT NULL") >= 0,
        "sqlite: price REAL, got: " + sqlite_ddl,
    )
    check(
        sqlite_ddl.find("active BOOLEAN NOT NULL") >= 0,
        "sqlite: active BOOLEAN, got: " + sqlite_ddl,
    )
    check(
        sqlite_ddl.find("note TEXT NOT NULL") >= 0,
        "sqlite: note TEXT, got: " + sqlite_ddl,
    )

    var pg_ddl = comptime_pg_column_defs[Item]()
    check(
        pg_ddl.find("qty BIGINT NOT NULL") >= 0,
        "pg: qty BIGINT, got: " + pg_ddl,
    )
    check(
        pg_ddl.find("price DOUBLE PRECISION NOT NULL") >= 0,
        "pg: price DOUBLE PRECISION, got: " + pg_ddl,
    )
    check(
        pg_ddl.find("ratio REAL NOT NULL") >= 0,
        "pg: ratio REAL, got: " + pg_ddl,
    )
    check(
        pg_ddl.find("active BOOLEAN NOT NULL") >= 0,
        "pg: active BOOLEAN, got: " + pg_ddl,
    )
    print("[OK] typed CREATE TABLE DDL (sqlite + pg dialects)")


# ── 3. Live round-trip: values come back native, not text ────────────
def _check_roundtrip() raises:
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[Item]()

    var item = Item()
    item.name = "widget"
    item.qty = 42
    item.price = 19.99
    item.ratio = 0.5
    item.active = True
    item.note = "x"
    item.tag = 9223372036854775807  # Int64 max
    var new_id = engine.save[Item](item)
    check(new_id == 1, "inserted id 1, got " + String(new_id))

    var row = engine.find_by_id[Item](new_id)
    # row = [id, name, qty, price, ratio, active, note, tag]

    # B2 typed row: name-based, typed accessors — no `Int(py=...) != 0`.
    var tr = TypedRow[Item].from_row(row.copy())
    check(tr.get_str("name") == "widget", "typed name roundtrip")
    check(tr.get_int("qty") == 42, "typed qty roundtrip, got " + String(tr.get_int("qty")))
    check(tr.get_float("price") == 19.99, "typed price roundtrip")
    check(tr.get_float32("ratio") == 0.5, "typed ratio(Float32) roundtrip")
    check(tr.get_bool("active"), "typed active roundtrip true (no !=0 needed)")
    check(tr.get_str("note") == "x", "typed note roundtrip")
    check(tr.get_int("tag") == 9223372036854775807, "typed tag(Int64) roundtrip")
    check(tr.get_int("id") == 1, "typed id accessor")
    check(tr.cell("name").as_text() == "widget", "raw cell accessor")

    # Round-trip False as well (Bool must survive 0 → false).
    item.active = False
    var id2 = engine.save[Item](item)
    var tr2 = TypedRow[Item].from_row(engine.find_by_id[Item](id2))
    check(not tr2.get_bool("active"), "typed active roundtrip false")

    # typed_rows: the batch wrapper returns List[TypedRow[T]] by move.
    # Regression: `return out` (implicit copy) is illegal because
    # List[TypedRow[T]] is not ImplicitlyCopyable — 0.13.0 期只在全包
    # precompile 时暴露(单文件测试从未调用该函数)。此处功能调用让
    # list-return 路径在每次按文件编译时也被实例化,提前兜住同类回归。
    var all_rows = engine.find_all[Item]()
    var trs = typed_rows[Item](all_rows)
    check(len(trs) == 2, "typed_rows wraps all rows, got " + String(len(trs)))
    var active_count = 0
    for i in range(len(trs)):
        check(trs[i].get_int("id") > 0, "typed_rows element has typed id")
        check(trs[i].get_int("qty") == 42, "typed_rows element typed qty")
        check(trs[i].get_str("name") == "widget", "typed_rows element typed name")
        if trs[i].get_bool("active"):
            active_count += 1
    check(active_count == 1, "typed_rows: exactly one active row across batch")

    # A typo in the column name must raise, not silently mis-read.
    var raised = False
    try:
        var _b = tr.get_bool("activ")
    except:
        raised = True
    check(raised, "unknown column raises")

    # Raw cell access stays supported (back-compat).
    var rname = row[1].as_text()
    var ractive = row[5].as_bool()
    check(rname == "widget", "raw name roundtrip")
    check(ractive, "raw active roundtrip")

    # The B1 regression: numeric cells must NOT be strings anymore.
    # The cell carries its own kind now, so this is a direct assertion
    # rather than a Python type() probe on a tuple element — and it is
    # checked on the raw path too, where a string would still sneak in.
    check(row[2].kind == KIND_INT, "qty cell carries integer kind, not text")
    check(row[2].as_int() == tr.get_int("qty"), "raw and typed paths agree on qty")
    print("[OK] live round-trip returns integer/float cells; TypedRow accessors typed")
    print("[OK] raw cell path unchanged (back-compat)")

    engine.drop_table[Item]()


def main() raises:
    _check_mapping()
    _check_ddl()
    _check_roundtrip()
    print("[PASS] B1 typed ORM columns")
