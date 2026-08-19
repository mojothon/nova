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


def main() raises:
    # ── 1. Setup ──────────────────────────────────────────────────
    var engine = Engine.connect("sqlite:///:memory:")
    engine.create_table[User]()
    _seed_users(engine)
    print("[OK] Engine connected, table created, 5 rows seeded")

    # ── 2. Basic CRUD (unchanged) ─────────────────────────────────
    var total = engine.count[User]()
    print("[OK] Count:", total)
    # Verify 5 rows
    if total != 5:
        print("[FAIL] Expected 5 rows, got", total)
        return

    var user = User()
    user.name = "Frank"
    user.email = "frank@x.com"
    user.role = "viewer"
    var new_id = engine.save[User](user)
    print("[OK] Inserted user, id =", new_id)
    if new_id != 6:
        print("[FAIL] Expected id 6, got", new_id)
        return

    var row = engine.find_by_id[User](new_id)
    print("[OK] Found by id:", row[1])
    if String(row[1]) != "Frank":
        print("[FAIL] Expected 'Frank', got", row[1])
        return

    # ── 3. select_col() — partial columns ─────────────────────────
    var q = Query[User]()
    q.select_col("id")
    q.select_col("name")
    q.limit(3)
    var rows = q.all_with(engine)
    var n_rows = len(rows)
    print("[OK] select_col(id,name):", n_rows, "row(s)")
    # Verify only 2 columns returned per row
    if len(rows[0]) != 2:
        print("[FAIL] select() should return 2 columns, got", len(rows[0]))
        return

    # ── 4. filter_eq + filter_gt chain ───────────────────────────
    q = Query[User]()
    q.filter_eq("role", "admin")
    q.filter_gt("id", 0)
    var admins = q.all_with(engine)
    print("[OK] admin (id>0):", len(admins), "row(s)")
    if len(admins) != 2:
        print("[FAIL] Expected 2 admins, got", len(admins))
        return

    # ── 5. filter_between ─────────────────────────────────────────
    q = Query[User]()
    q.filter_between("id", 2, 4)
    var between_rows = q.all_with(engine)
    print("[OK] filter_between(2,4):", len(between_rows), "row(s)")
    if len(between_rows) != 3:
        print("[FAIL] Expected 3 rows, got", len(between_rows))
        return

    # ── 6. OR conditions — filter_eq + or_filter_eq ──────────────
    q = Query[User]()
    q.filter_eq("role", "admin")
    q.or_filter_eq("role", "viewer")
    var admin_or_viewer = q.all_with(engine)
    print("[OK] OR (admin, viewer):", len(admin_or_viewer), "row(s)")
    if len(admin_or_viewer) != 4:  # 2 admins (Alice,Diana) + 2 viewers (Charlie,Frank)
        print("[FAIL] Expected 4 rows, got", len(admin_or_viewer))
        return

    # ── 7. OR with three conditions ───────────────────────────────
    q = Query[User]()
    q.filter_eq("name", "Alice")
    q.or_filter_eq("name", "Bob")
    q.or_filter_eq("name", "Frank")
    var three_or = q.all_with(engine)
    print("[OK] OR (Alice, Bob, Frank):", len(three_or), "row(s)")
    if len(three_or) != 3:
        print("[FAIL] Expected 3 rows, got", len(three_or))
        return

    # ── 8. filter_in ──────────────────────────────────────────────
    var py_names = Python.list()
    _ = py_names.append("Alice")
    _ = py_names.append("Bob")
    q = Query[User]()
    q.filter_in("name", py_names)
    var in_rows = q.all_with(engine)
    print("[OK] filter_in(Alice,Bob):", len(in_rows), "row(s)")
    if len(in_rows) != 2:
        print("[FAIL] Expected 2 rows, got", len(in_rows))
        return

    # ── 9. filter_raw — custom SQL fragment ───────────────────────
    q = Query[User]()
    var raw_params = Python.list()
    _ = raw_params.append("Diana")
    q.filter_raw("name = ?", raw_params)
    var raw_rows = q.all_with(engine)
    print("[OK] filter_raw(name=Diana):", len(raw_rows), "row(s)")
    if len(raw_rows) != 1:
        print("[FAIL] Expected 1 row, got", len(raw_rows))
        return

    # ── 10. order_by + order_by_desc ──────────────────────────────
    q = Query[User]()
    q.order_by_desc("id")
    q.limit(1)
    var top = q.first_with(engine)
    var top_name = String(top[1])
    print("[OK] order_by_desc(id) first:", top_name)
    if top_name != "Frank":
        print("[FAIL] Expected 'Frank', got", top_name)
        return

    # ── 11. group_by — count per role ─────────────────────────────
    q = Query[User]()
    q.select_col("role")
    q.group_by("role")
    q.order_by("role")
    var grouped = q.all_with(engine)
    print("[OK] group_by(role):", len(grouped), "group(s)")
    # Should be 3 groups: admin, user, viewer
    if len(grouped) != 3:
        print("[FAIL] Expected 3 groups, got", len(grouped))
        return

    # ── 12. count() with group_by — count per role ────────────────
    q = Query[User]()
    q.group_by("role")
    # Use raw count query (group-aware)
    q.filter_eq("role", "admin")
    var admin_count = q.count_with(engine)
    print("[OK] count admin (with group_by):", admin_count)
    if admin_count != 2:
        print("[FAIL] Expected 2 admins, got", admin_count)
        return

    # ── 13. exists() — positive ───────────────────────────────────
    q = Query[User]()
    q.filter_eq("email", "alice@x.com")
    var found = q.exists_with(engine)
    print("[OK] exists(alice):", found)
    if not found:
        print("[FAIL] Expected True, got False")
        return

    # ── 14. exists() — negative ───────────────────────────────────
    q = Query[User]()
    q.filter_eq("email", "nobody@x.com")
    found = q.exists_with(engine)
    print("[OK] exists(nobody):", found)
    if found:
        print("[FAIL] Expected False, got True")
        return

    # ── 15. update() via Query — bulk update ─────────────────────
    q = Query[User]()
    q.filter_eq("role", "viewer")
    var py_data = Python.evaluate("lambda: {'role': 'upgraded_viewer'}" )()
    var affected = q.update_with(engine, py_data)
    print("[OK] update view→upgraded:", affected, "row(s)")
    if affected != 2:  # Frank + Charlie are viewers
        print("[FAIL] Expected 2 affected, got", affected)
        return

    # Verify the update
    q = Query[User]()
    q.filter_eq("role", "upgraded_viewer")
    var upgraded = q.count_with(engine)
    if upgraded != 2:
        print("[FAIL] Expected 2 upgraded, got", upgraded)
        return
    # Verify no more "viewer" role
    q = Query[User]()
    q.filter_eq("role", "viewer")
    if q.exists_with(engine):
        print("[FAIL] Expected no more viewers after update")
        return
    print("[OK] update verified: no viewers remaining")

    # ── 16. delete() via Query — bulk delete ─────────────────────
    q = Query[User]()
    q.filter_eq("role", "upgraded_viewer")
    var deleted = q.delete_with(engine)
    print("[OK] delete upgraded_viewers:", deleted, "row(s)")
    if deleted != 2:
        print("[FAIL] Expected 2 deleted, got", deleted)
        return

    # Verify deletion
    total = engine.count[User]()
    print("[OK] After delete:", total, "row(s)")
    if total != 4:  # 6 - 2 = 4
        print("[FAIL] Expected 4 rows, got", total)
        return

    # ── 17. Session‑bound query ────────────────────────────────────
    var session = Session(engine)
    var q_b = session.query[User]()
    var bound_rows = q_b.all()
    print("[OK] Session.query().all():", len(bound_rows), "row(s)")

    # Session‑bound exists
    var q_ex = session.query[User]()
    q_ex.filter_eq("name", "Alice")
    found = q_ex.exists()
    print("[OK] Session.exists(Alice):", found)

    # ── 18. Cleanup ──────────────────────────────────────────────
    engine.close()
    print("[OK] Connection closed")

    print("──────────────────────────────────────")
    print(" ALL TESTS PASSED — Nova ORM V1.0!")
    print("──────────────────────────────────────")
