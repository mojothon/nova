# ── Session ──────────────────────────────────────────────────────────
# Transaction‑boundary manager for Nova ORM.
#
# ``Session`` wraps an ``Engine`` and provides immediate‑persistence
# CRUD plus ``commit()`` / ``rollback()`` transaction control.
#
# Session acts as a Unit‑of‑Work: all ``add()`` / ``delete_by_id()``
# calls execute immediately on the database (not queued), and
# ``commit()`` / ``rollback()`` manage the transactional boundary.
#
# Chainable queries via ``session.query[T]()`` — the engine is
# automatically injected so you can write fluent chains::
#
#     var session = Session(engine)
#     _ = session.begin()
#     _ = session.add(user)
#     var admins = session.query[User]()   \
#         .filter_eq("role", "admin")     \
#         .order_by("name")               \
#         .limit(10)                      \
#         .all()                           # engine injected!
#     session.commit()
#
#     # Quick helper — one‑shot filtered fetch
#     var viewers = session.query_all[User]("role", "viewer")
#

from std.collections import List
from std.python import Python, PythonObject
from nova.orm.rowvalue import Row
from nova.orm.model import NovaModel
from nova.orm.driver import DatabaseDriver
from nova.orm.engine import Engine
from nova.orm.sqlite_ffi import SQLiteFFIDriver
from nova.orm.query import Query


struct Session[
    D: DatabaseDriver & ImplicitlyCopyable & Deinitable = SQLiteFFIDriver
]:
    """Transaction‑scoped unit wrapping a shared Engine."""

    var engine: Engine[Self.D]

    def __init__(out self, engine: Engine[Self.D]) raises:
        """Create a Session bound to *engine*.

        The engine is copied — both share the same underlying
        database connection via PythonObject reference counting.
        """
        self.engine = engine.copy()

    # ── Immediate CRUD (delegated to engine) ──────────────────────

    def add[T: NovaModel](mut self, model: T) raises -> Int:
        """Persist *model* immediately and return the new id.

        Unlike the previous deferred pattern, this executes
        ``INSERT`` right away — no lost data, no ``flush()``
        complexity.
        """
        return self.engine.save[T](model)

    # NOTE: ``delete(model)`` is not provided because Mojo cannot
    # generically extract the ``id`` field from a ``NovaModel``
    # trait implementor at compile time.  Use ``delete_by_id(id)``
    # instead — it gives you the same behaviour with a known id.

    # ── Convenience CRUD (full engine surface) ────────────────────

    def save[T: NovaModel](mut self, model: T) raises -> Int:
        """Shortcut: persist *model* and return the new id."""
        return self.engine.save[T](model)

    def find_all[T: NovaModel](mut self) raises -> List[Row]:
        """Shortcut: return all rows for model *T*."""
        return self.engine.find_all[T]()

    def find_by_id[T: NovaModel](mut self, id: Int) raises -> Row:
        """Shortcut: look up one row by id."""
        return self.engine.find_by_id[T](id)

    def delete_by_id[T: NovaModel](mut self, id: Int) raises -> Int:
        """Shortcut: delete a row by id."""
        return self.engine.delete_by_id[T](id)

    def count[T: NovaModel](mut self) raises -> Int:
        """Shortcut: count all rows for model *T*."""
        return self.engine.count[T]()

    # ── Query entry points ─────────────────────────────────────────

    def query[T: NovaModel](self) raises -> Query[T, Self.D]:
        """Create a ``Query[T]`` pre‑bound to this session's engine.

        Assign to a var before chaining::

            var q = session.query[User]()
            q.filter_eq("role", "admin")
            var results = q.all()           # engine injected!

        For standalone (unbound) usage call ``Query[T]()`` directly
        and pass the engine explicitly via ``.all_with(engine)``.
        """
        var q = Query[T, Self.D]()
        q.bind(self.engine)
        return q

    def query_all[
        T: NovaModel
    ](mut self, column: String, value: PythonObject) raises -> List[Row]:
        """Convenience: one‑shot filtered ``SELECT *``.

        Equivalent to::

            session.query[T]().filter_eq(column, value).all()

        Args:
            column: Column name to filter on.
            value:  Value to match (PythonObject for interop).

        Returns:
            Native rows matching the filter.
        """
        var q = self.query[T]()
        q.filter_eq(column, value)
        return q.all()

    # ── Transaction control ───────────────────────────────────────

    def begin(mut self) raises:
        """Start a new transaction."""
        self.engine.driver.begin()

    def commit(mut self) raises:
        """Commit the current transaction."""
        self.engine.driver.commit()

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        self.engine.driver.rollback()
