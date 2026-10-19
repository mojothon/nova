# ── PooledSession ───────────────────────────────────────────────────
# Pool‑aware database session for Nova ORM.
#
# Provides the same CRUD interface as ``Session`` + ``Engine``, but
# takes a connection from a ``ConnectionPool`` for each operation and
# gives it back afterwards. With a transaction open, every operation
# in it runs on the connection ``begin()`` is holding.
#
# Usage::
#
#     from nova.orm.pool import ConnectionPool
#     from nova.orm.pool_session import PooledSession
#
#     var pool = ConnectionPool.connect("sqlite:///app.db", max_size=5)
#     var sess = PooledSession.from_pool(pool)
#     sess.save(user)
#     pool.close()

from std.python import Python, PythonObject
from nova.orm.model import (
    NovaModel, comptime_column_defs, comptime_all_column_names,
)
from nova.orm.pool import ConnectionPool


struct PooledSession(Copyable, ImplicitlyCopyable):
    """Database session that borrows connections from a pool.

    Each CRUD operation:
    1. Takes a raw Python connection — the transaction's, if one is open
    2. Delegates the SQL work via Python interop
    3. Gives the connection back, unless it belongs to a transaction

    Transaction methods (``begin`` / ``commit`` / ``rollback``) share
    one connection: ``begin`` borrows a connection and *keeps* it until
    ``commit`` or ``rollback`` finishes the transaction, so the rows
    written in between are the ones that get committed.

    Without that, ``commit`` was free to land on a different connection
    than the one ``BEGIN`` ran on, and the half-finished transaction went
    back into the pool for the next borrower to trip over.
    """

    var _pool: ConnectionPool
    var _dialect: String
    var _held: PythonObject  # connection kept open by begin()
    var _holding: Bool

    def __init__(out self, pool: ConnectionPool) raises:
        self._pool = pool.copy()
        self._dialect = pool.dialect()
        self._held = PythonObject(None)
        self._holding = False

    @staticmethod
    def from_pool(pool: ConnectionPool) raises -> PooledSession:
        """Create a ``PooledSession`` from a ``ConnectionPool``."""
        return PooledSession(pool)

    @staticmethod
    def connect(
        url: String,
        min_size: Int = 2,
        max_size: Int = 5,
    ) raises -> PooledSession:
        """Shortcut: create pool + session in one call."""
        var pool = ConnectionPool.connect(url, min_size, max_size)
        return PooledSession(pool)

    # ── Connection leasing ─────────────────────────────────────────
    #
    # A statement either rides the transaction's held connection or
    # borrows one of its own. The CRUD helpers below never learn which:
    # they ask for a connection, run one statement, hand it back — and
    # handing back the held one is a no-op, because ``begin`` owns it
    # until ``commit`` / ``rollback``.

    def _borrow(mut self) raises -> PythonObject:
        """Return the connection the next statement should run on.

        Inside a transaction that is the connection ``begin`` is
        holding: a statement that lands anywhere else is outside the
        transaction, which is the same as saying the transaction is not
        atomic. Outside one it is a fresh borrow from the pool.
        """
        if self._holding:
            return self._held
        return self._pool.acquire()

    def _hand_back(mut self, conn: PythonObject) raises:
        """Give *conn* back if this session borrowed it for a statement.

        The transaction's connection is not the statement's to release —
        it stays out of the pool until ``commit`` / ``rollback``.
        """
        if not self._holding:
            self._pool.release(conn)

    # ── CRUD ───────────────────────────────────────────────────────

    def save[T: NovaModel](mut self, model: T) raises -> Int:
        """Persist *model* and return the auto‑increment id."""
        var conn = self._borrow()
        try:
            var id = _py_save[T](conn, model.values(), T.columns(), T.table_name(), T.id_column())
            self._hand_back(conn)
            return id
        except e:
            self._hand_back(conn)
            raise e^

    def find_all[T: NovaModel](mut self) raises -> PythonObject:
        """Return all rows as a Python list‑of‑tuples."""
        var conn = self._borrow()
        try:
            var rows = _py_find_all[T](conn, comptime_all_column_names[T](), T.table_name())
            self._hand_back(conn)
            return rows
        except e:
            self._hand_back(conn)
            raise e^

    def find_by_id[T: NovaModel](mut self, id: Int) raises -> PythonObject:
        """Look up one row by primary‑key id."""
        var conn = self._borrow()
        try:
            var row = _py_find_by_id[T](
                conn, comptime_all_column_names[T](), T.table_name(), T.id_column(), id,
            )
            self._hand_back(conn)
            return row
        except e:
            self._hand_back(conn)
            raise e^

    def delete_by_id[T: NovaModel](mut self, id: Int) raises -> Int:
        """Delete a row by primary‑key id."""
        var conn = self._borrow()
        try:
            var rows = _py_delete_by_id[T](conn, T.table_name(), T.id_column(), id)
            self._hand_back(conn)
            return rows
        except e:
            self._hand_back(conn)
            raise e^

    def count[T: NovaModel](mut self) raises -> Int:
        """Return the total number of rows in the table."""
        var conn = self._borrow()
        try:
            var c = _py_count[T](conn, T.table_name())
            self._hand_back(conn)
            return c
        except e:
            self._hand_back(conn)
            raise e^

    def create_table[T: NovaModel](mut self) raises:
        """Create the table for *T* if it does not exist."""
        var conn = self._borrow()
        try:
            _py_create_table[T](conn, comptime_column_defs[T](), T.table_name())
            self._hand_back(conn)
        except e:
            self._hand_back(conn)
            raise e^

    def create_all[*Ts: NovaModel](mut self) raises:
        """Create tables for every model listed."""
        comptime for i in range(len(Ts)):
            self.create_table[Ts[i]]()

    def drop_table[T: NovaModel](mut self) raises:
        """Drop the table for *T*."""
        var conn = self._borrow()
        try:
            _py_drop_table[T](conn, T.table_name())
            self._hand_back(conn)
        except e:
            self._hand_back(conn)
            raise e^

    # ── Transaction control ────────────────────────────────────────

    def begin(mut self) raises:
        """Start a new transaction and hold its connection.

        The borrowed connection stays with this session until
        :meth:`commit` or :meth:`rollback`. Calling ``begin`` twice
        without finishing the first one raises instead of stranding the
        earlier connection outside the pool.

        CRUD issued between ``begin`` and ``commit`` runs on that same
        connection, so the block really is one transaction: a row
        written in it is visible to reads in it, and ``rollback`` takes
        it back. Statements issued with no transaction open borrow and
        return a connection each, exactly as they always did.
        """
        if self._holding:
            raise Error(
                "PooledSession.begin: a transaction is already open — "
                "commit or roll back before starting another"
            )
        var conn = self._pool.acquire()
        _ = conn.execute("BEGIN")
        self._held = conn
        self._holding = True

    def commit(mut self) raises:
        """Commit the transaction opened by :meth:`begin`.

        With no transaction open this commits a freshly borrowed
        connection, which is what it always did.
        """
        if self._holding:
            var conn = self._held
            _ = conn.commit()
            self._pool.release(conn)
            self._held = PythonObject(None)
            self._holding = False
            return
        var conn = self._pool.acquire()
        _ = conn.commit()
        self._pool.release(conn)

    def rollback(mut self) raises:
        """Roll back the transaction opened by :meth:`begin`.

        With no transaction open this rolls back a freshly borrowed
        connection, which is what it always did.
        """
        if self._holding:
            var conn = self._held
            _ = conn.rollback()
            self._pool.release(conn)
            self._held = PythonObject(None)
            self._holding = False
            return
        var conn = self._pool.acquire()
        _ = conn.rollback()
        self._pool.release(conn)

    # ── Lifecycle ─────────────────────────────────────────────────

    def close(mut self):
        """Close the underlying connection pool.

        Covenant: idempotent and never raises (delegates to
        :meth:`ConnectionPool.close`, which has the same contract).
        Ownership: this session shares the pool by reference
        (copyable) and delegates to :meth:`ConnectionPool.close` — close
        the pool once after every session is done.
        """
        if self._holding:
            try:
                var conn = self._held
                _ = conn.rollback()
                self._pool.release(conn)
                self._held = PythonObject(None)
            except:
                pass  # pool already gone; nothing left to hand back
            self._holding = False
        self._pool.close()

    def in_transaction(self) -> Bool:
        """True while a transaction opened by :meth:`begin` is open."""
        return self._holding

    def pool(self) -> ConnectionPool:
        """Expose the underlying pool (e.g. to close it explicitly)."""
        return self._pool.copy()


# ── Python‑level CRUD helpers ────────────────────────────────────────
# These delegate all SQL work to Python, avoiding Mojo struct dispatch
# issues.  Both SQLite and PostgreSQL connections support the same
# cursor / execute / fetch API.


def _py_save[T: NovaModel](
    conn: PythonObject,
    col_values: PythonObject,
    py_col_names: PythonObject,
    table_name: String,
    id_column: String,
) raises -> Int:
    """INSERT a row via raw Python connection."""
    var q_cols = _quote_py_list(py_col_names)
    var n_cols = len(py_col_names)
    var py_placeholders = Python.list()
    for _ in range(n_cols):
        _ = py_placeholders.append("?")

    var sep = PythonObject(", ")
    var sql = PythonObject("INSERT INTO {} ({}) VALUES ({})").format(
        PythonObject(_quote_ident(table_name)),
        sep.join(q_cols),
        sep.join(py_placeholders),
    )
    var cursor = conn.cursor()
    _ = cursor.execute(String(sql), col_values)
    # Get last row id via Python
    var lastid = cursor.lastrowid
    # ``None`` is a singleton, so identity is ``id()`` equality: one builtin
    # call instead of compiling ``lambda o: o is None`` on every insert.
    var b = Python.import_module("builtins")
    if Int(py=Python.int(b.id(lastid))) != Int(
        py=Python.int(b.id(PythonObject(None)))
    ):
        return Int(py=lastid)
    return 0


def _py_find_all[T: NovaModel](
    conn: PythonObject,
    py_cols: PythonObject,
    table_name: String,
) raises -> PythonObject:
    """SELECT * via raw Python connection."""
    var q_cols = _quote_py_list(py_cols)
    var sep = PythonObject(", ")
    var sql = PythonObject("SELECT {} FROM {}").format(
        sep.join(q_cols),
        PythonObject(_quote_ident(table_name)),
    )
    var cursor = conn.cursor()
    _ = cursor.execute(String(sql), Python.list())
    return cursor.fetchall()


def _py_find_by_id[T: NovaModel](
    conn: PythonObject,
    py_cols: PythonObject,
    table_name: String,
    id_column: String,
    id: Int,
) raises -> PythonObject:
    """SELECT * WHERE id = ? via raw Python connection."""
    var q_cols = _quote_py_list(py_cols)
    var sep = PythonObject(", ")
    var sql_template = PythonObject("SELECT {} FROM {} WHERE {} = ?")
    var sql = sql_template.format(
        sep.join(q_cols),
        PythonObject(_quote_ident(table_name)),
        PythonObject(_quote_ident(id_column)),
    )
    var params = Python.list()
    _ = params.append(id)
    var cursor = conn.cursor()
    _ = cursor.execute(String(sql), params)
    return cursor.fetchone()


def _py_delete_by_id[T: NovaModel](
    conn: PythonObject,
    table_name: String,
    id_column: String,
    id: Int,
) raises -> Int:
    """DELETE WHERE id = ? via raw Python connection."""
    var sql = PythonObject("DELETE FROM {} WHERE {} = ?").format(
        PythonObject(_quote_ident(table_name)),
        PythonObject(_quote_ident(id_column)),
    )
    var params = Python.list()
    _ = params.append(id)
    var cursor = conn.cursor()
    _ = cursor.execute(String(sql), params)
    return Int(py=cursor.rowcount)


def _py_count[T: NovaModel](
    conn: PythonObject,
    table_name: String,
) raises -> Int:
    """SELECT COUNT(*) via raw Python connection."""
    var sql = PythonObject("SELECT COUNT(*) FROM {}").format(
        PythonObject(_quote_ident(table_name)),
    )
    var cursor = conn.cursor()
    _ = cursor.execute(String(sql), Python.list())
    var row = cursor.fetchone()
    return Int(py=row[0])


def _py_create_table[T: NovaModel](
    conn: PythonObject,
    col_defs: String,
    table_name: String,
) raises:
    """CREATE TABLE IF NOT EXISTS via raw Python connection."""
    var sql = (
        "CREATE TABLE IF NOT EXISTS " + _quote_ident(table_name)
        + " (" + col_defs + ")"
    )
    _ = conn.execute(sql)


def _py_drop_table[T: NovaModel](
    conn: PythonObject,
    table_name: String,
) raises:
    """DROP TABLE IF EXISTS via raw Python connection."""
    var sql = "DROP TABLE IF EXISTS " + _quote_ident(table_name)
    _ = conn.execute(sql)


# ── Identifier quoting ───────────────────────────────────────────────


def _quote_ident(name: String) raises -> String:
    """Double‑quote an identifier (table or column name)."""
    var escaped = PythonObject(name).replace('"', '""')
    return '"' + String(escaped) + '"'


def _quote_py_list(py_names: PythonObject) raises -> PythonObject:
    """Return a Python list of double‑quoted identifiers."""
    var q = Python.list()
    var n = len(py_names)
    for i in range(n):
        var raw_name = py_names[i]
        var escaped = raw_name.replace('"', '""')
        var qname = '"' + String(escaped) + '"'
        _ = q.append(qname)
    return q
