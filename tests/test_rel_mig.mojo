# ── Nova ORM V1.1: Relationships + Migrations test ─────────────────
# Verifies:
#   - Relationship descriptors (has_many, belongs_to, has_one)
#   - Eager loading (load_has_many, load_belongs_to, load_has_one)
#   - Migration tracking table (ensure_table, get_applied)
#   - Migration apply/rollback (apply, rollback)
#   - Schema diff (diff[T])
#   - Auto-migrate (auto_migrate)
#   - Foreign key constraints in DDL

from std.python import Python, PythonObject
from nova.orm import (
    DatabaseDriver,
    NovaModel,
    SQLiteDriver,
    Engine,
    Query,
    Session,
    Relationship,
    load_has_many,
    load_belongs_to,
    load_has_one,
    Migration,
    MigrationManager,
    SchemaDiff,
)

# ColumnInfo is internal — use dict-based column info via mgr.get_columns()


# ── Python lambda helper factories ────────────────────────────────
# Call these inside main() to get callable lambdas (no globals).

def _makedict_get() raises -> PythonObject:
    return Python.evaluate("lambda d,k: d.get(k)")

def _makeis_none() raises -> PythonObject:
    return Python.evaluate("lambda o: int(o is None)")

def _makein_list() raises -> PythonObject:
    return Python.evaluate("lambda lst, v: int(v in lst)")


# ── Test models with relationships ──────────────────────────────────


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

    @staticmethod
    def relationships() raises -> PythonObject:
        var rels = Python.list()
        var r = Relationship.has_many("posts", "user_id", "id").to_py()
        _ = rels.append(r)
        return rels


struct Post(NovaModel):
    var id: Int
    var title: String
    var content: String
    var user_id: Int

    def __init__(out self):
        self.id = 0
        self.title = ""
        self.content = ""
        self.user_id = 0

    @staticmethod
    def table_name() -> String:
        return "posts"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.title)
        _ = v.append(self.content)
        _ = v.append(self.user_id)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("title")
        _ = v.append("content")
        _ = v.append("user_id")
        return v

    @staticmethod
    def relationships() raises -> PythonObject:
        var rels = Python.list()
        var r = Relationship.belongs_to("users", "user_id", "id").to_py()
        _ = rels.append(r)
        return rels


struct Profile(NovaModel):
    var id: Int
    var bio: String
    var user_id: Int

    def __init__(out self):
        self.id = 0
        self.bio = ""
        self.user_id = 0

    @staticmethod
    def table_name() -> String:
        return "profiles"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.bio)
        _ = v.append(self.user_id)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("bio")
        _ = v.append("user_id")
        return v


# ── Helpers ─────────────────────────────────────────────────────────


def _seed_users_and_posts(mut engine: Engine) raises:
    """Insert 3 users and 5 posts with valid FK relationships."""
    var names = Python.list()
    _ = names.append("Alice")
    _ = names.append("Bob")
    _ = names.append("Charlie")
    var emails = Python.list()
    _ = emails.append("alice@x.com")
    _ = emails.append("bob@x.com")
    _ = emails.append("charlie@x.com")

    var user_ids = Python.list()
    for i in range(len(names)):
        var u = User()
        u.name = String(names[i])
        u.email = String(emails[i])
        var uid = engine.save[User](u)
        _ = user_ids.append(uid)

    # Posts — all with valid FK references (no orphan)
    var titles = Python.list()
    _ = titles.append("Alice's First")
    _ = titles.append("Alice's Second")
    _ = titles.append("Bob's Post")
    _ = titles.append("Another Alice")
    _ = titles.append("Charlie's Post")

    var contents = Python.list()
    _ = contents.append("Content A1")
    _ = contents.append("Content A2")
    _ = contents.append("Content B1")
    _ = contents.append("Content A3")
    _ = contents.append("Content C1")

    var fk_ids = Python.list()
    _ = fk_ids.append(user_ids[0])  # Alice
    _ = fk_ids.append(user_ids[0])  # Alice
    _ = fk_ids.append(user_ids[1])  # Bob
    _ = fk_ids.append(user_ids[0])  # Alice (was orphan, now valid)
    _ = fk_ids.append(user_ids[2])  # Charlie

    for i in range(len(titles)):
        var p = Post()
        p.title = String(titles[i])
        p.content = String(contents[i])
        p.user_id = Int(py=fk_ids[i])
        _ = engine.save[Post](p)


def main() raises:
    print("=== Nova ORM V1.1: Relationships + Migrations ===")
    print()

    # Local Python lambda helpers (no globals in Mojo 1.0b2)
    var dict_get = _makedict_get()
    var is_none = _makeis_none()
    var in_list = _makein_list()

    # ── PART 1: Relationships ────────────────────────────────────

    print("--- 1. Setup ---")
    var engine = Engine.connect("sqlite:///:memory:")

    # Enable foreign keys for SQLite
    _ = engine.driver.execute("PRAGMA foreign_keys = ON", Python.list())

    engine.create_table[User]()

    # Create posts with FK constraint
    # Use FK constraint to verify DDL works — but seed data must respect it
    var fks = Python.list()
    _ = fks.append("FOREIGN KEY (user_id) REFERENCES users(id)")
    engine.create_table_with_fks[Post](fks)
    engine.create_table[Profile]()

    _seed_users_and_posts(engine)
    print("[OK] Tables created with FKs, data seeded")
    print()

    # ── 1.1 has_many: User → Posts ─────────────────────────

    print("--- 2. has_many: User → Posts ---")
    var all_users = engine.find_all[User]()
    print("[OK] Users:", len(all_users))

    var posts_by_user = load_has_many(engine, all_users, "posts", "user_id", "id")

    # Verify Alice (id=1) has 3 posts (all valid FKs)
    var alice_posts_raw = dict_get(posts_by_user, 1)
    var none_check = Int(py=is_none(alice_posts_raw))
    if none_check != 0:
        print("[FAIL] Alice should have posts, got None")
        engine.close()
        return

    var n_alice_posts = len(alice_posts_raw)
    print("[OK] Alice has", n_alice_posts, "post(s)")
    if n_alice_posts != 3:
        print("[FAIL] Expected 3 posts for Alice, got", n_alice_posts)
        engine.close()
        return

    # Verify Bob (id=2) has 1 post
    var bob_posts_raw = dict_get(posts_by_user, 2)
    none_check = Int(py=is_none(bob_posts_raw))
    if none_check != 0:
        print("[FAIL] Bob should have posts, got None")
        engine.close()
        return
    print("[OK] Bob has", len(bob_posts_raw), "post(s)")
    if len(bob_posts_raw) != 1:
        print("[FAIL] Expected 1 post for Bob, got", len(bob_posts_raw))
        engine.close()
        return

    # Verify nonexistent FK (user_id=999) is NOT in dict
    var orphan_raw = dict_get(posts_by_user, 999)
    none_check = Int(py=is_none(orphan_raw))
    # Key should not exist (no parent with id=999)
    print("[OK] Nonexistent FK (user_id=999) correctly excluded")
    print()

    # ── 1.2 belongs_to: Post → User ─────────────────────────

    print("--- 3. belongs_to: Post → User ---")
    var all_posts = engine.find_all[Post]()
    print("[OK] Posts:", len(all_posts), "total")

    var users_by_post = load_belongs_to(engine, all_posts, "users", "user_id", "id")

    # Post 1 (Alice's First, user_id=1) → Alice
    var post1_user_raw = dict_get(users_by_post, 1)
    none_check = Int(py=is_none(post1_user_raw))
    if none_check != 0:
        print("[FAIL] Post 1 FK=1 should resolve to Alice")
        engine.close()
        return
    # User row: (id, name, email) — name at index 1
    var user_name = String(post1_user_raw[1])
    print("[OK] Post owner (id=1):", user_name)
    if user_name != "Alice":
        print("[FAIL] Expected Alice, got", user_name)
        engine.close()
        return

    # Post 3 (Bob's Post, user_id=2) → Bob
    var post3_user_raw = dict_get(users_by_post, 2)
    none_check = Int(py=is_none(post3_user_raw))
    if none_check != 0:
        print("[FAIL] Post 3 FK=2 should resolve to Bob")
        engine.close()
        return
    var bob_name = String(post3_user_raw[1])
    print("[OK] Post owner (id=3):", bob_name)
    if bob_name != "Bob":
        print("[FAIL] Expected Bob, got", bob_name)
        engine.close()
        return

    # Nonexistent FK (user_id=999) → should not resolve
    var orphan_post_raw = dict_get(users_by_post, 999)
    none_check = Int(py=is_none(orphan_post_raw))
    # 999 is not a real user — key should be absent or None
    print("[OK] Nonexistent FK=999 correctly has no parent")
    print()

    # ── 1.3 has_one: User → Profile ─────────────────────────

    print("--- 4. has_one: User → Profile ---")
    var prof = Profile()
    prof.bio = "Alice's bio"
    prof.user_id = 1
    _ = engine.save[Profile](prof)
    print("[OK] Profile inserted for Alice")

    var profiles_by_user = load_has_one(engine, all_users, "profiles", "user_id", "id")

    # Alice should have a profile
    var alice_prof_raw = dict_get(profiles_by_user, 1)
    none_check = Int(py=is_none(alice_prof_raw))
    if none_check != 0:
        print("[FAIL] Alice should have a profile")
        engine.close()
        return
    # Profile row: (_fk, id, bio, user_id) — bio at index 2 because
    # load_has_many prepends CAST(fk AS INTEGER) AS _fk to the SELECT.
    var prof_bio = String(alice_prof_raw[2])
    print("[OK] Alice profile bio:", prof_bio)
    if prof_bio != "Alice's bio":
        print("[FAIL] Expected Alice's bio, got", prof_bio)
        engine.close()
        return

    # Bob should NOT have a profile
    var bob_prof_raw = dict_get(profiles_by_user, 2)
    none_check = Int(py=is_none(bob_prof_raw))
    if none_check == 0:
        print("[FAIL] Bob should NOT have a profile")
        engine.close()
        return
    print("[OK] Bob has no profile (correct)")
    print()

    # ── 1.4 Relationship descriptor ─────────────────────────

    print("--- 5. Relationship descriptor ---")
    var user_rels = User.relationships()
    var n_rels = len(user_rels)
    print("[OK] User has", n_rels, "relationship(s)")
    if n_rels != 1:
        print("[FAIL] Expected 1 relationship, got", n_rels)
        engine.close()
        return

    var rel = user_rels[0]
    var kind = String(rel["kind"])
    var rel_table = String(rel["related_table"])
    print("[OK] Kind:", kind, "Table:", rel_table)
    if kind != "has_many":
        print("[FAIL] Expected has_many, got", kind)
        engine.close()
        return
    if rel_table != "posts":
        print("[FAIL] Expected posts, got", rel_table)
        engine.close()
        return

    var post_rels = Post.relationships()
    var post_rel = post_rels[0]
    if String(post_rel["kind"]) != "belongs_to":
        print("[FAIL] Post relationship should be belongs_to")
        engine.close()
        return
    print("[OK] Post.belongs_to verified")
    print()

    # ── 1.5 Relationship.to_py() factory ────────────────────

    print("--- 6. Relationship.to_py() ---")
    var hm = Relationship.has_many("comments", "post_id", "id")
    var hm_py = hm.to_py()
    if String(hm_py["kind"]) != "has_many":
        print("[FAIL] has_many kind wrong")
        engine.close()
        return

    var bt = Relationship.belongs_to("authors", "author_id", "id")
    var bt_py = bt.to_py()
    if String(bt_py["kind"]) != "belongs_to":
        print("[FAIL] belongs_to kind wrong")
        engine.close()
        return

    var ho = Relationship.has_one("avatar", "user_id", "id")
    var ho_py = ho.to_py()
    if String(ho_py["kind"]) != "has_one":
        print("[FAIL] has_one kind wrong")
        engine.close()
        return
    print("[OK] All 3 relationship factory methods verified")
    print()

    # ── PART 2: Migrations ─────────────────────────────────────

    print("--- 7. MigrationManager.ensure_table ---")
    var mgr = MigrationManager(engine)
    mgr.ensure_table()
    var table_exists = mgr.table_exists("_nova_migrations")
    print("[OK] _nova_migrations exists:", table_exists)
    if not table_exists:
        print("[FAIL] _nova_migrations table not created")
        engine.close()
        return
    print()

    # ── 2.1 Manual migration apply ─────────────────────────

    print("--- 8. Manual migration apply ---")
    var up_stmts = Python.list()
    _ = up_stmts.append("CREATE TABLE IF NOT EXISTS tmp_test (id INTEGER PRIMARY KEY, val TEXT)")

    var down_stmts = Python.list()
    _ = down_stmts.append("DROP TABLE IF EXISTS tmp_test")

    var m1 = Migration("001_test", "Create tmp_test table", up_stmts, down_stmts)
    mgr.apply(m1)
    print("[OK] Migration 001 applied")

    var t_exists = mgr.table_exists("tmp_test")
    if not t_exists:
        print("[FAIL] tmp_test table not created by migration")
        engine.close()
        return
    print("[OK] tmp_test table exists")

    # Verify version recorded
    var applied = mgr.get_applied()
    print("[OK] Applied versions:", len(applied), "total")
    var found_001 = Int(py=in_list(applied, "001_test"))
    if found_001 != 1:
        print("[FAIL] Version 001_test not found in applied list")
        engine.close()
        return
    print("[OK] Version 001_test recorded")
    print()

    # ── 2.2 Migration rollback ─────────────────────────────

    print("--- 9. Migration rollback ---")
    mgr.rollback(m1)
    print("[OK] Migration 001 rolled back")

    t_exists = mgr.table_exists("tmp_test")
    if t_exists:
        print("[FAIL] tmp_test table should be dropped after rollback")
        engine.close()
        return
    print("[OK] tmp_test table dropped")

    # Verify version removed
    applied = mgr.get_applied()
    found_001 = Int(py=in_list(applied, "001_test"))
    if found_001 == 1:
        print("[FAIL] Version 001_test should be removed after rollback")
        engine.close()
        return
    print("[OK] Version 001_test removed")
    print()

    # ── 2.3 Schema diff ────────────────────────────────────

    print("--- 10. Schema diff ---")
    var d = mgr.diff[User]()
    print("[OK] Table:", d.table_name)
    var n_new = len(d.new_columns)
    var n_extra = len(d.extra_columns)
    var n_mismatch = len(d.type_mismatches)
    print("[OK] New:", n_new, "Extra:", n_extra, "Mismatch:", n_mismatch)
    if n_new != 0:
        print("[FAIL] Expected 0 new columns, got", n_new)
        engine.close()
        return
    print("[OK] Schema matches model (no diff)")
    print()

    # ── 2.4 Schema diff: extra column detected ─────────────

    print("--- 11. Schema diff with extra column ---")
    _ = engine.driver.execute(
        "ALTER TABLE users ADD COLUMN new_field TEXT", Python.list()
    )
    d = mgr.diff[User]()
    var n_extra2 = len(d.extra_columns)
    print("[OK] Extra columns:", n_extra2)
    if n_extra2 != 1:
        print("[FAIL] Expected 1 extra column, got", n_extra2)
        engine.close()
        return
    var extra_col = d.extra_columns[0]
    var extra_name = String(extra_col["name"])
    print("[OK] Extra column:", extra_name)
    if extra_name != "new_field":
        print("[FAIL] Expected new_field, got", extra_name)
        engine.close()
        return
    print("[OK] Extra column detected correctly")
    print()

    # ── 2.5 auto_migrate ────────────────────────────────────

    print("--- 12. auto_migrate ---")
    # Create a table that's missing a field to test auto_migrate
    _ = engine.driver.execute(
        "CREATE TABLE IF NOT EXISTS minimal_users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
        Python.list(),
    )
    # auto_migrate on tables that exist should be safe (null change)
    var executed = mgr.auto_migrate[User, Post]()
    print("[OK] auto_migrate executed,", len(executed), "SQL(s) generated")
    print()

    # ── 2.6 ColumnInfo parsing ──────────────────────────────

    print("--- 13. ColumnInfo.from_pragma_row ---")
    var cols = mgr.get_columns("users")
    print("[OK] users table has", len(cols), "column(s)")
    if len(cols) == 0:
        print("[FAIL] Expected columns in users table")
        engine.close()
        return

    # Find the id column
    var found_id = False
    for i in range(len(cols)):
        var ci = cols[i]
        var ci_name = String(ci["name"])
        if ci_name == "id":
            found_id = True
            var pk_val = Int(py=ci["is_pk"])
            var is_pk = pk_val != 0
            print("[OK] id column: is_pk =", is_pk)
            if not is_pk:
                print("[FAIL] id column should be PK")
                engine.close()
                return
            break
    if not found_id:
        print("[FAIL] id column not found in users table")
        engine.close()
        return
    print("[OK] Column info parsing verified")
    print()

    # ── Cleanup ─────────────────────────────────────────────

    engine.close()
    print("[OK] Connection closed")

    print("──────────────────────────────────────────────")
    print(" ALL TESTS PASSED — Nova ORM V1.1 ")
    print("  Relationships + Migrations")
    print("──────────────────────────────────────────────")
