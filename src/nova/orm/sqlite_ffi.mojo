"""Pure-Mojo SQLite driver over libsqlite3 (FFI).

Replaces the Python ``sqlite3`` module with direct C calls into
``libsqlite3``: SQL is parsed, parameters are bound and rows are
stepped entirely in Mojo, removing the Python interpreter from the
execution loop.  Row results are still handed back as ``PythonObject``
tuples so the rest of the ORM needs no changes.

Link notes: this module calls ``sqlite3_*`` symbols, so programs using
it must be linked against libsqlite3.  ``mojo build`` accepts this via
``-Xlinker -lsqlite3``; ``mojo run`` (JIT) cannot resolve external
library symbols, so tests run with the built binary.

Usage — drop-in for ``SQLiteDriver``::

    from nova.orm.sqlite_ffi import SQLiteFFIDriver

    var db = SQLiteFFIDriver.connect("sqlite:///app.db")
    db.execute("CREATE TABLE IF NOT EXISTS t (x INTEGER, y TEXT)", ())
    var rows = db.fetch_all("SELECT * FROM t WHERE x > ?", (1,))
"""

from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation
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


# ── Low-level helpers ────────────────────────────────────────────────────


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native pointer value out of a byte slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _c_ptr_to_py_bytes(ptr: UInt64, n: Int, as_text: Bool) raises -> PythonObject:
    """Copy *n* bytes from a C pointer into a Python ``str``/``bytes``."""
    if ptr == 0 or n == 0:
        return Python.evaluate("lambda: ''" if as_text else "lambda: b''")()
    var ba = Python.evaluate("lambda: bytearray()")()
    var _ab = Python.evaluate("lambda ba, b: ba.append(b)")
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(n):
        _ = _ab(ba, PythonObject(Int(p.unsafe_offset(i).unsafe_load())))
    if as_text:
        return Python.evaluate("lambda ba: bytes(ba).decode('utf-8', 'replace')")(ba)
    return Python.evaluate("lambda ba: bytes(ba)")(ba)


def _db_errmsg(db: UInt64) raises -> String:
    """sqlite3_errmsg(db) as a String."""
    var ptr = external_call["sqlite3_errmsg", UInt64](db)
    if ptr == 0:
        return String("unknown error")
    var n = Int(external_call["strlen", c_int](ptr))
    var obj = _c_ptr_to_py_bytes(ptr, n, True)
    return String(obj)


def _check_rc(rc: c_int, db: UInt64, ctx: String) raises:
    if Int(rc) != Int(_OK):
        raise Error("sqlite_ffi: " + ctx + " failed (rc=" + String(Int(rc)) + "): " + _db_errmsg(db))


def _py_bytes_to_list(pv: PythonObject) raises -> List[UInt8]:
    """Copy a Python ``bytes`` into a ``List[UInt8]`` (for blob binds)."""
    var n = Int(py=Python.evaluate("lambda b: len(b)")(pv))
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var _get = Python.evaluate("lambda b, i: b[i]")
    for i in range(n):
        out[i] = UInt8(Int(py=_get(pv, PythonObject(i))))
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
    import struct, ctypes
    kinds = bytearray()
    ints = bytearray()
    floats = bytearray()
    tbuf = bytearray()
    obuf = bytearray()
    for row in seq:
        for v in row:
            if isinstance(v, int):
                kinds.append(1)
                ints += struct.pack('<q', v)
            elif isinstance(v, float):
                kinds.append(2)
                floats += struct.pack('<d', v)
            elif isinstance(v, str):
                kinds.append(3)
                b = v.encode('utf-8')
                obuf += struct.pack('<q', len(tbuf))
                obuf += struct.pack('<q', len(b))
                tbuf += b
            elif v is None:
                kinds.append(5)
            else:
                kinds.append(4)
                obuf += struct.pack('<q', len(tbuf))
                obuf += struct.pack('<q', len(v))
                tbuf += v
    kb = ctypes.create_string_buffer(bytes(kinds), max(len(kinds), 1))
    ib = ctypes.create_string_buffer(bytes(ints), max(len(ints), 1))
    fb = ctypes.create_string_buffer(bytes(floats), max(len(floats), 1))
    tb = ctypes.create_string_buffer(bytes(tbuf), max(len(tbuf), 1))
    ob = ctypes.create_string_buffer(bytes(obuf), max(len(obuf), 1))
    return kb, ib, fb, tb, ob, len(seq), ncols
"""
    _ = _exec(PythonObject(src), ns)
    return Python.evaluate("lambda d, k: d[k]")(ns, PythonObject("_nova_pack_seq"))


def _bind_params(stmt: UInt64, params: PythonObject) raises:
    """Bind a Python sequence of parameters onto a prepared statement."""
    var n = Int(py=Python.evaluate("lambda p: len(p)")(params))
    for i in range(n):
        var pv = Python.evaluate("lambda p, i: p[i]")(params, PythonObject(i))
        var kind = Int(py=Python.evaluate(
            "lambda v: 1 if isinstance(v, int) else "
            "2 if isinstance(v, float) else "
            "3 if isinstance(v, str) else "
            "4 if isinstance(v, bytes) else 5"
        )(pv))
        var idx = c_int(i + 1)
        if kind == 1:
            var iv = Int64(Int(py=Python.evaluate("lambda v: int(v)")(pv)))
            var rc = external_call["sqlite3_bind_int64", c_int](stmt, idx, iv)
            _check_rc(rc, UInt64(0), "bind int64")
        elif kind == 2:
            var fv = Float64(py=Python.evaluate("lambda v: float(v)")(pv))
            var rc = external_call["sqlite3_bind_double", c_int](stmt, idx, fv)
            _check_rc(rc, UInt64(0), "bind double")
        elif kind == 3:
            var sv = String(Python.evaluate("lambda v: str(v)")(pv))
            var rc = external_call["sqlite3_bind_text", c_int](
                stmt, idx, sv.as_c_string_slice(), c_int(sv.byte_length()),
                Int64(-1),
            )
            _check_rc(rc, UInt64(0), "bind text")
        elif kind == 4:
            var buf = _py_bytes_to_list(pv)
            var rc = external_call["sqlite3_bind_blob", c_int](
                stmt, idx, buf.unsafe_ptr().unsafe_bitcast[NoneType](),
                c_int(len(buf)), Int64(-1),
            )
            _check_rc(rc, UInt64(0), "bind blob")
        else:
            var rc = external_call["sqlite3_bind_null", c_int](stmt, idx)
            _check_rc(rc, UInt64(0), "bind null")


def _read_row(stmt: UInt64) raises -> PythonObject:
    """Convert the current row of *stmt* into a Python tuple."""
    var ncol = Int(external_call["sqlite3_column_count", c_int](stmt))
    var row = Python.evaluate("lambda: []")()
    var _append = Python.evaluate("lambda l, x: l.append(x)")
    for c in range(ncol):
        var ci = c_int(c)
        var ctype = Int(external_call["sqlite3_column_type", c_int](stmt, ci))
        if ctype == Int(_C_INTEGER):
            var iv = Int64(external_call["sqlite3_column_int64", Int64](stmt, ci))
            _ = _append(row, PythonObject(Int(iv)))
        elif ctype == Int(_C_FLOAT):
            var fv = Float64(external_call["sqlite3_column_double", Float64](stmt, ci))
            _ = _append(row, PythonObject(fv))
        elif ctype == Int(_C_TEXT):
            var ptr = external_call["sqlite3_column_text", UInt64](stmt, ci)
            var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
            _ = _append(row, _c_ptr_to_py_bytes(ptr, nb, True))
        elif ctype == Int(_C_BLOB):
            var ptr = external_call["sqlite3_column_blob", UInt64](stmt, ci)
            var nb = Int(external_call["sqlite3_column_bytes", c_int](stmt, ci))
            _ = _append(row, _c_ptr_to_py_bytes(ptr, nb, False))
        else:
            _ = _append(row, Python.evaluate("lambda: None")())
    return Python.evaluate("lambda l: tuple(l)")(row)


# ── Driver ───────────────────────────────────────────────────────────────


struct SQLiteFFIDriver(DatabaseDriver):
    """DatabaseDriver implementation over raw libsqlite3 FFI.

    The driver keeps a raw ``sqlite3*`` handle and prepares/steps every
    statement in Mojo.  ``execute``/``executemany`` return a small Python
    cursor object exposing ``rowcount`` / ``lastrowid`` (the surface the
    rest of the ORM relies on); ``fetch_all`` / ``fetch_one`` return
    list-of-tuples / single tuple, both as ``PythonObject``.
    """

    var _db: UInt64
    var _changes: Int
    var _lastrowid: Int
    var _cursor_cls: PythonObject
    var _pack_fn: PythonObject

    def __init__(
        out self,
        db: UInt64,
        cursor_cls: PythonObject,
        pack_fn: PythonObject,
    ):
        self._db = db
        self._changes = 0
        self._lastrowid = 0
        self._cursor_cls = cursor_cls
        self._pack_fn = pack_fn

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
        var drv = SQLiteFFIDriver(db, _make_cursor_class(), _make_pack_fn())
        _ = drv._exec_raw("PRAGMA journal_mode=WAL")
        _ = drv._exec_raw("PRAGMA foreign_keys=ON")
        return drv^

    def close(mut self):
        """Release the raw ``sqlite3`` handle.

        Covenant: idempotent (the sentinel ``0`` marks an already-closed
        driver) and never raises (a failed ``sqlite3_close`` is
        swallowed).  Ownership: the handle is an exclusive FFI resource
        (raw ``UInt64``).
        """
        if self._db != 0:
            try:
                var rc = external_call["sqlite3_close", c_int](self._db)
                _check_rc(rc, self._db, "close")
            except:
                pass
            self._db = 0

    # ── Internals ────────────────────────────────────────────────

    def _exec_raw(mut self, sql: String) raises -> c_int:
        """Run a bare statement (no params, no rows)."""
        var sql_str: String = sql
        var rc = external_call["sqlite3_exec", c_int](
            self._db, sql_str.as_c_string_slice(),
            UInt64(0), UInt64(0), UInt64(0),
        )
        _check_rc(rc, self._db, sql)
        return rc

    def _prepare(mut self, sql: String) raises -> UInt64:
        """Compile *sql* and return the ``sqlite3_stmt*`` handle."""
        var stmt_slot = stack_allocation[8, UInt8]()
        for i in range(8):
            stmt_slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))
        var sql_str: String = sql
        var rc = external_call["sqlite3_prepare_v2", c_int](
            self._db, sql_str.as_c_string_slice(), c_int(-1),
            stmt_slot.unsafe_bitcast[NoneType](), UInt64(0),
        )
        if Int(rc) != Int(_OK):
            raise Error("sqlite_ffi: prepare failed: " + _db_errmsg(self._db))
        return _read_u64_slot(stmt_slot)

    def _sync_meta(mut self):
        self._changes = Int(external_call["sqlite3_changes", c_int](self._db))
        self._lastrowid = Int(
            external_call["sqlite3_last_insert_rowid", Int64](self._db)
        )

    def _new_cursor(mut self) raises -> PythonObject:
        var cur = Python.evaluate("lambda c: c()")(self._cursor_cls)
        _ = Python.evaluate("lambda c, v: setattr(c, 'rowcount', v)")(
            cur, PythonObject(self._changes),
        )
        _ = Python.evaluate("lambda c, v: setattr(c, 'lastrowid', v)")(
            cur, PythonObject(self._lastrowid),
        )
        return cur

    # ── DatabaseDriver implementation ────────────────────────────

    def execute(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var stmt = self._prepare(sql)
        try:
            _bind_params(stmt, params)
            while True:
                var rc = Int(external_call["sqlite3_step", c_int](stmt))
                if rc == Int(_DONE):
                    break
                elif rc == Int(_ROW):
                    continue  # drain rows (PEP-249 execute semantics)
                else:
                    _check_rc(c_int(rc), self._db, "step")
            self._sync_meta()
        finally:
            _ = external_call["sqlite3_finalize", c_int](stmt)
        return self._new_cursor()

    def executemany(
        mut self, sql: String, seq_of_params: PythonObject
    ) raises -> PythonObject:
        """Batched insert with a single prepare and a pure-FFI bind loop.

        The whole parameter sequence is packed once into flat C buffers
        on the Python side; the per-row bind/step cycle then runs
        entirely in Mojo without crossing the Python boundary.
        """
        var stmt = self._prepare(sql)
        var ncols = Int(
            external_call["sqlite3_bind_parameter_count", c_int](stmt)
        )
        var packed = self._pack_fn(seq_of_params, PythonObject(ncols))
        var _get = Python.evaluate("lambda t, i: t[i]")
        var _addr = Python.evaluate(
            "lambda b: __import__('ctypes').addressof(b)"
        )

        var kbuf = _get(packed, PythonObject(0))
        var ibuf = _get(packed, PythonObject(1))
        var fbuf = _get(packed, PythonObject(2))
        var tbuf = _get(packed, PythonObject(3))
        var obuf = _get(packed, PythonObject(4))
        var nrows = Int(py=Python.evaluate("lambda t: t[5]")(packed))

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
                        _check_rc(rc, self._db, "bind int64")
                    elif k == 2:
                        var fv = floats_ptr.unsafe_offset(f_pos).unsafe_load()
                        f_pos += 1
                        var rc = external_call["sqlite3_bind_double", c_int](
                            stmt, cidx, fv
                        )
                        _check_rc(rc, self._db, "bind double")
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
                            _check_rc(rc, self._db, "bind text")
                        else:
                            var rc = external_call[
                                "sqlite3_bind_blob", c_int
                            ](stmt, cidx, data.unsafe_bitcast[NoneType](),
                              c_int(Int(ln)), Int64(-1))
                            _check_rc(rc, self._db, "bind blob")
                    else:
                        var rc = external_call["sqlite3_bind_null", c_int](
                            stmt, cidx
                        )
                        _check_rc(rc, self._db, "bind null")
                while True:
                    var rc = Int(external_call["sqlite3_step", c_int](stmt))
                    if rc == Int(_DONE):
                        break
                    elif rc == Int(_ROW):
                        continue
                    else:
                        _check_rc(c_int(rc), self._db, "step-many")
                # sqlite3_changes only reports the *last* statement, so
                # accumulate the per-row count ourselves.
                total += Int(external_call["sqlite3_changes", c_int](self._db))
                _ = external_call["sqlite3_reset", c_int](stmt)
            self._changes = total
            self._lastrowid = Int(
                external_call["sqlite3_last_insert_rowid", Int64](self._db)
            )
        finally:
            _ = external_call["sqlite3_finalize", c_int](stmt)
        return self._new_cursor()

    def fetch_all(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var stmt = self._prepare(sql)
        var rows = Python.evaluate("lambda: []")()
        var _append = Python.evaluate("lambda l, x: l.append(x)")
        try:
            _bind_params(stmt, params)
            while True:
                var rc = Int(external_call["sqlite3_step", c_int](stmt))
                if rc == Int(_ROW):
                    _ = _append(rows, _read_row(stmt))
                elif rc == Int(_DONE):
                    break
                else:
                    _check_rc(c_int(rc), self._db, "fetch step")
        finally:
            _ = external_call["sqlite3_finalize", c_int](stmt)
        return rows

    def fetch_one(
        mut self, sql: String, params: PythonObject
    ) raises -> PythonObject:
        var stmt = self._prepare(sql)
        var result: PythonObject = Python.evaluate("lambda: None")()
        try:
            _bind_params(stmt, params)
            var rc = Int(external_call["sqlite3_step", c_int](stmt))
            if rc == Int(_ROW):
                result = _read_row(stmt)
            elif rc != Int(_DONE):
                _check_rc(c_int(rc), self._db, "fetch one")
        finally:
            _ = external_call["sqlite3_finalize", c_int](stmt)
        return result

    def begin(mut self) raises:
        _ = self._exec_raw("BEGIN")

    def commit(mut self) raises:
        _ = self._exec_raw("COMMIT")

    def rollback(mut self) raises:
        _ = self._exec_raw("ROLLBACK")

    def last_row_id(mut self) raises -> Int:
        return self._lastrowid

    def row_count(mut self) raises -> Int:
        return self._changes
