"""Pure-Mojo SQLite driver over libsqlite3 (FFI).

Replaces Python's ``sqlite3`` module with direct C calls into
``libsqlite3``: SQL is prepared, parameters are bound and rows are
stepped entirely in Mojo.  Row results are still handed back as
``PythonObject`` tuples (the ``DatabaseDriver`` contract the rest of
the ORM is built on), but the *per-row* work touches Python exactly
once per column value instead of once per byte.

Ownership — copies share one connection::

    var a = SQLiteFFIDriver.connect("sqlite:///app.db")
    var b = a.copy()          # same sqlite3* handle, same transaction
    # the connection is sqlite3_close_v2'd when the last copy drops,
    # or immediately when any copy calls close()

That matches the Python driver, where every copy held a reference to
the same ``sqlite3.Connection`` — the ORM relies on it: ``Query.bind()``
stores an Engine copy and later executes through it, expecting to see
the caller's transaction.

Link notes: this module calls ``sqlite3_*`` symbols, so programs using
it must be linked against libsqlite3 — ``mojo build ... -Xlinker
-lsqlite3``.  ``mojo run`` (JIT) cannot resolve external library
symbols, so use the built binary.

Usage::

    var db = SQLiteFFIDriver.connect("sqlite:///app.db")
    db.execute("CREATE TABLE IF NOT EXISTS t (x INTEGER, y TEXT)", ())
    var rows = db.fetch_all("SELECT * FROM t WHERE x > ?", (1,))
"""

from std.ffi import c_int, external_call
from std.memory import ArcPointer, Pointer, stack_allocation
from std.python import Python, PythonObject
from std.collections import List

from nova.orm.driver import DatabaseDriver


# ── SQLite constants ─────────────────────────────────────────────────────

comptime _OK: c_int = 0          # SQLITE_OK
comptime _ROW: c_int = 100       # SQLITE_ROW
comptime _DONE: c_int = 101      # SQLITE_DONE

comptime _C_INTEGER: c_int = 1   # SQLITE_INTEGER
comptime _C_FLOAT: c_int = 2     # SQLITE_FLOAT
comptime _C_TEXT: c_int = 3      # SQLITE_TEXT
comptime _C_BLOB: c_int = 4      # SQLITE_BLOB
comptime _C_NULL: c_int = 5      # SQLITE_NULL

# 每个连接缓存多少条已准备的语句（超出后淘汰最早的一条）
comptime STMT_CACHE_CAP: Int = 64


# ── Shared state ─────────────────────────────────────────────────────────


struct _SqliteConn(Movable):
    """The exclusive part of a connection, shared by every driver copy.

    Lives behind an ``ArcPointer`` so copies behave like today's Python
    driver: one handle, one transaction, one ``rowcount``/``lastrowid``
    pair.  The handle is released when the last copy drops.
    """

    var db: UInt64
    var changes: Int
    var lastrowid: Int
    var cache_sql: List[String]
    var cache_stmt: List[UInt64]

    def __init__(out self, db: UInt64):
        self.db = db
        self.changes = 0
        self.lastrowid = 0
        self.cache_sql = List[String]()
        self.cache_stmt = List[UInt64]()

    def finalize_cache(mut self):
        """sqlite3_finalize every cached statement (called before close)."""
        for i in range(len(self.cache_stmt)):
            _ = external_call["sqlite3_finalize", c_int](self.cache_stmt[i])
        self.cache_sql = List[String]()
        self.cache_stmt = List[UInt64]()

    def __deinit__(deinit self):
        """Finalize cached statements, then sqlite3_close_v2 the handle."""
        if self.db == 0:
            return
        self.finalize_cache()
        _ = external_call["sqlite3_close_v2", c_int](self.db)


struct _PyHelpers(Copyable, ImplicitlyCopyable, Movable):
    """Python callables/objects compiled once per driver instance.

    ``Python.evaluate`` compiles its source string on every call, so
    anything sitting inside a per-row / per-parameter loop is built
    here at connect time and then merely *invoked* in the loop.
    """

    var cursor_cls: PythonObject   # rowcount/lastrowid carrier class
    var pack_fn: PythonObject      # executemany parameter packer
    var string_at: PythonObject    # ctypes.string_at(addr, n) -> bytes
    var cast_fn: PythonObject      # ctypes.cast(addr, py_object).value
    var none_addr: Int             # id(None) — 取 None 时复用的地址
    var is_int: PythonObject
    var is_float: PythonObject
    var is_str: PythonObject
    var is_bytes: PythonObject
    var to_tuple: PythonObject
    var to_byte_list: PythonObject
    var none: PythonObject
    var len_fn: PythonObject    # len(x) — 循环里不再现编译源码
    var classify: PythonObject  # 一次调用给出绑定种类
    var set_attr: PythonObject  # setattr(obj, name, value)

    def __init__(out self) raises:
        self.cursor_cls = _make_cursor_class()
        self.pack_fn = _make_pack_fn()
        self.string_at = Python.import_module("ctypes").string_at
        self.cast_fn = Python.evaluate(
            "lambda a: __import__('ctypes').cast(a, "
            "__import__('ctypes').py_object).value"
        )
        self.none_addr = Int(py=Python.evaluate("lambda: id(None)")())
        self.is_int = Python.evaluate("lambda v: isinstance(v, int)")
        self.is_float = Python.evaluate("lambda v: isinstance(v, float)")
        self.is_str = Python.evaluate("lambda v: isinstance(v, str)")
        self.is_bytes = Python.evaluate("lambda v: isinstance(v, bytes)")
        self.to_tuple = Python.evaluate("lambda l: tuple(l)")
        self.to_byte_list = Python.evaluate("lambda b: list(b)")
        self.none = Python.evaluate("lambda: None")()
        self.len_fn = Python.evaluate("lambda x: len(x)")
        self.classify = Python.evaluate(
            "lambda v: 1 if isinstance(v, int) else "
            "(2 if isinstance(v, float) else "
            "(3 if isinstance(v, str) else "
            "(4 if isinstance(v, bytes) else 5)))"
        )
        self.set_attr = Python.evaluate("lambda o, n, v: setattr(o, n, v)")


# ── Low-level helpers ────────────────────────────────────────────────────


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native pointer value out of a byte slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _py_bytes(h: _PyHelpers, ptr: UInt64, n: Int) raises -> PythonObject:
    """Copy *n* bytes out of a C pointer into a Python ``bytes``."""
    if ptr == 0 or n == 0:
        return h.string_at(PythonObject(0), PythonObject(0))
    return h.string_at(PythonObject(Int(ptr)), PythonObject(n))


def _db_errmsg(h: _PyHelpers, db: UInt64) raises -> String:
    """sqlite3_errmsg(db) as a String."""
    var ptr = external_call["sqlite3_errmsg", UInt64](db)
    if ptr == 0:
        return String("unknown error")
    var n = Int(external_call["strlen", c_int](ptr))
    return String(h.string_at(PythonObject(Int(ptr)), PythonObject(n)).decode("utf-8"))


def _check_rc(rc: c_int, h: _PyHelpers, db: UInt64, ctx: String) raises:
    if Int(rc) != Int(_OK):
        raise Error(
            "sqlite_ffi: " + ctx + " failed (rc=" + String(Int(rc)) + "): "
            + _db_errmsg(h, db)
        )


def _py_bytes_to_list(h: _PyHelpers, pv: PythonObject) raises -> List[UInt8]:
    """Copy a Python ``bytes`` into a ``List[UInt8]`` (for blob binds)."""
    var items = h.to_byte_list(pv)
    var n = Int(py=h.len_fn(items))
    var out = List[UInt8]()
    for i in range(n):
        out.append(UInt8(Int(py=items[i])))
    return out^


def _parse_sqlite_url(url: String) -> String:
    """Map ``sqlite:///path`` / ``sqlite:///:memory:`` to a filename."""
    var prefix = "sqlite:///"
    if url.startswith(prefix):
        return String(url[byte=prefix.byte_length():url.byte_length()])
    if url == "sqlite:///:memory:":
        return String(":memory:")
    if url.startswith("sqlite://"):
        return String(url[byte=9:url.byte_length()])
    return url


def _make_cursor_class() raises -> PythonObject:
    """Python class mimicking the ``rowcount``/``lastrowid`` cursor API."""
    var ns = Python.evaluate("lambda: dict()")()
    var _exec = Python.evaluate("lambda c, n: exec(c, n)")
    var src = """class _NovaFFICursor:
    def __init__(self):
        self.rowcount = -1
        self.lastrowid = 0
        self.description = None
"""
    _ = _exec(PythonObject(src), ns)
    return Python.evaluate("lambda d, k: d[k]")(ns, PythonObject("_NovaFFICursor"))


def _make_pack_fn() raises -> PythonObject:
    """Python helper that packs a parameter sequence into flat C buffers.

    Returns ``(kbuf, ibuf, fbuf, tbuf, obuf, nrows, ncols)`` where each
    buffer is a ``ctypes`` byte buffer Mojo can read through a raw
    pointer — enabling a zero-Python-call bind loop for ``executemany``.

    ``kinds`` codes: 1=int64, 2=float64, 3=text, 4=blob, 5=null.  Text
    and blob payloads live in ``tbuf`` addressed by the ``obuf`` table
    of ``(offset, length)`` int64 pairs, one pair per text/blob cell.
    """
    var ns = Python.evaluate("lambda: dict()")()
    var _exec = Python.evaluate("lambda c, n: exec(c, n)")
    var src = """def _nova_pack_seq(seq, ncols):
    import ctypes
    from array import array
    kinds = bytearray()
    ints = []
    floats = []
    tbuf = bytearray()
    obuf = []
    for row in seq:
        for v in row:
            t = v.__class__
            if t is int:
                kinds.append(1); ints.append(v)
            elif t is float:
                kinds.append(2); floats.append(v)
            elif t is str:
                kinds.append(3)
                b = v.encode('utf-8')
                obuf.append(len(tbuf)); obuf.append(len(b))
                tbuf += b
            elif v is None:
                kinds.append(5)
            else:
                kinds.append(4)
                b = bytes(v)
                obuf.append(len(tbuf)); obuf.append(len(b))
                tbuf += b
    ib = array('q', ints).tobytes() if ints else b''
    fb = array('d', floats).tobytes() if floats else b''
    ob = array('q', obuf).tobytes() if obuf else b''
    return (ctypes.create_string_buffer(bytes(kinds), max(len(kinds), 1)),
            ctypes.create_string_buffer(ib, max(len(ib), 1)),
            ctypes.create_string_buffer(fb, max(len(fb), 1)),
            ctypes.create_string_buffer(bytes(tbuf), max(len(tbuf), 1)),
            ctypes.create_string_buffer(ob, max(len(ob), 1)),
            len(seq), ncols)
"""
    _ = _exec(PythonObject(src), ns)
    return Python.evaluate("lambda d, k: d[k]")(ns, PythonObject("_nova_pack_seq"))


def _classify(h: _PyHelpers, pv: PythonObject) raises -> Int:
    """Bind kind of *pv*: 1=int, 2=float, 3=text, 4=blob, 5=null.

    One Python call (a helper compiled once per driver) instead of up to
    four ``Python.evaluate`` round trips — ``evaluate`` recompiles its
    source string every time, which dominated the cost of point selects.
    """
    return Int(py=h.classify(pv))


def _bind_params(h: _PyHelpers, stmt: UInt64, db: UInt64, params: PythonObject) raises:
    """Bind a Python sequence of parameters onto a prepared statement."""
    var n = Int(py=h.len_fn(params))
    for i in range(n):
        var pv = params[i]
        var kind = _classify(h, pv)
        var idx = c_int(i + 1)
        if kind == 1:
            var iv = Int64(Int(py=pv))
            var rc = external_call["sqlite3_bind_int64", c_int](stmt, idx, iv)
            _check_rc(rc, h, db, "bind int64")
        elif kind == 2:
            var fv = Float64(py=pv)
            var rc = external_call["sqlite3_bind_double", c_int](stmt, idx, fv)
            _check_rc(rc, h, db, "bind double")
        elif kind == 3:
            var sv = String(pv)
            var rc = external_call["sqlite3_bind_text", c_int](
                stmt, idx, sv.as_c_string_slice(), c_int(sv.byte_length()),
                Int64(-1),
            )
            _check_rc(rc, h, db, "bind text")
        elif kind == 4:
            var buf = _py_bytes_to_list(h, pv)
            var rc = external_call["sqlite3_bind_blob", c_int](
                stmt, idx, buf.unsafe_ptr().unsafe_bitcast[NoneType](),
                c_int(len(buf)), Int64(-1),
            )
            _check_rc(rc, h, db, "bind blob")
        else:
            var rc = external_call["sqlite3_bind_null", c_int](stmt, idx)
            _check_rc(rc, h, db, "bind null")


def _cell_value(h: _PyHelpers, stmt: UInt64, ci: c_int) raises -> UInt64:
    """Build one cell value as a new Python object (GIL held by caller)."""
    var ctype = Int(external_call["sqlite3_column_type", c_int](stmt, ci))
    if ctype == Int(_C_INTEGER):
        var iv = Int64(external_call["sqlite3_column_int64", Int64](stmt, ci))
        return external_call["PyLong_FromLongLong", UInt64](iv)
    if ctype == Int(_C_FLOAT):
        var fv = Float64(external_call["sqlite3_column_double", Float64](stmt, ci))
        return external_call["PyFloat_FromDouble", UInt64](fv)
    if ctype == Int(_C_TEXT):
        var ptr = external_call["sqlite3_column_text", UInt64](stmt, ci)
        var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
        if ptr == 0:
            var empty: String = ""
            return external_call["PyUnicode_FromStringAndSize", UInt64](
                empty.as_c_string_slice(), 0
            )
        return external_call["PyUnicode_FromStringAndSize", UInt64](
            Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(ptr)
            ).unsafe_bitcast[NoneType](), nb
        )
    if ctype == Int(_C_BLOB):
        var ptr = external_call["sqlite3_column_blob", UInt64](stmt, ci)
        var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
        if ptr == 0:
            var empty: String = ""
            return external_call["PyBytes_FromStringAndSize", UInt64](
                empty.as_c_string_slice(), 0
            )
        return external_call["PyBytes_FromStringAndSize", UInt64](
            Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(ptr)
            ).unsafe_bitcast[NoneType](), nb
        )
    _ = external_call["Py_IncRef", NoneType](h.none_addr)
    return UInt64(h.none_addr)


def _read_row_raw(h: _PyHelpers, stmt: UInt64) raises -> UInt64:
    """Build one row as a Python tuple through the CPython C-API.

    Caller must hold the GIL.  Every value is produced by a single C
    call (``PyLong_FromLongLong``, ``PyUnicode_FromStringAndSize``, …)
    instead of the two-or-three round trips the ``PythonObject`` route
    needs per cell — that is what closes the gap with CPython's own
    sqlite3 module, which builds its rows the same way.

    Returns a *new* reference to the tuple (the caller owns it).
    """
    var ncol = Int(external_call["sqlite3_column_count", c_int](stmt))
    var row = external_call["PyTuple_New", UInt64](ncol)
    for c in range(ncol):
        var ci = c_int(c)
        var obj = _cell_value(h, stmt, ci)
        _ = external_call["PyTuple_SetItem", c_int](row, ci, obj)
    return row


def _read_rows_capi(h: _PyHelpers, stmt: UInt64) raises -> PythonObject:
    """Drain *stmt* into a Python list of tuples with one GIL acquisition."""
    var gil = external_call["PyGILState_Ensure", c_int]()
    var lst = external_call["PyList_New", UInt64](0)
    try:
        while True:
            var rc = Int(external_call["sqlite3_step", c_int](stmt))
            if rc == Int(_ROW):
                var row = _read_row_raw(h, stmt)
                _ = external_call["PyList_Append", c_int](lst, row)
                _ = external_call["Py_DecRef", NoneType](row)  # list owns it now
            elif rc == Int(_DONE):
                break
            else:
                raise Error("sqlite_ffi: step failed (rc=" + String(rc) + ")")
    finally:
        _ = external_call["PyGILState_Release", c_int](gil)
    return h.cast_fn(PythonObject(Int(lst)))


def _read_row(h: _PyHelpers, stmt: UInt64) raises -> PythonObject:
    """Convert the current row of *stmt* into a Python tuple."""
    var ncol = Int(external_call["sqlite3_column_count", c_int](stmt))
    var row = Python.list()
    for c in range(ncol):
        var ci = c_int(c)
        var ctype = Int(external_call["sqlite3_column_type", c_int](stmt, ci))
        if ctype == Int(_C_INTEGER):
            var iv = Int64(external_call["sqlite3_column_int64", Int64](stmt, ci))
            _ = row.append(PythonObject(Int(iv)))
        elif ctype == Int(_C_FLOAT):
            var fv = Float64(external_call["sqlite3_column_double", Float64](stmt, ci))
            _ = row.append(PythonObject(fv))
        elif ctype == Int(_C_TEXT):
            var ptr = external_call["sqlite3_column_text", UInt64](stmt, ci)
            var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
            _ = row.append(_py_bytes(h, ptr, nb).decode("utf-8"))
        elif ctype == Int(_C_BLOB):
            var ptr = external_call["sqlite3_column_blob", UInt64](stmt, ci)
            var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
            _ = row.append(_py_bytes(h, ptr, nb))
        else:
            _ = row.append(h.none)
    return h.to_tuple(row)


# ── Driver ───────────────────────────────────────────────────────────────


struct SQLiteFFIDriver(DatabaseDriver, Copyable, ImplicitlyCopyable, Movable):
    """DatabaseDriver implementation over raw libsqlite3 FFI.

    The driver keeps a ``sqlite3*`` handle behind an ``ArcPointer`` and
    prepares/steps every statement in Mojo.  ``execute``/``executemany``
    return a small Python cursor object exposing ``rowcount`` /
    ``lastrowid`` (the surface the rest of the ORM relies on);
    ``fetch_all`` / ``fetch_one`` return list-of-tuples / single tuple,
    both as ``PythonObject``.

    Copies share the connection — see the module docstring for why.
    """

    var _conn: ArcPointer[_SqliteConn]
    var _helpers: _PyHelpers

    def __init__(
        out self,
        conn: ArcPointer[_SqliteConn],
        helpers: _PyHelpers,
    ):
        self._conn = conn
        self._helpers = helpers

    @staticmethod
    def connect(url: String) raises -> Self:
        """Open a libsqlite3 connection (WAL + foreign keys enabled)."""
        var path = _parse_sqlite_url(url)
        var db_slot = stack_allocation[8, UInt8]()
        for i in range(8):
            db_slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))
        var path_str: String = path
        var rc = external_call["sqlite3_open", c_int](
            path_str.as_c_string_slice(), db_slot.unsafe_bitcast[NoneType](),
        )
        if Int(rc) != Int(_OK):
            raise Error("sqlite_ffi: open failed: " + path)
        var db = _read_u64_slot(db_slot)
        if db == 0:
            raise Error("sqlite_ffi: open returned a null handle: " + path)
        var helpers = _PyHelpers()
        _check_rc(rc, helpers, db, "open")
        var drv = SQLiteFFIDriver(ArcPointer[_SqliteConn](_SqliteConn(db)), helpers)
        _ = drv._exec_raw("PRAGMA journal_mode=WAL")
        _ = drv._exec_raw("PRAGMA foreign_keys=ON")
        return drv^

    # ── Ownership helpers ─────────────────────────────────────────

    def _db(mut self) raises -> UInt64:
        """Return the raw handle, raising if the connection is closed.

        Every entry point funnels through here: after ``close()`` the
        handle is zeroed for *all* copies, so a stale driver reports an
        error instead of dereferencing freed memory.
        """
        var db = self._conn[].db
        if db == 0:
            raise Error("sqlite_ffi: connection is closed")
        return db

    def close(mut self):
        """Release the raw ``sqlite3`` handle for every driver copy.

        Covenant: idempotent (the sentinel ``0`` marks an already-closed
        connection) and never raises (a failed ``sqlite3_close_v2`` is
        swallowed).  Ownership: the handle is shared through an
        ``ArcPointer``, so this affects copies too — matching the Python
        driver, where all references saw a closed connection.
        """
        var db = self._conn[].db
        if db == 0:
            return
        self._conn[].finalize_cache()
        self._conn[].db = 0
        _ = external_call["sqlite3_close_v2", c_int](db)

    # ── Internals ────────────────────────────────────────────────

    def _exec_raw(mut self, sql: String) raises -> c_int:
        """Run a bare statement (no params, no rows)."""
        var db = self._db()
        var sql_str: String = sql
        var rc = external_call["sqlite3_exec", c_int](
            db, sql_str.as_c_string_slice(),
            UInt64(0), UInt64(0), UInt64(0),
        )
        _check_rc(rc, self._helpers, db, sql)
        return rc

    def _prepare(mut self, sql: String) raises -> UInt64:
        """Compile *sql* and return the ``sqlite3_stmt*`` handle."""
        var db = self._db()
        var stmt_slot = stack_allocation[8, UInt8]()
        for i in range(8):
            stmt_slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))
        var sql_str: String = sql
        var rc = external_call["sqlite3_prepare_v2", c_int](
            db, sql_str.as_c_string_slice(), c_int(-1),
            stmt_slot.unsafe_bitcast[NoneType](), UInt64(0),
        )
        if Int(rc) != Int(_OK):
            raise Error("sqlite_ffi: prepare failed: " + _db_errmsg(self._helpers, db))
        var stmt = _read_u64_slot(stmt_slot)
        if stmt == 0:
            raise Error("sqlite_ffi: prepare returned a null statement")
        return stmt

    def _acquire_stmt(mut self, sql: String) raises -> UInt64:
        """Return a prepared statement for *sql*, reusing a cached one.

        CPython's sqlite3 module keeps a statement cache internally;
        without one here every execute() pays a full parse + plan, which
        is what made the naive FFI path several times slower than the
        Python driver on point selects.  The cache lives in the shared
        connection, is reset/cleared before each reuse (so bindings from
        the previous round are dropped), and every statement is
        finalized before the handle is closed.
        """
        for i in range(len(self._conn[].cache_sql)):
            if self._conn[].cache_sql[i] == sql:
                var cached = self._conn[].cache_stmt[i]
                _ = external_call["sqlite3_reset", c_int](cached)
                _ = external_call["sqlite3_clear_bindings", c_int](cached)
                return cached
        var stmt = self._prepare(sql)
        if len(self._conn[].cache_sql) >= STMT_CACHE_CAP:
            _ = external_call["sqlite3_finalize", c_int](
                self._conn[].cache_stmt[0]
            )
            var keep_sql = List[String]()
            var keep_stmt = List[UInt64]()
            for i in range(1, len(self._conn[].cache_sql)):
                keep_sql.append(self._conn[].cache_sql[i].copy())
                keep_stmt.append(self._conn[].cache_stmt[i])
            self._conn[].cache_sql = keep_sql^
            self._conn[].cache_stmt = keep_stmt^
        self._conn[].cache_sql.append(sql.copy())
        self._conn[].cache_stmt.append(stmt)
        return stmt

    def _release_stmt(mut self, stmt: UInt64):
        """Put *stmt* back to its initial state (it stays in the cache)."""
        _ = external_call["sqlite3_reset", c_int](stmt)
        _ = external_call["sqlite3_clear_bindings", c_int](stmt)

    def _sync_meta(mut self, db: UInt64):
        self._conn[].changes = Int(external_call["sqlite3_changes", c_int](db))
        self._conn[].lastrowid = Int(
            external_call["sqlite3_last_insert_rowid", Int64](db)
        )

    def _new_cursor(mut self) raises -> PythonObject:
        var cur = self._helpers.cursor_cls()
        _ = self._helpers.set_attr(
            cur, PythonObject("rowcount"), PythonObject(self._conn[].changes)
        )
        _ = self._helpers.set_attr(
            cur, PythonObject("lastrowid"), PythonObject(self._conn[].lastrowid)
        )
        return cur

    # ── DatabaseDriver implementation ────────────────────────────

    def execute(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var db = self._db()
        var stmt = self._acquire_stmt(sql)
        try:
            _bind_params(self._helpers, stmt, db, params)
            while True:
                var rc = Int(external_call["sqlite3_step", c_int](stmt))
                if rc == Int(_DONE):
                    break
                elif rc == Int(_ROW):
                    continue  # drain rows (PEP-249 execute semantics)
                else:
                    _check_rc(c_int(rc), self._helpers, db, "step")
            self._sync_meta(db)
        finally:
            self._release_stmt(stmt)
        return self._new_cursor()

    def executemany(
        mut self, sql: String, seq_of_params: PythonObject
    ) raises -> PythonObject:
        """Batched insert with a single prepare and a pure-FFI bind loop.

        The whole parameter sequence is packed once into flat C buffers
        on the Python side; the per-row bind/step cycle then runs
        entirely in Mojo without crossing the Python boundary.
        """
        var db = self._db()
        var stmt = self._acquire_stmt(sql)
        var ncols = Int(
            external_call["sqlite3_bind_parameter_count", c_int](stmt)
        )
        var packed = self._helpers.pack_fn(seq_of_params, PythonObject(ncols))
        var _get = Python.evaluate("lambda t, i: t[i]")
        var _addr = Python.evaluate(
            "lambda b: __import__('ctypes').addressof(b)"
        )

        var kbuf = _get(packed, PythonObject(0))
        var ibuf = _get(packed, PythonObject(1))
        var fbuf = _get(packed, PythonObject(2))
        var tbuf = _get(packed, PythonObject(3))
        var obuf = _get(packed, PythonObject(4))
        var nrows = Int(py=_get(packed, PythonObject(5)))

        var kinds_ptr = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(py=_addr(kbuf))
        )
        var ints_ptr = Pointer[Int64, MutUntrackedOrigin](
            unsafe_from_address=Int(py=_addr(ibuf))
        )
        var floats_ptr = Pointer[Float64, MutUntrackedOrigin](
            unsafe_from_address=Int(py=_addr(fbuf))
        )
        var blob_ptr = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(py=_addr(tbuf))
        )
        var off_ptr = Pointer[Int64, MutUntrackedOrigin](
            unsafe_from_address=Int(py=_addr(obuf))
        )

        var total = 0
        # The packer stores each type in its own dense array (ints only
        # contains int cells, floats only float cells, obuf only the
        # (offset, length) pairs of text/blob cells), so every type gets
        # its own cursor instead of the row-major cell index.
        var i_pos = 0
        var f_pos = 0
        var o_pos = 0
        try:
            for r in range(nrows):
                var base = r * ncols
                for c in range(ncols):
                    var idx = base + c
                    var k = Int(kinds_ptr.unsafe_offset(idx).unsafe_load())
                    var cidx = c_int(c + 1)
                    if k == 1:
                        var iv = ints_ptr.unsafe_offset(i_pos).unsafe_load()
                        i_pos += 1
                        var rc = external_call["sqlite3_bind_int64", c_int](
                            stmt, cidx, iv
                        )
                        _check_rc(rc, self._helpers, db, "bind int64")
                    elif k == 2:
                        var fv = floats_ptr.unsafe_offset(f_pos).unsafe_load()
                        f_pos += 1
                        var rc = external_call["sqlite3_bind_double", c_int](
                            stmt, cidx, fv
                        )
                        _check_rc(rc, self._helpers, db, "bind double")
                    elif k == 3 or k == 4:
                        var off = off_ptr.unsafe_offset(o_pos * 2).unsafe_load()
                        var ln = off_ptr.unsafe_offset(o_pos * 2 + 1).unsafe_load()
                        o_pos += 1
                        var data = blob_ptr.unsafe_offset(Int(off))
                        if k == 3:
                            var rc = external_call[
                                "sqlite3_bind_text", c_int
                            ](stmt, cidx, data.unsafe_bitcast[NoneType](),
                              c_int(Int(ln)), Int64(-1))
                            _check_rc(rc, self._helpers, db, "bind text")
                        else:
                            var rc = external_call[
                                "sqlite3_bind_blob", c_int
                            ](stmt, cidx, data.unsafe_bitcast[NoneType](),
                              c_int(Int(ln)), Int64(-1))
                            _check_rc(rc, self._helpers, db, "bind blob")
                    else:
                        var rc = external_call["sqlite3_bind_null", c_int](
                            stmt, cidx
                        )
                        _check_rc(rc, self._helpers, db, "bind null")
                while True:
                    var rc = Int(external_call["sqlite3_step", c_int](stmt))
                    if rc == Int(_DONE):
                        break
                    elif rc == Int(_ROW):
                        continue
                    else:
                        _check_rc(c_int(rc), self._helpers, db, "step-many")
                # sqlite3_changes only reports the *last* statement, so
                # accumulate the per-row count ourselves.
                total += Int(external_call["sqlite3_changes", c_int](db))
                _ = external_call["sqlite3_reset", c_int](stmt)
            self._conn[].changes = total
            self._conn[].lastrowid = Int(
                external_call["sqlite3_last_insert_rowid", Int64](db)
            )
        finally:
            self._release_stmt(stmt)
        return self._new_cursor()

    def fetch_all(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var db = self._db()
        var stmt = self._acquire_stmt(sql)
        try:
            _bind_params(self._helpers, stmt, db, params)
            return _read_rows_capi(self._helpers, stmt)
        finally:
            self._release_stmt(stmt)

    def fetch_one(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var db = self._db()
        var stmt = self._acquire_stmt(sql)
        try:
            _bind_params(self._helpers, stmt, db, params)
            var rc = Int(external_call["sqlite3_step", c_int](stmt))
            if rc != Int(_ROW) and rc != Int(_DONE):
                _check_rc(c_int(rc), self._helpers, db, "fetch one")
            if rc != Int(_ROW):
                return self._helpers.none
            var gil = external_call["PyGILState_Ensure", c_int]()
            var row = _read_row_raw(self._helpers, stmt)
            _ = external_call["PyGILState_Release", c_int](gil)
            return self._helpers.cast_fn(PythonObject(Int(row)))
        finally:
            self._release_stmt(stmt)

    def begin(mut self) raises:
        _ = self._exec_raw("BEGIN")

    def commit(mut self) raises:
        _ = self._exec_raw("COMMIT")

    def rollback(mut self) raises:
        _ = self._exec_raw("ROLLBACK")

    def last_row_id(mut self) raises -> Int:
        return self._conn[].lastrowid

    def row_count(mut self) raises -> Int:
        return self._conn[].changes
