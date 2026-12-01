# ── Nova ORM compilation + runtime test ──────────────────────────────
# Verifies that the entire ``nova.db`` package compiles cleanly
# under Mojo 1.0b2 and that the core API works end‑to‑end.
#
# V1.0 Query Builder additions: OR conditions, filter_between,
# filter_raw, select(), group_by(), having(), update(), delete(),
# exists().

from std.python import Python, PythonObject
from nova.orm import (
    DatabaseDriver,
    NovaModel,
    SQLiteDriver,
    Engine,
    Query,
    Session,
)
from nova.testing.check import check
from nova.orm.engine import Engine as EngineT
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.query import _quote_ident
from nova.orm.model import comptime_sqlite_type, _comptime_pg_type


# ── Test model ─────────────────────────────────────────────────────
struct User(NovaModel):
    var id: Int
    var name: String
    var email: String
    var role: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""
        self.role = "user"

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        _ = v.append(self.role)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        _ = v.append("role")
        return v


# ── Helper: insert test rows ──────────────────────────────────────
def _seed_users(mut engine: Engine) raises:
    var names = Python.list()
    _ = names.append("Alice")
    _ = names.append("Bob")
    _ = names.append("Charlie")
    _ = names.append("Diana")
    _ = names.append("Eve")

    var emails = Python.list()
    _ = emails.append("alice@x.com")
    _ = emails.append("bob@x.com")
    _ = emails.append("charlie@x.com")
    _ = emails.append("diana@x.com")
    _ = emails.append("eve@x.com")

    var roles = Python.list()
    _ = roles.append("admin")
    _ = roles.append("user")
    _ = roles.append("viewer")
    _ = roles.append("admin")
    _ = roles.append("user")

    for i in range(len(names)):
        var u = User()
        u.name = String(names[i])
        u.email = String(emails[i])
        u.role = String(roles[i])
        _ = engine.save[User](u)


def test_query_builder_sql_text() raises:
    """The generated SQL text itself — engine tests only see results.

    Every engine test drives the builder through SQLite and asserts
    row counts: the SQL the builder emits was never looked at.  The
    WHERE join logic (first condition bare, subsequent AND, OR
    override), the parameter ORDER (SET values before WHERE values in
    UPDATE; HAVING params appended after WHERE params), the DESC
    keyword, and identifier quoting all live here — a drift changes
    semantics without breaking any row count.
    """
    # bare first condition, AND join, param order
    var q = Query[User]()
    q.filter_eq("role", "admin")
    q.filter_gt("id", 0)
    var b = q._build()
    check(
        String(b[0])
        == 'SELECT id, name, email, role FROM "users" WHERE "role" = ? AND "id" > ?',
        "AND join SQL: " + String(b[0]),
    )
    check(String(b[1][0]) == "admin", "first param is the eq value")
    check(String(b[1][1]) == "0", "second param is the gt value")

    # OR override: the second condition joins with OR, not AND
    var q2 = Query[User]()
    q2.filter_eq("role", "admin")
    q2.or_filter_gt("id", 0)
    var b2 = q2._build()
    check(
        String(b2[0])
        == 'SELECT id, name, email, role FROM "users" WHERE "role" = ? OR "id" > ?',
        "OR join SQL: " + String(b2[0]),
    )

    # partial columns, ORDER BY DESC, LIMIT/OFFSET
    var q3 = Query[User]()
    q3.select_col("name")
    q3.order_by_desc("id")
    q3.limit(5)
    q3.offset(10)
    var b3 = q3._build()
    check(
        String(b3[0])
        == 'SELECT "name" FROM "users" ORDER BY "id" DESC LIMIT 5 OFFSET 10',
        "select/order/limit SQL: " + String(b3[0]),
    )

    # GROUP BY + HAVING: HAVING params come after WHERE params
    var q4 = Query[User]()
    q4.filter_eq("role", "admin")
    q4.group_by("role")
    q4.having("COUNT(*) > ?", 1)
    var b4 = q4._build()
    check(
        String(b4[0])
        == 'SELECT id, name, email, role FROM "users" WHERE "role" = ? GROUP BY "role" HAVING COUNT(*) > ?',
        "group/having SQL: " + String(b4[0]),
    )
    check(String(b4[1][0]) == "admin", "WHERE param comes first")
    check(String(b4[1][1]) == "1", "HAVING param comes after")

    # UPDATE: SET values before WHERE values, in dict order
    var q5 = Query[User]()
    q5.filter_eq("id", 7)
    var data = Python.dict()
    _ = data.__setitem__(PythonObject("name"), value=PythonObject("Frank"))
    _ = data.__setitem__(PythonObject("role"), value=PythonObject("viewer"))
    var b5 = q5._build_update(data)
    check(
        String(b5[0])
        == 'UPDATE "users" SET "name" = ?, "role" = ? WHERE "id" = ?',
        "update SQL: " + String(b5[0]),
    )
    check(String(b5[1][0]) == "Frank", "SET param 0")
    check(String(b5[1][1]) == "viewer", "SET param 1")
    check(String(b5[1][2]) == "7", "WHERE param trails the SET params")

    # identifier quoting doubles embedded quotes
    check(
        _quote_ident('my"stmt') == '"my""stmt"',
        "an embedded quote is doubled per SQLite rules",
    )

    # the Engine struct carries its OWN copy of the quoter (a
    # method, not the query-module function) — pinned separately
    check(
        Engine[SQLiteFFIDriver]._quote_ident('my"stmt')
            == '"my""stmt"',
        "the Engine method copy escapes embedded quotes",
    )

    # the Engine plural quoter is a FOURTH copy — escaping and
    # per-index order pinned together
    var names = Python.list()
    names.append("a\"b")
    names.append("plain")
    var quoted = Engine[SQLiteFFIDriver]._quote_idents(names)
    check(String(quoted[0]) == '"a""b"' and String(quoted[1]) == '"plain"',
        "the Engine plural quoter escapes and keeps call order")


def test_bare_query_operates_on_whole_table() raises:
    """The count/exists/update/delete quartet with NO filters hits the bare-SQL arm.

    Every existing call site carries a ``filter_eq``, so the four
    ``if len(...) > 0:`` guards that choose between ``... WHERE {}``
    and the bare form never took the bare arm — a flipped guard
    renders a trailing ``WHERE`` and the driver raises, or the
    bulk update/delete silently touches nothing.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    # bare count: no WHERE clause at all
    var q = Query[User]()
    check(q.count_with(engine) == 5,
          "a bare count sees every row")

    # bare exists: rows exist, no filter needed
    q = Query[User]()
    check(q.exists_with(engine),
          "a bare exists sees any row")

    # bare update: touches every row
    q = Query[User]()
    var data = Python.evaluate("lambda: {'role': 'bulk'}")()
    var affected = q.update_with(engine, data)
    check(affected == 5,
          "a bare bulk update affects every row, got " + String(affected))

    # bare delete: removes every row
    q = Query[User]()
    var removed = q.delete_with(engine)
    check(removed == 5,
          "a bare bulk delete removes every row, got " + String(removed))
    q = Query[User]()
    check(q.count_with(engine) == 0,
          "the table is empty afterwards")
    engine.close()

def test_filter_op_family() raises:
    """The six zero-caller filter delegates pin their operator strings.

    ``filter_neq``/``filter_gte``/``filter_lte``/``filter_like`` and
    ``or_filter_neq``/``or_filter_lt`` had no caller: their operator
    strings flow into ``_add_filter``/``_add_or_filter`` unwitnessed —
    a swapped op (``!=`` -> ``=``) silently inverts the predicate for
    every future caller. Row-count assertions see the difference.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)  # 1 Alice admin / 2 Bob user / 3 Charlie viewer
                     # 4 Diana admin / 5 Eve user

    var q = Query[User]()
    q.filter_neq("role", "admin")
    check(len(q.all_with(engine)) == 3,
          "neq selects the non-admins")

    q = Query[User]()
    q.filter_gte("id", 4)
    check(len(q.all_with(engine)) == 2,
          "gte is inclusive of the boundary id")

    q = Query[User]()
    q.filter_lte("id", 2)
    check(len(q.all_with(engine)) == 2,
          "lte is inclusive of the boundary id")

    q = Query[User]()
    q.filter_like("name", "A%")
    check(len(q.all_with(engine)) == 1,
          "like runs a prefix match, not equality")

    q = Query[User]()
    q.filter_eq("role", "user")
    q.or_filter_neq("role", "user")
    check(len(q.all_with(engine)) == 5,
          "eq OR neq on the same column spans everyone")

    q = Query[User]()
    q.filter_eq("name", "Alice")
    q.or_filter_lt("id", 3)
    check(len(q.all_with(engine)) == 2,
          "eq OR lt unions: the boundary id is outside the eq branch")
    engine.close()

def test_limit_offset_boundaries() raises:
    """LIMIT/OFFSET endpoints: 0 means "clause absent", not "zero rows".

    The render guards are ``> 0`` on all three SQL arms; flipped to
    ``>= 0`` they render ``LIMIT 0``/``OFFSET 0`` into every unset
    query — LIMIT 0 silently empties a SELECT and, on UPDATE/DELETE,
    LIMIT 0 is a syntax error the driver rejects. The value
    renderers are just as observable: an off-by-one changes which
    rows come back.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    # limit(0) is the documented "no limit" — every row comes back
    var q = Query[User]()
    q.order_by("id")
    q.limit(0)
    check(len(q.all_with(engine)) == 5,
          "limit(0) does not cap the query")

    # offset skips rows: limit(2)+offset(3) over id order -> ids 4,5
    q = Query[User]()
    q.order_by("id")
    q.limit(2)
    q.offset(3)
    var rows = q.all_with(engine)
    check(len(rows) == 2,
          "limit(2)+offset(3) yields two rows")
    check(rows[0][0].as_int() == 4 and rows[1][0].as_int() == 5,
          "the first three ids were skipped")

    # offset(0) is a no-op, and the clause must stay ABSENT from the
    # SQL text — a rendered OFFSET 0 is invisible to execution
    q = Query[User]()
    q.order_by("id")
    q.limit(2)
    q.offset(0)
    var built = String(q._build()[0])
    check(built.endswith("LIMIT 2") and built.find("OFFSET") == -1,
          "offset(0) renders no OFFSET clause: " + built)

    # limit(0) keeps the clause absent from the SQL text too
    q = Query[User]()
    q.order_by("id")
    q.limit(0)
    q.offset(1)
    built = String(q._build()[0])
    check(built.endswith("OFFSET 1") and built.find("LIMIT") == -1,
          "limit(0) renders no LIMIT clause: " + built)
    engine.close()

def test_order_by_face() raises:
    """Multi-column ORDER BY: direction pairing, separator, column order.

    Every existing witness sorts one column; the parallel
    ``_order_cols``/``_order_descs`` lists, the per-column direction
    render and the comma separator between terms were never seen
    together — a direction swap on the SECOND term, a dropped
    separator, or a column-index drift is invisible to a
    single-column witness.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    # SQL text: role ASC, then id DESC within the role group
    var q = Query[User]()
    q.select_col("id")
    q.order_by("role")
    q.order_by_desc("id")
    var built = String(q._build()[0])
    check(
        built
            == 'SELECT "id" FROM "users" ORDER BY "role" ASC, "id" DESC',
        "multi-column ORDER BY text: " + built,
    )

    # execution: admins come first ASC, and within them id 4 before 1
    var top = q.first_with(engine)
    check(top[0].as_int() == 4,
          "the top row is the highest admin id, got "
            + String(top[0].as_int()))
    engine.close()

def test_group_by_face() raises:
    """Multi-column GROUP BY: every existing witness groups one column.

    The parallel append/join in ``_build_group_by`` was never walked
    past its first term — a dropped keyword, a column-index drift or
    a lost separator between terms is invisible to single-column
    witnesses. Execution sees the difference too: grouping by
    (role, id) yields five groups where role alone yields three.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    # SQL text: both columns, in call order, comma-separated
    var q = Query[User]()
    q.select_col("role")
    q.group_by("role")
    q.group_by("id")
    var built = String(q._build()[0])
    check(built.find('GROUP BY "role", "id"') >= 0,
          "multi-column GROUP BY text: " + built)

    # execution: (role, id) pairs are all distinct -> 5 groups,
    # where grouping by role alone would give 3
    check(len(q.all_with(engine)) == 5,
          "grouping by role and id keeps every pair distinct")
    engine.close()

def test_select_and_having_face() raises:
    """Projection order and HAVING parameter binding.

    select_col order was only seen through row COUNTS, never
    through the projected column ORDER — an index drift quotes the
    first column twice. The HAVING text assert never bound params:
    the merge appends HAVING params AFTER the WHERE params, and a
    flipped order makes sqlite bind \'admin\' to the COUNT
    comparison — the group silently drops out.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    # projection order: the columns come back in call order
    var q = Query[User]()
    q.select_col("name")
    q.select_col("id")
    var built = String(q._build()[0])
    check(built.startswith('SELECT "name", "id" FROM'),
          "the projection keeps call order: " + built)

    # HAVING params bind AFTER the WHERE params: the admin group
    # (2 members) survives COUNT(*) > 1
    var q4 = Query[User]()
    q4.filter_eq("role", "admin")
    q4.group_by("role")
    q4.having("COUNT(*) > ?", 1)
    var grouped = q4.all_with(engine)
    check(len(grouped) == 1,
          "the admin group survives the HAVING filter")
    engine.close()

def test_mixed_join_face() raises:
    """Three conditions with mixed joins: filter, or_filter, filter.

    Every existing witness stops at two conditions or an all-OR
    chain — the join index map (condition i joins via
    ``joins[i - 1]``, the join recorded BEFORE it) was never walked
    past its second element. An off-by-one there silently SHIFTS
    every join keyword, and the range guard then drops the last
    join entirely, gluing two clauses together.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    var q = Query[User]()
    q.filter_eq("name", "Alice")
    q.or_filter_eq("name", "Bob")
    q.filter_eq("role", "admin")
    var built = String(q._build()[0])
    check(
        built
            == 'SELECT id, name, email, role FROM "users" WHERE "name" = ? OR "name" = ? AND "role" = ?',
        "mixed AND/OR text keeps the recorded join before each condition: "
            + built,
    )

    # param order follows condition order, not join order
    var bp = q._build()
    check(String(bp[1][0]) == "Alice" and String(bp[1][1]) == "Bob"
            and String(bp[1][2]) == "admin",
        "params follow condition order")

    # execution: Alice, or (Bob AND admin) -> only Alice qualifies
    check(len(q.all_with(engine)) == 1,
          "the OR/AND grouping resolves to one row")
    engine.close()


def test_update_exec_face() raises:
    """Multi-column bulk UPDATE seen through persisted values.

    The render witnesses see placeholders and param order, but never
    confirm the data actually LANDS: a SET column drift (both SET
    terms quote the first column) leaves role unupdated, a values
    drift binds one value to every column, and a WHERE-first param
    order binds the filter value into the first SET slot — where it
    matches no row. Only persisted-value assertions see the
    difference.
    """
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)

    var q = Query[User]()
    q.filter_eq("role", "admin")
    var data = Python.dict()
    _ = data.__setitem__(PythonObject("name"), value=PythonObject("Boss"))
    _ = data.__setitem__(PythonObject("role"), value=PythonObject("boss"))
    var affected = q.update_with(engine, data)
    check(affected == 2, "two admin rows updated, got " + String(affected))

    # persisted values: BOTH columns landed, per row
    var qr = Query[User]()
    qr.filter_eq("role", "boss")
    var rows = qr.all_with(engine)
    check(len(rows) == 2, "both rows carry the new role")
    var ok = True
    for i in range(len(rows)):
        if rows[i].get("name").as_text() != "Boss":
            ok = False
    check(ok, "every updated row carries the new name")

    # the old role is fully gone
    var qo = Query[User]()
    qo.filter_eq("role", "admin")
    check(qo.count_with(engine) == 0,
          "the old role value no longer matches any row")

    # filtered DELETE via execution: removes exactly the matching rows
    var qd = Query[User]()
    qd.filter_eq("name", "Charlie")
    var removed = qd.delete_with(engine)
    check(removed == 1, "one viewer removed")
    var qg = Query[User]()
    qg.filter_eq("name", "Charlie")
    check(qg.count_with(engine) == 0,
          "the removed row is gone")
    var qa = Query[User]()
    check(qa.count_with(engine) == 4,
          "the other rows survive the filtered delete")

    engine.close()


def test_comptime_type_maps() raises:
    """Field types map to the documented SQLite and PG column types."""
    check(comptime_sqlite_type[Bool]() == "BOOLEAN", "sqlite Bool -> BOOLEAN")
    check(comptime_sqlite_type[Int]() == "INTEGER", "sqlite Int -> INTEGER")
    check(comptime_sqlite_type[UInt8]() == "INTEGER", "sqlite UInt8 -> INTEGER")
    check(comptime_sqlite_type[Int64]() == "INTEGER", "sqlite Int64 -> INTEGER")
    check(comptime_sqlite_type[Float64]() == "REAL", "sqlite Float64 -> REAL")
    check(comptime_sqlite_type[String]() == "TEXT", "sqlite String -> TEXT")
    check(_comptime_pg_type[Bool]() == "BOOLEAN", "pg Bool -> BOOLEAN")
    check(_comptime_pg_type[Int]() == "BIGINT", "pg Int -> BIGINT")
    check(_comptime_pg_type[Int32]() == "BIGINT", "pg Int32 -> BIGINT")
    check(_comptime_pg_type[UInt64]() == "BIGINT", "pg UInt64 -> BIGINT")
    check(_comptime_pg_type[Float32]() == "REAL", "pg Float32 -> REAL")
    check(_comptime_pg_type[Float64]() == "DOUBLE PRECISION", "pg Float64 -> DOUBLE PRECISION")
    check(comptime_sqlite_type[Int8]() == "INTEGER", "sqlite Int8 -> INTEGER")
    check(comptime_sqlite_type[Int16]() == "INTEGER", "sqlite Int16 -> INTEGER")
    check(comptime_sqlite_type[Int32]() == "INTEGER", "sqlite Int32 -> INTEGER")
    check(comptime_sqlite_type[UInt16]() == "INTEGER", "sqlite UInt16 -> INTEGER")
    check(comptime_sqlite_type[UInt32]() == "INTEGER", "sqlite UInt32 -> INTEGER")
    check(comptime_sqlite_type[UInt64]() == "INTEGER", "sqlite UInt64 -> INTEGER")
    check(comptime_sqlite_type[Float32]() == "REAL", "sqlite Float32 -> REAL")
    check(_comptime_pg_type[Int8]() == "BIGINT", "pg Int8 -> BIGINT")
    check(_comptime_pg_type[Int16]() == "BIGINT", "pg Int16 -> BIGINT")
    check(_comptime_pg_type[Int64]() == "BIGINT", "pg Int64 -> BIGINT")
    check(_comptime_pg_type[UInt8]() == "BIGINT", "pg UInt8 -> BIGINT")
    check(_comptime_pg_type[UInt16]() == "BIGINT", "pg UInt16 -> BIGINT")
    check(_comptime_pg_type[UInt32]() == "BIGINT", "pg UInt32 -> BIGINT")
    check(_comptime_pg_type[String]() == "TEXT", "pg String -> TEXT")


def main() raises:
    test_comptime_type_maps()
    test_mixed_join_face()
    test_update_exec_face()
    test_select_and_having_face()
    test_group_by_face()
    test_order_by_face()
    test_limit_offset_boundaries()
    test_filter_op_family()
    test_bare_query_operates_on_whole_table()

    # ── 1. Setup ──────────────────────────────────────────────────
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)
    print("[OK] Engine connected, table created, 5 rows seeded")

    # ── 2. Basic CRUD (unchanged) ─────────────────────────────────
    var total = engine.count[User]()
    print("[OK] Count:", total)
    # Verify 5 rows
    check(total == 5, "Expected 5 rows, got " + String(total))

    var user = User()
    user.name = "Frank"
    user.email = "frank@x.com"
    user.role = "viewer"
    var new_id = engine.save[User](user)
    print("[OK] Inserted user, id =", new_id)
    check(new_id == 6, "Expected id 6, got " + String(new_id))

    var row = engine.find_by_id[User](new_id)
    print("[OK] Found by id:", row[1].as_text())
    check(
        row[1].as_text() == "Frank", "Expected 'Frank', got " + row[1].as_text()
    )

    # ── 3. select_col() — partial columns ─────────────────────────
    var q = Query[User]()
    q.select_col("id")
    q.select_col("name")
    q.limit(3)
    var rows = q.all_with(engine)
    var n_rows = len(rows)
    print("[OK] select_col(id,name):", n_rows, "row(s)")
    # Verify only 2 columns returned per row
    check(
        len(rows[0]) == 2,
        "select() should return 2 columns, got " + String(len(rows[0])),
    )

    # ── 4. filter_eq + filter_gt chain ───────────────────────────
    q = Query[User]()
    q.filter_eq("role", "admin")
    q.filter_gt("id", 0)
    var admins = q.all_with(engine)
    print("[OK] admin (id>0):", len(admins), "row(s)")
    check(len(admins) == 2, "Expected 2 admins, got " + String(len(admins)))

    # ── 5. filter_between ─────────────────────────────────────────
    q = Query[User]()
    q.filter_between("id", 2, 4)
    var between_rows = q.all_with(engine)
    print("[OK] filter_between(2,4):", len(between_rows), "row(s)")
    check(
        len(between_rows) == 3,
        "Expected 3 rows, got " + String(len(between_rows)),
    )

    # ── 6. OR conditions — filter_eq + or_filter_eq ──────────────
    q = Query[User]()
    q.filter_eq("role", "admin")
    q.or_filter_eq("role", "viewer")
    var admin_or_viewer = q.all_with(engine)
    print("[OK] OR (admin, viewer):", len(admin_or_viewer), "row(s)")
    check(
        len(admin_or_viewer) == 4,
        "Expected 4 rows, got " + String(len(admin_or_viewer)),
    )  # 2 admins (Alice,Diana) + 2 viewers (Charlie,Frank)

    # ── 7. OR with three conditions ───────────────────────────────
    q = Query[User]()
    q.filter_eq("name", "Alice")
    q.or_filter_eq("name", "Bob")
    q.or_filter_eq("name", "Frank")
    var three_or = q.all_with(engine)
    print("[OK] OR (Alice, Bob, Frank):", len(three_or), "row(s)")
    check(len(three_or) == 3, "Expected 3 rows, got " + String(len(three_or)))

    # ── 8. filter_in ──────────────────────────────────────────────
    var py_names = Python.list()
    _ = py_names.append("Alice")
    _ = py_names.append("Bob")
    q = Query[User]()
    q.filter_in("name", py_names)
    var in_rows = q.all_with(engine)
    print("[OK] filter_in(Alice,Bob):", len(in_rows), "row(s)")
    check(len(in_rows) == 2, "Expected 2 rows, got " + String(len(in_rows)))

    # ── 9. filter_raw — custom SQL fragment ───────────────────────
    q = Query[User]()
    var raw_params = Python.list()
    _ = raw_params.append("Diana")
    q.filter_raw("name = ?", raw_params)
    var raw_rows = q.all_with(engine)
    print("[OK] filter_raw(name=Diana):", len(raw_rows), "row(s)")
    check(len(raw_rows) == 1, "Expected 1 row, got " + String(len(raw_rows)))

    # ── 10. order_by + order_by_desc ──────────────────────────────
    q = Query[User]()
    q.order_by_desc("id")
    q.limit(1)
    var top = q.first_with(engine)
    var top_name = top[1].as_text()
    print("[OK] order_by_desc(id) first:", top_name)
    check(top_name == "Frank", "Expected 'Frank', got " + top_name)

    # ── 11. group_by — count per role ─────────────────────────────
    q = Query[User]()
    q.select_col("role")
    q.group_by("role")
    q.order_by("role")
    var grouped = q.all_with(engine)
    print("[OK] group_by(role):", len(grouped), "group(s)")
    # Should be 3 groups: admin, user, viewer
    check(len(grouped) == 3, "Expected 3 groups, got " + String(len(grouped)))

    # ── 12. count() with group_by — count per role ────────────────
    q = Query[User]()
    q.group_by("role")
    # Use raw count query (group-aware)
    q.filter_eq("role", "admin")
    var admin_count = q.count_with(engine)
    print("[OK] count admin (with group_by):", admin_count)
    check(admin_count == 2, "Expected 2 admins, got " + String(admin_count))

    # ── 13. exists() — positive ───────────────────────────────────
    q = Query[User]()
    q.filter_eq("email", "alice@x.com")
    var found = q.exists_with(engine)
    print("[OK] exists(alice):", found)
    check(found, "Expected True, got False")

    # ── 14. exists() — negative ───────────────────────────────────
    q = Query[User]()
    q.filter_eq("email", "nobody@x.com")
    found = q.exists_with(engine)
    print("[OK] exists(nobody):", found)
    check(not found, "Expected False, got True")

    # ── 15. update() via Query — bulk update ─────────────────────
    q = Query[User]()
    q.filter_eq("role", "viewer")
    var py_data = Python.evaluate("lambda: {'role': 'upgraded_viewer'}")()
    var affected = q.update_with(engine, py_data)
    print("[OK] update view→upgraded:", affected, "row(s)")
    check(
        affected == 2, "Expected 2 affected, got " + String(affected)
    )  # Frank + Charlie are viewers

    # Verify the update
    q = Query[User]()
    q.filter_eq("role", "upgraded_viewer")
    var upgraded = q.count_with(engine)
    check(upgraded == 2, "Expected 2 upgraded, got " + String(upgraded))
    # Verify no more "viewer" role
    q = Query[User]()
    q.filter_eq("role", "viewer")
    check(not q.exists_with(engine), "Expected no more viewers after update")
    print("[OK] update verified: no viewers remaining")

    # ── 16. delete() via Query — bulk delete ─────────────────────
    q = Query[User]()
    q.filter_eq("role", "upgraded_viewer")
    var deleted = q.delete_with(engine)
    print("[OK] delete upgraded_viewers:", deleted, "row(s)")
    check(deleted == 2, "Expected 2 deleted, got " + String(deleted))

    # Verify deletion
    total = engine.count[User]()
    print("[OK] After delete:", total, "row(s)")
    check(total == 4, "Expected 4 rows, got " + String(total))  # 6 - 2 = 4

    # ── 17. Session‑bound query ────────────────────────────────────
    var session = Session(engine)
    var q_b = session.query[User]()
    var bound_rows = q_b.all()
    print("[OK] Session.query().all():", len(bound_rows), "row(s)")

    var session_rows = session.find_all[User]()
    check(len(session_rows) == 4, "Session.find_all returns native rows")
    var session_row = session.find_by_id[User](1)
    check(
        session_row[1].as_text() == "Alice",
        "Session.find_by_id returns native row",
    )
    var missing_row = session.find_by_id[User](999)
    check(len(missing_row) == 0, "Session.find_by_id missing row is empty")
    var session_admins = session.query_all[User]("role", PythonObject("admin"))
    check(
        len(session_admins) == 2,
        "Session.query_all returns matching native rows",
    )
    var session_missing = session.query_all[User](
        "role", PythonObject("missing")
    )
    check(len(session_missing) == 0, "Session.query_all missing rows are empty")

    # Session‑bound exists
    var q_ex = session.query[User]()
    q_ex.filter_eq("name", "Alice")
    found = q_ex.exists()
    print("[OK] Session.exists(Alice):", found)

    # ── 17b. Engine 是泛型的：Python sqlite3 驱动照样能用 ──────────
    # （默认驱动是 FFI，但 `Engine(SQLiteDriver(...))` 必须继续编译并工作）
    var py_engine = Engine(SQLiteDriver.connect("sqlite:///:memory:"))
    py_engine.create_table[User]()
    var py_user = User()
    py_user.name = "Grace"
    py_user.email = "grace@x.com"
    py_user.role = "admin"
    var py_id = py_engine.save[User](py_user)
    print("[OK] Python-driver insert, id =", py_id)
    check(py_id == 1, "Expected id 1 from the python driver engine")

    var py_row = py_engine.find_by_id[User](py_id)
    print("[OK] Python-driver find_by_id:", py_row[1].as_text())
    check(
        py_row[1].as_text() == "Grace",
        "Expected 'Grace' from the python driver engine",
    )

    var py_total = py_engine.count[User]()
    check(py_total == 1, "Expected 1 row from the python driver engine")

    var py_session = Session(py_engine.copy())
    var py_q = py_session.query[User]()
    py_q.filter_eq("role", "admin")
    var py_rows = py_q.all()
    print("[OK] Python-driver session query:", len(py_rows), "row(s)")
    check(len(py_rows) == 1, "Expected 1 admin via the python driver session")

    var batch_engine = Engine.connect("sqlite:///:memory:")
    batch_engine.create_table[User]()
    var sink = Python.dict()
    sink["logs"] = Python.list()
    batch_engine.enable_profiling(sink)
    var namespace = Python.import_module("types").SimpleNamespace
    var batch = Python.list()
    var first_values = Python.list()
    _ = first_values.append("Batch A")
    _ = first_values.append("a@batch.test")
    _ = first_values.append("user")
    var second_values = Python.list()
    _ = second_values.append("Batch B")
    _ = second_values.append("b@batch.test")
    _ = second_values.append("user")
    var builtins = Python.import_module("builtins")
    _ = batch.append(namespace(values=builtins.getattr(first_values, "copy")))
    _ = batch.append(namespace(values=builtins.getattr(second_values, "copy")))
    check(
        batch_engine.batch_save[User](batch) == 2,
        "batch_save inserts both rows",
    )
    check(len(batch) == 2, "batch_save preserves input models")
    check(len(sink["logs"]) == 1, "batch_save records one profiler entry")
    var entry = sink["logs"][PythonObject(0)]
    check(
        String(entry["params"][PythonObject(0)]) == "Batch A",
        "batch profiler samples first row",
    )
    check(
        Int(py=entry["row_count"]) == 2, "batch profiler records affected rows"
    )
    var empty_batch = Python.list()
    check(
        batch_engine.batch_save[User](empty_batch) == 0,
        "empty batch inserts no rows",
    )
    check(len(sink["logs"]) == 2, "empty batch records one profiler entry")
    var empty_entry = sink["logs"][PythonObject(1)]
    check(
        Int(py=empty_entry["row_count"]) == 0,
        "empty batch records zero affected rows",
    )
    check(
        len(empty_entry["params"]) == 0, "empty batch records empty parameters"
    )
    var batch_rows = batch_engine.find_all[User]()
    check(len(batch_rows) == 2, "batch rows persisted")
    check(batch_rows[1][1].as_text() == "Batch B", "second batch row persisted")
    batch_engine.close()

    py_engine.close()

    # ── 17c. Session transaction boundary + immediate CRUD ────────
    # add() persists *immediately* (no queue): the row is visible to
    # count() right away, and begin/rollback really undo the INSERT —
    # that is the whole point of a transaction-scoped session.  The
    # session shares the engine's connection, so the engine handle
    # must see every committed write too.
    var tx = Session(engine)
    var before = engine.count[User]()

    tx.begin()
    var tx_user = User()
    tx_user.name = "Txn"
    tx_user.email = "txn@x.com"
    tx_user.role = "guest"
    var tx_id = tx.add[User](tx_user)
    check(
        tx.count[User]() == before + 1,
        "add() is visible inside the transaction (no deferred queue)",
    )
    tx.rollback()
    check(engine.count[User]() == before, "rollback discards the INSERT")
    check(
        len(engine.find_by_id[User](tx_id)) == 0,
        "the rolled-back row is gone by id too",
    )

    tx.begin()
    var kept = User()
    kept.name = "Kept"
    kept.email = "kept@x.com"
    kept.role = "guest"
    var keep_id = tx.add[User](kept)
    tx.commit()
    check(engine.count[User]() == before + 1, "commit keeps the INSERT")
    check(
        engine.find_by_id[User](keep_id)[1].as_text() == "Kept",
        "a committed row is readable through the engine handle",
    )

    var removed = tx.delete_by_id[User](keep_id)
    check(removed == 1, "delete_by_id reports the one row it removed")
    check(
        engine.count[User]() == before,
        "the engine handle sees the session delete (shared connection)",
    )

    test_query_builder_sql_text()

    # ── 18. Cleanup ──────────────────────────────────────────────
    engine.close()
    print("[OK] Connection closed")

    print("──────────────────────────────────────")
    print(" ALL TESTS PASSED — Nova ORM V1.0!")
    print("──────────────────────────────────────")
