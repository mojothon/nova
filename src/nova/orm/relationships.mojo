# ── Relationships — 1:N, N:1, and 1:1 associations ──────────────
# Declarative relationship descriptors and batch eager-loading helpers
# that avoid the N+1 problem.
#
# Models declare relationships via a static ``relationships()`` method
# that returns a Python list of descriptor dicts::
#
#     @staticmethod
#     def relationships() raises -> PythonObject:
#         var rels = Python.list()
#         var r = Relationship.has_many("posts", "user_id", "id").to_py()
#         _ = rels.append(r)
#         return rels
#
# Eager loading batches queries::
#
#     var users = engine.find_all[User]()
#     var with_posts = load_has_many(users, engine, "posts", "user_id", "id")
#     # with_posts is a Python dict: parent_id → list_of_children

from std.collections import Dict, List
from std.python import Python, PythonObject
from nova.orm.engine import Engine
from nova.orm.rowvalue import DbValue, Row
from nova.orm.model import NovaModel


# ── Relationship descriptor ─────────────────────────────────────────


struct Relationship(Copyable, ImplicitlyCopyable):
    """Descriptor for a single relationship on a model.

    Three factory constructors mirror common ORM patterns:
        - ``has_many``: 1:N (e.g. User → Posts)
        - ``belongs_to``: N:1 (e.g. Post → User)
        - ``has_one``: 1:1 (e.g. User → Profile)
    """

    var kind: String          # "has_many", "belongs_to", "has_one"
    var related_table: String   # table name of the other model
    var foreign_key: String     # FK column (on the "many" side for has_many)
    var local_key: String       # PK column (on the "one" side)

    def __init__(out self, kind: String, related_table: String, foreign_key: String, local_key: String):
        self.kind = kind
        self.related_table = related_table
        self.foreign_key = foreign_key
        self.local_key = local_key

    @staticmethod
    def has_many(related_table: String, foreign_key: String, local_key: String) -> Relationship:
        """A parent has many children.

        ``foreign_key`` lives on the *related* (child) table.
        ``local_key`` lives on *this* (parent) table.
        """
        return Relationship("has_many", related_table, foreign_key, local_key)

    @staticmethod
    def belongs_to(related_table: String, foreign_key: String, local_key: String) -> Relationship:
        """A child belongs to a parent.

        ``foreign_key`` lives on *this* (child) table.
        ``local_key`` lives on the *related* (parent) table.
        """
        return Relationship("belongs_to", related_table, foreign_key, local_key)

    @staticmethod
    def has_one(related_table: String, foreign_key: String, local_key: String) -> Relationship:
        """One-to-one: a parent has exactly one related record."""
        return Relationship("has_one", related_table, foreign_key, local_key)

    def to_py(self) raises -> PythonObject:
        """Serialize to a Python dict (for use in ``relationships()`` return list)."""
        var d = Python.dict()
        d["kind"] = self.kind
        d["related_table"] = self.related_table
        d["foreign_key"] = self.foreign_key
        d["local_key"] = self.local_key
        return d


# ── Eager-loading helpers ──────────────────────────────────────────
#
# Each helper:
#   1. Collects parent ids from ``parent_rows`` (assumes id at index 0)
#   2. Runs a single ``WHERE fk IN (...)" batch query
#   3. Groups results by foreign key (at index 0 via CAST)
#   4. Returns a Python dict: key_value → [matching_rows]
#
# NOTE: FK columns are created as TEXT NOT NULL by default.  We CAST
# to INTEGER in the query so returned values match parent IDs.


def _collect_ids(rows: List[Row]) raises -> List[DbValue]:
    """Unique values of column 0 (by convention: PK/FK), as parameters.

    Returned ready to bind, so a relationship load hands the driver the
    values it needs without building a Python list first.
    """
    var out = List[DbValue]()
    var seen = List[Int64]()
    for i in range(len(rows)):
        var v = Int64(rows[i][0].as_int())
        var dup = False
        for j in range(len(seen)):
            if seen[j] == v:
                dup = True
                break
        if not dup:
            _ = seen.append(v)
            _ = out.append(DbValue.integer(v))
    return out^


def _group_by_fk(child_rows: List[Row]) raises -> Dict[Int64, List[Row]]:
    """Group rows by column 0: value → list of rows.

    Two passes — collect the distinct keys, then fill one bucket per
    key — which is what the Python one-liner it replaces did too.
    """
    var out = Dict[Int64, List[Row]]()
    var keys = List[Int64]()
    for i in range(len(child_rows)):
        var k = Int64(child_rows[i][0].as_int())
        var dup = False
        for j in range(len(keys)):
            if keys[j] == k:
                dup = True
                break
        if not dup:
            _ = keys.append(k)
    for j in range(len(keys)):
        var bucket = List[Row]()
        for i in range(len(child_rows)):
            if Int64(child_rows[i][0].as_int()) == keys[j]:
                _ = bucket.append(child_rows[i].copy())
        out[keys[j]] = bucket^
    return out^


def _group_by_pk(parent_rows: List[Row]) raises -> Dict[Int64, Row]:
    """Build dict mapping col 0 → single row."""
    var out = Dict[Int64, Row]()
    for i in range(len(parent_rows)):
        out[Int64(parent_rows[i][0].as_int())] = parent_rows[i].copy()
    return out^


def _quote_ident(name: String) raises -> String:
    """Double‑quote an identifier for SQLite."""
    var escaped = PythonObject(name).replace('"', '""')
    return '"' + String(escaped) + '"'


# ── load_has_many — 1:N ────────────────────────────────────────────


def load_has_many(
    mut engine: Engine,
    parent_rows: List[Row],
    related_table: String,
    foreign_key: String,
    local_key: String,
) raises -> Dict[Int64, List[Row]]:
    """Batch-load children for a 1:N relationship.

    Args:
        engine:        Database engine.
        parent_rows:   Parent rows (from ``SELECT *``).
        related_table: Name of the child table.
        foreign_key:   FK column name on the *child* table.
        local_key:     PK column name on the *parent* rows.

    Returns:
        Mapping of local_key value → the child rows carrying it.
    """
    # 1. Collect parent ids (from index 0 by convention — id column)
    var parent_ids = _collect_ids(parent_rows)
    if len(parent_ids) == 0:
        return Dict[Int64, List[Row]]()

    # 2. Build IN (?, ?, ...) placeholders
    var ph_list = Python.list()
    for _ in range(len(parent_ids)):
        _ = ph_list.append("?")

    var sep = PythonObject(", ")
    var in_str = sep.join(ph_list)

    # 3. Fetch children — CAST FK to INTEGER so returned value
    #    matches parent id (SQLite stores ints as TEXT in TEXT columns).
    var qtable = _quote_ident(related_table)
    var qfk = _quote_ident(foreign_key)

    var sql = (
        "SELECT CAST(" + String(qfk) + " AS INTEGER) AS _fk, * FROM "
        + String(qtable) + " WHERE CAST(" + String(qfk)
        + " AS INTEGER) IN (" + String(in_str) + ")"
    )

    var child_rows = engine.driver.fetch_all(sql, parent_ids)

    # 4. Group children by FK value (column 0 = _fk alias)
    # 调用结果已是 owned 右值,后缀 ^ 无作用(编译器会告警)。
    return _group_by_fk(child_rows)


# ── load_belongs_to — N:1 ──────────────────────────────────────────


def load_belongs_to(
    mut engine: Engine,
    child_rows: List[Row],
    parent_table: String,
    foreign_key: String,
    local_key: String,
) raises -> Dict[Int64, Row]:
    """Batch-load parents for an N:1 (belongs_to) relationship.

    Args:
        engine:       Database engine.
        child_rows:   Child rows (from ``SELECT *``).
        parent_table: Name of the parent table.
        foreign_key:  FK column name on the *child* rows.
        local_key:    PK column name on the *parent* table.

    Returns:
        Mapping of local_key value → the parent row it resolves to.

    LIMITATION: Currently uses column 0 of child_rows to extract FK
    values (id by convention).  If the FK is not at column 0, use
    ``PRAGMA table_info`` to discover the correct index.
    """
    # 1. Collect FK values from child rows (assumes FK at col 0 or id col)
    var fk_ids = _collect_ids(child_rows)
    if len(fk_ids) == 0:
        return Dict[Int64, Row]()

    # 2. Build IN (?, ?, ...) query
    var ph_list = Python.list()
    for _ in range(len(fk_ids)):
        _ = ph_list.append("?")

    var sep = PythonObject(", ")
    var in_str = sep.join(ph_list)

    var qtable = _quote_ident(parent_table)
    var qpk = _quote_ident(local_key)

    var sql = (
        "SELECT * FROM " + String(qtable) + " WHERE CAST("
        + String(qpk) + " AS INTEGER) IN (" + String(in_str) + ")"
    )

    var parent_rows = engine.driver.fetch_all(sql, fk_ids)
    return _group_by_pk(parent_rows)


# ── load_has_one — 1:1 ─────────────────────────────────────────────


def load_has_one(
    mut engine: Engine,
    parent_rows: List[Row],
    related_table: String,
    foreign_key: String,
    local_key: String,
) raises -> Dict[Int64, Row]:
    """Batch-load the *first* related record for a 1:1 relationship.

    Args:
        engine:        Database engine.
        parent_rows:   Parent rows.
        related_table: Name of the related table.
        foreign_key:   FK column on the *related* table.
        local_key:     PK column on the *parent* rows.

    Returns:
        Mapping of local_key value → the first related row, if any.
    """
    # Same query as has_many, but a key keeps its first row only, so a
    # 1:1 relationship cannot grow into a list behind the caller's back.
    var parent_ids = _collect_ids(parent_rows)
    if len(parent_ids) == 0:
        return Dict[Int64, Row]()

    var ph_list = Python.list()
    for _ in range(len(parent_ids)):
        _ = ph_list.append("?")

    var sep = PythonObject(", ")
    var in_str = sep.join(ph_list)

    var qtable = _quote_ident(related_table)
    var qfk = _quote_ident(foreign_key)

    var sql = (
        "SELECT CAST(" + String(qfk) + " AS INTEGER) AS _fk, * FROM "
        + String(qtable) + " WHERE CAST(" + String(qfk)
        + " AS INTEGER) IN (" + String(in_str) + ")"
    )

    var child_rows = engine.driver.fetch_all(sql, parent_ids)
    var out = Dict[Int64, Row]()
    var seen = List[Int64]()
    for i in range(len(child_rows)):
        var k = Int64(child_rows[i][0].as_int())
        var dup = False
        for j in range(len(seen)):
            if seen[j] == k:
                dup = True
                break
        if not dup:
            _ = seen.append(k)
            out[k] = child_rows[i].copy()
    return out^
