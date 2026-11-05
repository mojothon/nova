"""Structured JSON logging for Nova.

Outputs newline-delimited JSON (NDJSON) records to stderr, ready for
ingestion by ELK/Loki/any JSON-log collector.  Every record carries
``ts`` (RFC-3339 UTC), ``level``, ``msg`` plus any structured fields.

Usage::

    from nova.observability.logger import (
        log_json, log_info, log_warn, log_error, log_debug,
        LoggerConfig,
    )

    log_info("user registered", Python.dict() | ...)
    # or with fields:
    log_info("request completed", _fields("status=200 method=GET"))

Mojo 1.0b2 has no **kwargs, so fields are passed as a Python dict.
The ``_fields`` helper below builds one from key/value strings.
"""

from std.collections import Optional
from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject
from std.sys import stderr

from nova.core import fsio
from nova.core.clock import iso8601_utc_ms, wall_clock_ns


# ══════════════════════════════════════════════════════════════════════════════
# Python-backed helpers
# ══════════════════════════════════════════════════════════════════════════════


def log_json(
    level: String,
    msg: String,
    fields: Optional[PythonObject] = None,
) raises:
    """Write a structured log record to stderr (and a configured file sink).

    Args:
        level: ``"debug"`` / ``"info"`` / ``"warn"`` / ``"error"``.
        msg: Human-readable message.
        fields: Optional Python dict of structured key/value pairs.

    When :func:`log_configure_file` has been called, the same NDJSON line is
    also written to the size-rotating log file, so local runs and container
    deployments can keep both console and file output in sync.
    """
    # Build the NDJSON line once (no trailing newline), then fan it out.
    # The timestamp and record skeleton are assembled natively (native
    # wall clock + native JSON escaping).  With no fields the record never
    # touches Python; the file sink below is the only Python left, and it
    # costs one ``getattr`` — no ``logging`` machinery, no formatter, no
    # record objects.
    var line = _build_ndjson_line(level, msg, fields)

    # 1) stderr — native ``std.sys.stderr``, no Python hop.
    var err = stderr
    err.write(line + "\n")

    # 2) File sink, when configured (size-rotating, native).
    # The sink lives in a heap cell whose address rides on ``sys``; that
    # hop is the only Python left in the file path, and it costs one
    # ``getattr`` — no ``logging`` machinery, no formatter, no record
    # objects.
    var sink_addr = _sink_addr()
    if sink_addr != 0:
        var sink = Pointer[RotatingFileSink, MutUntrackedOrigin](
            unsafe_from_address=sink_addr
        )
        sink[unsafe_offset=0].write(line)


def _hex4(v: Int) -> String:
    """Two-digit lowercase hex of byte *v* (for ``\\uXXXX`` escapes)."""
    var h = "0123456789abcdef"
    return String(h[byte=v >> 4]) + String(h[byte=v & 0xF])


def _json_str(s: String) -> String:
    """JSON-encode *s* as a double-quoted string (``ensure_ascii=False``).

    Multibyte UTF-8 runs are copied verbatim as byte ranges — never via
    ``chr(byte)`` (that re-encodes a UTF-8 byte as a code point and
    double-encodes the text, the exact bug fixed repo-wide in 2026-08).
    """
    var out = String(capacity_bytes=s.byte_length() + 8)
    out += '"'
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var run_start = 0
    for i in range(n):
        var b = Int(p[unsafe_offset=i])
        var esc = ""
        var is_esc = True
        if b == 34:  # "
            esc = '\\"'
        elif b == 92:  # backslash
            esc = "\\\\"
        elif b == 10:
            esc = "\\n"
        elif b == 13:
            esc = "\\r"
        elif b == 9:
            esc = "\\t"
        elif b == 8:
            esc = "\\b"
        elif b == 12:
            esc = "\\f"
        elif b < 0x20:
            esc = "\\u00" + _hex4(b)
        else:
            is_esc = False
        if is_esc:
            if i > run_start:
                out += s[byte=run_start:i]
            out += esc
            run_start = i + 1
    if run_start < n:
        out += s[byte=run_start:n]
    out += '"'
    return out^


# ══════════════════════════════════════════════════════════════════════════════
# Raw CPython C-API helpers
#
# ``Python.evaluate`` recompiles its source string on every call: ~12–19 µs
# apiece measured on this machine (2026-09-21).  Three or four of them per
# record is what made one ``log_info`` cost ~65 µs with no fields and ~117 µs
# with one — measured end to end, before it wrote a single byte.  Every
# helper below reaches libpython through ``external_call`` instead: no
# source, no parse, no compile.  ``orm/sqlite_ffi`` already uses the same
# technique for its row path.
# ══════════════════════════════════════════════════════════════════════════════


def _zero_slot(slot: Pointer[UInt8, MutUntrackedOrigin]):
    """Zero an 8-byte out-parameter slot in place.

    Slots are stack-allocated *in the caller's frame* and handed down — a
    helper must never return one, since its frame is gone by then.
    """
    for i in range(8):
        slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native pointer back out of a C out-parameter slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _py_err_pending() -> Bool:
    """True when a CPython exception is currently set."""
    return external_call["PyErr_Occurred", UInt64]() != 0


def _py_err_clear():
    """Drop any pending CPython exception (before/after a probing call)."""
    _ = external_call["PyErr_Clear", NoneType]()


def _py_utf8_to_string(ptr: UInt64, n: Int) raises -> String:
    """Copy *n* UTF-8 bytes at *ptr* into a ``String``.

    The byte range is copied verbatim — never ``chr(byte)`` — so multibyte
    runs are not re-encoded (the rule ``_json_str`` already follows).
    """
    if ptr == 0 or n <= 0:
        return String("")
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    return String(unsafe_from_utf8=Span[UInt8](unsafe_ptr=p, length=n))


def _py_str_text(obj: UInt64) raises -> String:
    """UTF-8 text of a ``str`` object, via ``PyUnicode_AsUTF8AndSize``."""
    var size = stack_allocation[8, UInt8]()
    _zero_slot(size)
    var ptr = external_call["PyUnicode_AsUTF8AndSize", UInt64](
        obj, size.unsafe_bitcast[NoneType]()
    )
    var n = Int(_read_u64_slot(size))
    return _py_utf8_to_string(ptr, n)


def _py_json_dumps(obj: UInt64) raises -> String:
    """``json.dumps(obj, ensure_ascii=False)`` through the C API.

    Cold path: only nested lists/dicts reach it.  A handful of C-API calls
    replaces one ``Python.evaluate`` source compile, and ``ensure_ascii``
    stays ``False`` so nested text never re-encodes into ``\\uXXXX``.
    """
    var mod_name: String = "json"
    var json_mod = external_call["PyImport_ImportModule", UInt64](
        mod_name.as_c_string_span()
    )
    if json_mod == 0:
        raise Error("logger: cannot import json for a nested log field")
    var attr: String = "dumps"
    var dumps = external_call["PyObject_GetAttrString", UInt64](
        json_mod, attr.as_c_string_span()
    )
    if dumps == 0:
        _ = external_call["Py_DecRef", NoneType](json_mod)
        raise Error("logger: json.dumps is unavailable")
    var args = external_call["PyTuple_New", UInt64](1)
    _ = external_call["Py_IncRef", NoneType](obj)
    _ = external_call["PyTuple_SetItem", c_int](args, 0, obj)
    var kw = Python.dict()
    var flag = external_call["PyBool_FromLong", UInt64](0)
    var kw_name: String = "ensure_ascii"
    _ = external_call["PyDict_SetItemString", c_int](
        kw, kw_name.as_c_string_span(), flag
    )
    _ = external_call["Py_DecRef", NoneType](flag)  # kw owns it now
    var out = external_call["PyObject_Call", UInt64](dumps, args, kw)
    _ = external_call["Py_DecRef", NoneType](args)
    _ = external_call["Py_DecRef", NoneType](dumps)
    _ = external_call["Py_DecRef", NoneType](json_mod)
    if out == 0:
        raise Error("logger: json.dumps failed on a nested log field")
    var text = _py_str_text(out)
    _ = external_call["Py_DecRef", NoneType](out)
    return text^


def _field_value_json(obj: UInt64) raises -> String:
    """Render one structured-field value as JSON.

    Type discrimination goes through the CPython C API.  ``PyLong_Check``
    and friends are *macros* in CPython, not exported symbols, so the
    classification probes the conversion functions instead: clear any
    pending error, call ``PyLong_AsLongLong`` / ``PyFloat_AsDouble`` /
    ``PyUnicode_AsUTF8AndSize``, and see whether one stuck.  Each probe is
    a single C call — no ``type(v).__name__`` source compile per field.

    ``bool`` is settled first with ``Py_IsTrue`` / ``Py_IsFalse`` because
    it subclasses ``int``.  Nested lists/dicts — rare in log records —
    fall back to :func:`_py_json_dumps`.
    """
    if Int(external_call["Py_IsNone", c_int](obj)) != 0:
        return String("null")
    if Int(external_call["Py_IsTrue", c_int](obj)) != 0:
        return String("true")
    if Int(external_call["Py_IsFalse", c_int](obj)) != 0:
        return String("false")

    _py_err_clear()
    var iv = external_call["PyLong_AsLongLong", Int](obj)
    if not _py_err_pending():
        return String(iv)

    _py_err_clear()
    var fv = external_call["PyFloat_AsDouble", Float64](obj)
    if not _py_err_pending():
        return String(fv)

    _py_err_clear()
    var text = _py_str_text(obj)
    if not _py_err_pending():
        return _json_str(text)

    _py_err_clear()
    return _py_json_dumps(obj)


def _build_ndjson_line(
    level: String,
    msg: String,
    fields: Optional[PythonObject],
) raises -> String:
    """Build one NDJSON record natively.

    The layout matches Python's ``json.dumps({...}, ensure_ascii=False)``
    with default separators (``, `` / ``: ``) and the ``+00:00`` UTC
    suffix Python's ``isoformat(timespec='milliseconds')`` emits:

    ``{"ts": "<iso>", "level": "<lvl>", "msg": "<msg>"[, "<k>": <v>...]}``

    Key order is fixed: ``ts``, ``level``, ``msg``, then the caller's
    fields in insertion order.

    With no fields the record never touches Python at all.  With fields,
    ``PyDict_Next`` walks the dict in place: no ``list(d.keys())``
    allocation, no ``len()``, no per-key ``d[k]`` lookup.
    """
    var out = String(capacity_bytes=msg.byte_length() + 64)
    var ts = iso8601_utc_ms(wall_clock_ns())
    if ts.endswith("Z"):
        ts = String(ts[byte=0:ts.byte_length() - 1]) + "+00:00"
    out += '{"ts": "' + ts + '", "level": ' + _json_str(level) + ', "msg": ' + _json_str(msg)
    if fields:
        var d = fields.value()
        var pos = stack_allocation[8, UInt8]()
        var key = stack_allocation[8, UInt8]()
        var val = stack_allocation[8, UInt8]()
        _zero_slot(pos)
        _zero_slot(key)
        _zero_slot(val)
        while Int(
            external_call["PyDict_Next", c_int](
                d,
                pos.unsafe_bitcast[NoneType](),
                key.unsafe_bitcast[NoneType](),
                val.unsafe_bitcast[NoneType](),
            )
        ) != 0:
            # ``PyObject_Str`` keeps non-str keys working the way
            # ``String(key)`` used to; it returns the same object for a
            # plain ``str``, so this costs one incref in the common case.
            var kstr = external_call["PyObject_Str", UInt64](_read_u64_slot(key))
            if kstr != 0:
                out += (
                    ", " + _json_str(_py_str_text(kstr)) + ": "
                    + _field_value_json(_read_u64_slot(val))
                )
                _ = external_call["Py_DecRef", NoneType](kstr)
    out += "}"
    return out^


def log_debug(msg: String, fields: Optional[PythonObject] = None) raises:
    log_json("debug", msg, fields)


def log_info(msg: String, fields: Optional[PythonObject] = None) raises:
    log_json("info", msg, fields)


def log_warn(msg: String, fields: Optional[PythonObject] = None) raises:
    log_json("warn", msg, fields)


def log_error(msg: String, fields: Optional[PythonObject] = None) raises:
    log_json("error", msg, fields)


# ══════════════════════════════════════════════════════════════════════════════
# Field helpers
# ══════════════════════════════════════════════════════════════════════════════


def fields_of(kv_pairs: PythonObject) raises -> PythonObject:
    """Build a Python dict from a Python list of ``(key, value)`` tuples.

    Useful for passing structured fields without **kwargs: *kv_pairs* is a
    Python list of ``(key, value)`` tuples, built by the caller — there is
    no reason to compile a snippet to produce one::

        var fs = fields_of(kv_pairs)
    """
    var result = Python.dict()
    # ``PyList_Size`` returns ``Py_ssize_t`` — 64-bit here, *not* ``c_int``.
    # Declaring it narrow happened to read the right low 32 bits, so it was
    # harmless in practice, but a wrong signature is contagious: Mojo files
    # ``external_call`` by symbol name *and* signature, so one bad
    # declaration blocks every correct one the rest of the tree tries to
    # make (same class of problem as the ``mmap`` conflict).
    var n = Int(external_call["PyList_Size", Int64](kv_pairs))
    for i in range(n):
        var pair = external_call["PyList_GetItem", UInt64](kv_pairs, Int64(i))
        if pair == 0:
            continue
        var raw_key = external_call["PyTuple_GetItem", UInt64](pair, Int64(0))
        var v = external_call["PyTuple_GetItem", UInt64](pair, Int64(1))
        if raw_key == 0 or v == 0:
            continue
        # Keys used to travel through ``String(key)``; ``PyObject_Str``
        # keeps that ``str(key)`` behaviour without compiling a lambda.
        var k = external_call["PyObject_Str", UInt64](raw_key)
        if k == 0:
            continue
        _ = external_call["PyDict_SetItem", c_int](result, k, v)
        _ = external_call["Py_DecRef", NoneType](k)
    return result


def fields_of_str(key: String, value: String) raises -> PythonObject:
    """Build a single-field dict from two strings."""
    var result = Python.dict()
    _ = result.__setitem__(PythonObject(key), value=PythonObject(value))
    return result


def fields_of_str_str(key1: String, val1: String, key2: String, val2: String) raises -> PythonObject:
    """Build a two-field dict from string pairs."""
    var result = Python.dict()
    _ = result.__setitem__(PythonObject(key1), value=PythonObject(val1))
    _ = result.__setitem__(PythonObject(key2), value=PythonObject(val2))
    return result


# ══════════════════════════════════════════════════════════════════════════════
# LoggerConfig — controllable log level + prefix
# ══════════════════════════════════════════════════════════════════════════════


struct LoggerConfig(Movable, Copyable):
    """Runtime-configurable logger.

    Wraps :func:`log_json` with a level filter and an optional prefix.
    ``emit(level, msg)`` drops records below ``min_level``.

    Level ordering: debug(0) < info(1) < warn(2) < error(3).
    """

    var min_level: Int
    var prefix: String

    def __init__(
        out self,
        min_level: Int = 1,
        prefix: String = "",
    ):
        self.min_level = min_level
        self.prefix = prefix

    @staticmethod
    def _level_rank(level: String) -> Int:
        if level == "debug":
            return 0
        if level == "info":
            return 1
        if level == "warn":
            return 2
        if level == "error":
            return 3
        return 1

    def emit(
        mut self,
        level: String,
        msg: String,
        fields: Optional[PythonObject] = None,
    ) raises:
        """Emit a record if *level* >= the configured minimum."""
        var rank = LoggerConfig._level_rank(level)
        if rank < self.min_level:
            return
        var prefixed = self.prefix + msg
        log_json(level, prefixed, fields)


# Level constants (mirror nova.middlewares.logger)
comptime LOG_LEVEL_DEBUG = 0
comptime LOG_LEVEL_INFO = 1
comptime LOG_LEVEL_WARN = 2
comptime LOG_LEVEL_ERROR = 3


# ══════════════════════════════════════════════════════════════════════════════
# File sink — size-rotating NDJSON log file (native libc, no Python logging)
# ══════════════════════════════════════════════════════════════════════════════

comptime _SINK_SLOT = "_nova_log_sink_cell"
"""Name of the ``sys`` attribute holding the sink cell's address.

Mojo 1.0 has no module-level mutable state, so the process-wide sink
lives in a heap cell whose *address* rides on ``sys`` — the same shape
``nova.observability.registry`` uses for the metrics registry.  Only an
integer crosses into Python; the sink itself is pure Mojo, so the
``logging`` module is not involved at all.
"""


struct RotatingFileSink(Movable):
    """Size-rotating append-only file sink over a libc ``FILE*``.

    Mirrors ``logging.handlers.RotatingFileHandler``: records are appended
    to *path*, and once the next record would push the file past
    *max_bytes* the current file becomes ``<path>.1`` (shifting ``.1`` →
    ``.2`` …), keeping at most *backup_count* backups.  ``backup_count=0``
    discards the current file instead of keeping a copy.

    The byte count lives in ``size`` rather than being re-stat'ed per
    record: this sink owns the only writer handle, so the counter cannot
    drift, and rotation stays a pure ``rename``/``remove`` chain.
    """

    var path: String
    """Log file currently being appended to."""

    var max_bytes: Int
    """Rotate before a write that would push the file past this size."""

    var backup_count: Int
    """Number of ``<path>.N`` backups to retain."""

    var fp: UInt64
    """``FILE*`` of the open append handle; ``0`` when closed."""

    var size: Int
    """Bytes written to the current file (reset to 0 on rotation)."""

    def __init__(out self, path: String, max_bytes: Int, backup_count: Int):
        self.path = path
        self.max_bytes = max_bytes
        self.backup_count = backup_count
        self.fp = 0
        self.size = 0

    def open(mut self) raises:
        """Open the log file for appending, adopting any existing size.

        A pre-existing file is appended to and rotated against its real
        size — what a service restarting into its old log file expects.

        Raises:
            Error: If the file cannot be opened.
        """
        var existing = fsio.file_size(self.path)
        if existing > 0:
            self.size = existing
        else:
            self.size = 0
        self.fp = fsio.open_append(self.path)

    def write(mut self, line: String) raises:
        """Append one NDJSON *line* (newline added), rotating first if needed.

        A no-op when the sink is closed, so detaching mid-flight can never
        fail a record that is already being emitted.

        Raises:
            Error: On a short write or a failed rotation.
        """
        if self.fp == 0:
            return
        var payload = line + "\n"
        var n = payload.byte_length()
        if self.size + n > self.max_bytes:
            self._rotate()
        _ = fsio.write_handle(self.fp, payload)
        self.size += n
        fsio.flush_handle(self.fp)

    def _rotate(mut self) raises:
        """Close, shift the backup chain up one slot, reopen an empty file."""
        fsio.close_handle(self.fp)
        self.fp = 0
        if self.backup_count > 0:
            # Oldest backup falls off the end first, then each survivor
            # shifts up: .1 → .2 → … → .backup_count.
            fsio.remove_file(self.path + "." + String(self.backup_count))
            var i = self.backup_count - 1
            while i >= 1:
                var src = self.path + "." + String(i)
                if fsio.file_exists(src):
                    fsio.rename_file(src, self.path + "." + String(i + 1))
                i -= 1
            fsio.rename_file(self.path, self.path + ".1")
        else:
            fsio.remove_file(self.path)
        self.fp = fsio.open_append(self.path)
        self.size = 0

    def close(mut self):
        """Flush and close the handle (idempotent)."""
        if self.fp == 0:
            return
        fsio.close_handle(self.fp)
        self.fp = 0


def _sink_addr() raises -> Int:
    """Address of the active sink cell, or ``0`` when none is configured."""
    var sys = Python.import_module("sys")
    var slot: String = _SINK_SLOT
    if Int(
        external_call["PyObject_HasAttrString", c_int](
            sys, slot.as_c_string_span()
        )
    ) == 0:
        return 0
    var raw = external_call["PyObject_GetAttrString", UInt64](
        sys, slot.as_c_string_span()
    )
    if raw == 0:
        return 0
    if Int(external_call["Py_IsNone", c_int](raw)) != 0:
        _ = external_call["Py_DecRef", NoneType](raw)
        return 0
    var addr = external_call["PyLong_AsLongLong", Int](raw)
    _ = external_call["Py_DecRef", NoneType](raw)
    return addr


def log_configure_file(
    path: String,
    max_bytes: Int = 10 * 1024 * 1024,
    backup_count: Int = 5,
) raises:
    """Route structured logs to a size-rotating file in addition to stderr.

    The sink is Nova's own :class:`RotatingFileSink` — a libc ``FILE*``
    plus a rename chain, no ``logging``/``logging.handlers`` involved.
    When the next record would push the file past *max_bytes* the current
    file becomes ``<path>.1``, then ``<path>.2`` … up to *backup_count*
    retained backups; the newest backups carry the highest suffix.

    Calling again with a different *path* replaces the previous sink
    (the old one is closed).  ``log_json`` / ``log_info`` … fan out to
    both stderr and the file.

    Args:
        path: Absolute or relative path of the log file.
        max_bytes: Rotate once the file would exceed this size.
        backup_count: Number of rotated ``<path>.N`` files to retain.

    Raises:
        Error: If *path* cannot be opened for appending.
    """
    # Close any previously configured file sink first.
    log_close_file()

    var sink = RotatingFileSink(path, max_bytes, backup_count)
    sink.open()

    var cell = unsafe_alloc[RotatingFileSink](1)
    cell.unsafe_write(sink^)
    var sys = Python.import_module("sys")
    var slot: String = _SINK_SLOT
    _ = external_call["PyObject_SetAttrString", c_int](
        sys, slot.as_c_string_span(), Python.int(Int(cell))
    )


def log_close_file() raises:
    """Close and detach the file sink (idempotent).

    Flushes and closes the active :class:`RotatingFileSink` and releases
    its cell, so future records go to stderr only.  Safe to call when no
    sink is configured.
    """
    var addr = _sink_addr()
    if addr == 0:
        return
    var cell = Pointer[RotatingFileSink, MutUntrackedOrigin](
        unsafe_from_address=addr
    )
    var sink = cell.unsafe_take_pointee()
    sink.close()
    cell.unsafe_free()
    var sys = Python.import_module("sys")
    var slot: String = _SINK_SLOT
    _ = external_call["PyObject_SetAttrString", c_int](
        sys, slot.as_c_string_span(), PythonObject()
    )
