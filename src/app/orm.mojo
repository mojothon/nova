# ── Backward‑compatibility shim ──────────────────────────────────────
# The old ``src/app/orm.mojo`` APIs are now delegated to
# ``nova.db``.  Existing import sites continue to work without
# changes while gaining access to the full engine / query / session
# stack.
#
# Migration guide::
#
#     # Old import
#     from app.orm import NovaModel, NovaDB
#
#     # New import (preferred)
#     from nova.orm import NovaModel, Engine
#
#     # Usage
#     var engine = Engine.connect("sqlite:///app.db")
#     engine.create_table[MyModel]()
#     engine.save(model)

# Re‑export the core interfaces so old ``from app.orm import ...`` stays valid.
from nova.orm import NovaModel
from nova.orm import Engine
from nova.orm import SQLiteDriver
from nova.orm import DatabaseDriver
from nova.orm import Query
from nova.orm import Session
from std.python import PythonObject


# ── NovaDB (deprecated alias) ────────────────────────────────────────
# Preserved for backward compatibility.  Prefer ``Engine.connect()``
# in new code.
struct NovaDB:
    """Deprecated.  Use ``Engine.connect()`` instead."""

    var db_path: String

    def __init__(out self, db_path: String):
        self.db_path = db_path

    def save[T: NovaModel](self, model: T) raises -> Int:
        """Persist model (delegated to Engine)."""
        var engine = Engine.connect("sqlite:///" + self.db_path)
        var result = engine.save[T](model)
        engine.close()
        return result

    def find_all[T: NovaModel](self) raises -> PythonObject:
        """Find all rows (delegated to Engine)."""
        var engine = Engine.connect("sqlite:///" + self.db_path)
        var result = engine.find_all[T]()
        engine.close()
        return result

    def find_by_id[T: NovaModel](self, id: Int) raises -> PythonObject:
        """Find by id (delegated to Engine)."""
        var engine = Engine.connect("sqlite:///" + self.db_path)
        var result = engine.find_by_id[T](id)
        engine.close()
        return result
