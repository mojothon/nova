"""
Database initialisation — creates the schema via the Nova ORM.

Uses a shared global connection: ``init_db()`` creates the
engine once at startup and pins the ``sqlite3.Connection``
as attributes on the ``sys`` module (Python module‑level
attribute, workaround for Mojo 1.0b2 "no mutable globals" rule).

``get_engine()`` reconstructs lightweight ``Engine`` copies
from the saved connection — cheap, safe, zero connection leaks.

WAL mode and foreign keys are enabled automatically by
``SQLiteDriver.connect()``.
"""

from std.python import Python, PythonObject
from nova.orm import Engine, SQLiteDriver
from app.models import User
from nova.utils.logging import Logger, LOG_LEVEL_INFO


def init_db() raises:
    """Initialise the global database engine and create all tables.

    Must be called once at startup from ``main()``.  Subsequent
    calls to ``get_engine()`` reconstruct engine copies that
    share the same underlying ``sqlite3.Connection``.

    Mojo 1.0b2 does not support mutable module‑level ``var``,
    so we store the connection as attributes on the ``sys``
    Python module (avoiding ``sys.modules["app.database"]``
    which is only populated for Python packages, not Mojo).
    """
    var logger = Logger("Database", LOG_LEVEL_INFO)

    var engine = Engine.connect("sqlite:///nova.db")    # Autocommit mode — eliminates implicit transaction pollution
    _ = engine.driver._conn.execute("PRAGMA journal_mode=WAL")
    _ = engine.driver._conn.execute("PRAGMA synchronous=NORMAL")
    _ = engine.driver._conn.execute("PRAGMA foreign_keys=ON")    
    # isolation_level = None means autocommit
    engine.driver._conn.isolation_level = Python.none()  
    # Key line    
    engine.create_all[User]()

    # ── Migrations: add columns that may be missing from older
    #    databases ────────────────────────────────────────────
    _migrate_add_column(engine, "users", "email", "TEXT", "''")
    _migrate_add_column(engine, "users", "password_hash", "TEXT", "''")

    # ── Pin connection in Python module namespace ──
    # Mojo 1.0b2 forbids module‑level ``var``, but Python modules
    # are mutable — we stash the connection objects on ``sys``.
    var sys_mod = Python.import_module("sys")
    sys_mod._nova_db_conn = engine.driver._conn
    sys_mod._nova_db_path = engine.driver._db_path

    logger.info("SQLite database 'nova.db' initialised (ORM, WAL mode).")


def _migrate_add_column(
    mut engine: Engine,
    table: String,
    column: String,
    col_type: String,
    default_val: String,
) raises:
    """Try to add a column; silently ignore "duplicate column" errors.

    SQLite does not support ``ALTER TABLE ... ADD COLUMN IF NOT EXISTS``,
    so we catch the ``duplicate column name`` error and ignore it.
    """
    var logger = Logger("Database", LOG_LEVEL_INFO)
    var sql = (
        "ALTER TABLE " + table
        + " ADD COLUMN " + column
        + " " + col_type
        + " NOT NULL DEFAULT " + default_val
    )
    try:
        _ = engine.driver.execute(sql, Python.list())
        logger.info("Migration: added column " + column + " to " + table)
    except e:
        # Column already exists or table doesn't exist — ignore.
        pass


def get_engine() raises -> Engine:
    """Return a lightweight Engine copy sharing the global connection.

    Reads the saved ``sqlite3.Connection`` from the ``sys`` module
    attribute and wraps it in a fresh ``SQLiteDriver`` + ``Engine``.
    Since ``SQLiteDriver`` and ``Engine`` are ``Copyable`` and
    the driver stores its connection as a ``PythonObject``
    (ref‑counted), copies share the same connection — no duplicate
    connections, no connection leaks.
    """
    var sys_mod = Python.import_module("sys")
    var conn = sys_mod._nova_db_conn
    var db_path = String(sys_mod._nova_db_path)
    var d = SQLiteDriver(db_path, conn)
    return Engine(d)
