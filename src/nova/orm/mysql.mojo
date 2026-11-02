# ── MySQLDriver ───────────────────────────────────────────────────────
# Concrete ``DatabaseDriver`` implementation backed by Python\'s
# ``mysql.connector`` (MySQL / MariaDB adapter).
#
# Proves that the ``DatabaseDriver`` trait works across three backends
# — SQLite, PostgreSQL, MySQL — with zero changes to ``Engine``,
# ``Query``, or ``Session``.
#
# Connection URL format::
#
#     mysql://user:password@host:port/dbname
#     mysql://user:password@host/dbname          (port defaults to 3306)
#     mysql://user:password@localhost/dbname      (local socket)
#
# Prerequisites::
#
#     pip install mysql-connector-python
#
# Usage::
#
#     from nova.orm.mysql import MySQLDriver
#     from nova.orm.engine import Engine
#
#     var driver = MySQLDriver.connect(
#         "mysql://user:pass@localhost:3306/mydb"
#     )
#     var engine = Engine(driver)
#     engine.create_all[User]()
#     engine.save(user)
#     driver.close()

from std.collections import List
from std.python import Python, PythonObject
from nova.core.optional_deps import require_python_module
from nova.orm.driver import DatabaseDriver
from nova.orm.pyparams import params_to_python, rows_from_cursor
from nova.orm.rowvalue import (
    DbValue,
    Row,
    KIND_FLOAT,
    KIND_INT,
    KIND_NULL,
)


struct MySQLDriver(DatabaseDriver, Copyable, ImplicitlyCopyable):
    """MySQL / MariaDB driver using Python mysql.connector interop."""

    var _db_url: String
    var _conn: PythonObject        # Python mysql.connector connection
    var _last_cursor: PythonObject
    var _last_row_id: Int

    def __init__(
        out self, db_url: String, conn: PythonObject,
    ):
        """Internal constructor — use ``connect()`` instead."""
        self._db_url = db_url
        self._conn = conn
        self._last_cursor = PythonObject()
        self._last_row_id = 0

    # ── Connection lifecycle ──────────────────────────────────────

    @staticmethod
    def connect(url: String) raises -> MySQLDriver:
        """Parse a ``mysql://...`` URL and open a connection.

        Handles standard MySQL connection‑string forms::

            mysql://user:password@host:port/dbname
            mysql://user:password@host/dbname
            mysql://user:password@localhost/dbname

        Auto‑commits are disabled so that transactions are explicit.
        """
        var prefix = "mysql://"

        if not url.startswith(prefix):
            raise Error(
                "MySQLDriver expects a URL starting with "
                "\"mysql://\".  Got: " + url,
            )

        # Parse URL components: mysql://user:pass@host:port/db
        var after_scheme = _url_after_prefix(url, prefix)

        var mysql_connector = require_python_module(
        "mysql.connector",
        "the MySQL ORM backend",
        "pip install mysql-connector-python",
    )
        var conn_params = _parse_mysql_url(after_scheme)

        var conn = mysql_connector.connect(
            host=conn_params["host"],
            port=conn_params["port"],
            user=conn_params["user"],
            password=conn_params["password"],
            database=conn_params["database"],
            autocommit=False,
            use_pure=True,  # Pure Python — no C extension needed
        )

        return MySQLDriver(url, conn)

    def close(mut self):
        """Close the MySQL connection.

        Covenant: idempotent (Python ``mysql.connector`` tolerates
        repeated ``close()``) and never raises.  Ownership:
        *borrowed/shared* — all copies share the same Python
        connection.
        """
        try:
            _ = self._conn.close()
        except:
            pass

    # ── Execution ─────────────────────────────────────────────────

    def execute(mut self, sql: String, params: List[DbValue]) raises -> Int:
        """Execute SQL and return the rows it affected.

        Uses ``%s``-style placeholders by converting ``?`` → ``%s``
        so that SQL authored for SQLite works unchanged.
        """
        var mysql_sql = _sqlite_to_mysql_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(mysql_sql, params_to_python(params))
        self._last_cursor = cursor
        return Int(py=cursor.rowcount)

    def executemany(
        mut self, sql: String, seq_of_params: List[List[DbValue]]
    ) raises -> Int:
        """Execute the same SQL with many parameter lists."""
        var mysql_sql = _sqlite_to_mysql_placeholders(sql)
        var cursor = self._conn.cursor()
        var seq = Python.list()
        for i in range(len(seq_of_params)):
            _ = seq.append(params_to_python(seq_of_params[i]))
        _ = cursor.executemany(mysql_sql, seq)
        self._last_cursor = cursor
        return Int(py=cursor.rowcount)

    def fetch_all(
        mut self, sql: String, params: List[DbValue]
    ) raises -> List[Row]:
        """Execute *sql* and return all rows."""
        var mysql_sql = _sqlite_to_mysql_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(mysql_sql, params_to_python(params))
        self._last_cursor = cursor
        return rows_from_cursor(cursor)

    def fetch_one(mut self, sql: String, params: List[DbValue]) raises -> Row:
        """Execute *sql* and return the first row (empty if none)."""
        var mysql_sql = _sqlite_to_mysql_placeholders(sql)
        var cursor = self._conn.cursor()
        _ = cursor.execute(mysql_sql, params_to_python(params))
        self._last_cursor = cursor
        var rows = rows_from_cursor(cursor)
        if len(rows) == 0:
            return Row()
        return rows.pop(0)

    # ── Transaction control ───────────────────────────────────────

    def begin(mut self) raises:
        """Start a new transaction."""
        _ = self._conn.start_transaction()

    def commit(mut self) raises:
        """Commit the current transaction."""
        _ = self._conn.commit()

    def rollback(mut self) raises:
        """Roll back the current transaction."""
        _ = self._conn.rollback()

    # ── Introspection ─────────────────────────────────────────────

    def last_row_id(mut self) raises -> Int:
        """Return the rowid of the last ``INSERT``."""
        if self._last_row_id > 0:
            var rid = self._last_row_id
            self._last_row_id = 0
            return rid
        return Int(py=self._last_cursor.lastrowid)

    def row_count(mut self) raises -> Int:
        """Return the number of rows changed by the last operation."""
        return Int(py=self._last_cursor.rowcount)

    # ── Internal helpers ──────────────────────────────────────────

    def _db_url_ref(self) -> String:
        """Expose the connection URL for introspection."""
        return self._db_url

    def _fetch_last_id(mut self, table: String) raises:
        """Capture the last inserted id via MySQL LAST_INSERT_ID()."""
        var cursor = self._conn.cursor()
        _ = cursor.execute("SELECT LAST_INSERT_ID()")
        var row = cursor.fetchone()
        if row != PythonObject(None):
            self._last_row_id = Int(py=row[0])


# ── URL parsing ──────────────────────────────────────────────────────


def _url_after_prefix(url: String, prefix: String) raises -> String:
    """Strip the scheme prefix from *url* and return the remainder."""
    var after = url[byte=prefix.byte_length():]
    return String(after)


def _parse_mysql_url(after_scheme: String) raises -> PythonObject:
    """Parse ``user:password@host:port/dbname`` into a Python dict.

    Returns a ``PythonObject`` dict with keys:
        host, port, user, password, database
    """
    # Split userinfo@host/db
    var at_pos = after_scheme.find("@")
    if at_pos < 0:
        raise Error("invalid MySQL URL: missing '@'")
    var userinfo = after_scheme[byte=0:at_pos]
    var host_db = after_scheme[byte=at_pos + 1 :]

    var slash_pos = host_db.find("/")
    if slash_pos < 0:
        raise Error("invalid MySQL URL: missing '/'")
    var host_port = host_db[byte=0:slash_pos]
    var dbname = host_db[byte=slash_pos + 1 :]

    # Split user:password
    var colon_pos = userinfo.find(":")
    var username: String
    if colon_pos >= 0:
        username = String(userinfo[byte=0:colon_pos])
    else:
        username = String(userinfo)
    var password: String
    if colon_pos >= 0:
        password = String(userinfo[byte=colon_pos + 1 :])
    else:
        password = String("")

    # Split host:port
    var port_colon_pos = host_port.find(":")
    var hostname: String
    if port_colon_pos >= 0:
        hostname = String(host_port[byte=0:port_colon_pos])
    else:
        hostname = String(host_port)
    var port_str: String
    if port_colon_pos >= 0:
        port_str = String(host_port[byte=port_colon_pos + 1 :])
    else:
        port_str = String("3306")

    var params = Python.dict()
    var port = Int(py=Python.int(PythonObject(port_str)))
    _ = params.__setitem__(PythonObject("host"), value=PythonObject(hostname))
    _ = params.__setitem__(PythonObject("port"), value=PythonObject(port))
    _ = params.__setitem__(PythonObject("user"), value=PythonObject(username))
    _ = params.__setitem__(PythonObject("password"), value=PythonObject(password))
    _ = params.__setitem__(PythonObject("database"), value=PythonObject(dbname))
    return params


# ── Placeholder translation ──────────────────────────────────────────


def _sqlite_to_mysql_placeholders(sql: String) raises -> String:
    """Replace ``?`` placeholders with ``%s`` for mysql.connector.

    MySQL Connector/Python uses ``%s`` (not ``?``) for parameterised
    queries.  This is transparent to ORM consumers — ``Engine`` and
    ``Query`` always emit ``?``.
    """
    var mysql_sql = PythonObject(sql).replace("?", "%s")
    return String(mysql_sql)

