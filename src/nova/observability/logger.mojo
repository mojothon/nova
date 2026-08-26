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
from std.python import Python, PythonObject
from std.sys import stderr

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
    var sys_mod = Python.import_module("sys")
    var fields_val = Python.dict()
    if fields:
        fields_val = fields.value().copy()
    # Build the NDJSON line once (no trailing newline), then fan it out.
    # The timestamp and record skeleton are assembled natively (native
    # wall clock + native JSON escaping) — Python remains only for the
    # size-rotating file sink below.
    var line = _build_ndjson_line(level, msg, fields_val)

    # 1) stderr — native ``std.sys.stderr``, no Python hop.
    var err = stderr
    err.write(line + "\n")

    # 2) File sink, when configured (size-rotating).
    var logger = Python.evaluate("lambda s: getattr(s, '_nova_log_file_logger', None)")(sys_mod)
    if not _is_py_none(logger):
        var lvl_num = _level_to_py_num(level)
        _ = Python.evaluate("lambda L, n, ln: L.log(n, ln)")(
            logger, Python.int(lvl_num), PythonObject(line)
        )


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None``."""
    var _is_none = Python.evaluate("lambda o: int(o is None)")
    return Int(py=Python.int(_is_none(obj))) != 0


def _level_to_py_num(level: String) -> Int:
    """Map a Nova level to the Python ``logging`` numeric level."""
    if level == "debug":
        return 10
    if level == "info":
        return 20
    if level == "warn":
        return 30
    if level == "error":
        return 40
    return 20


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
    var out = String(capacity=s.byte_length() + 8)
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


def _field_value_json(v: PythonObject) raises -> String:
    """Render one structured-field value as JSON.

    Scalars (str/int/float/bool/None) are formatted natively; nested
    lists/dicts — rare in log records — fall back to Python
    ``json.dumps(ensure_ascii=False)``.
    """
    var t = String(Python.evaluate("lambda v: type(v).__name__")(v))
    if t == "str":
        return _json_str(String(v))
    if t == "int":
        return String(Int(py=Python.int(v)))
    if t == "bool":
        var b = Int(py=Python.int(Python.evaluate("lambda v: int(v)")(v)))
        if b != 0:
            return "true"
        return "false"
    if t == "float":
        return String(Float64(py=Python.float(v)))
    if t == "NoneType":
        return "null"
    return String(
        Python.evaluate("lambda v: __import__('json').dumps(v, ensure_ascii=False)")(v)
    )


def _build_ndjson_line(level: String, msg: String, fields_val: PythonObject) raises -> String:
    """Build one NDJSON record natively.

    The layout matches Python's ``json.dumps({...}, ensure_ascii=False)``
    with default separators (``, `` / ``: ``) and the ``+00:00`` UTC
    suffix Python's ``isoformat(timespec='milliseconds')`` emits:

    ``{"ts": "<iso>", "level": "<lvl>", "msg": "<msg>"[, "<k>": <v>...]}``

    Key order is fixed: ``ts``, ``level``, ``msg``, then the caller's
    fields in insertion order.
    """
    var out = String(capacity=msg.byte_length() + 64)
    var ts = iso8601_utc_ms(wall_clock_ns())
    if ts.endswith("Z"):
        ts = String(ts[byte=0:ts.byte_length() - 1]) + "+00:00"
    out += '{"ts": "' + ts + '", "level": ' + _json_str(level) + ', "msg": ' + _json_str(msg)
    var keys = Python.evaluate("lambda d: list(d.keys())")(fields_val)
    var nk = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(keys)))
    for i in range(nk):
        var k = String(Python.evaluate("lambda l, i: l[i]")(keys, Python.int(i)))
        var v = Python.evaluate("lambda d, k: d[k]")(fields_val, PythonObject(k))
        out += ", " + _json_str(k) + ": " + _field_value_json(v)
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

    Useful for passing structured fields without **kwargs::

        var fs = fields_of(Python.evaluate("lambda: [('status', 200), ('ms', 12)]")())
    """
    var result = Python.dict()
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(kv_pairs)))
    for i in range(n):
        var pair = Python.evaluate("lambda l, i: l[i]")(kv_pairs, Python.int(i))
        var k = String(Python.evaluate("lambda p: p[0]")(pair))
        var v = Python.evaluate("lambda p: p[1]")(pair)
        _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
            result, PythonObject(k), v
        )
    return result


def fields_of_str(key: String, value: String) raises -> PythonObject:
    """Build a single-field dict from two strings."""
    var result = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        result, PythonObject(key), PythonObject(value)
    )
    return result


def fields_of_str_str(key1: String, val1: String, key2: String, val2: String) raises -> PythonObject:
    """Build a two-field dict from string pairs."""
    var result = Python.dict()
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        result, PythonObject(key1), PythonObject(val1)
    )
    _ = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")(
        result, PythonObject(key2), PythonObject(val2)
    )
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
# File sink — size-rotating NDJSON log file (Python stdlib, zero deps)
# ══════════════════════════════════════════════════════════════════════════════


def log_configure_file(
    path: String,
    max_bytes: Int = 10 * 1024 * 1024,
    backup_count: Int = 5,
) raises:
    """Route structured logs to a size-rotating file in addition to stderr.

    Uses Python's stdlib ``logging.handlers.RotatingFileHandler`` — no
    third-party dependency.  When the current file exceeds *max_bytes* it is
    rotated to ``<path>.1``, then ``<path>.2`` … up to *backup_count*
    retained backups; the newest backups carry the highest suffix.

    Calling again with a different *path* replaces the previous sink
    (the old handler is closed).  ``log_json`` / ``log_info`` … fan out to
    both stderr and the file.

    Args:
        path: Absolute or relative path of the log file.
        max_bytes: Rotate once the file exceeds this size.
        backup_count: Number of rotated ``<path>.N`` files to retain.
    """
    var logging_mod = Python.import_module("logging")
    var handlers_mod = Python.import_module("logging.handlers")
    var sys_mod = Python.import_module("sys")

    # Close any previously configured file sink first.
    log_close_file()

    # Configure: logger = logging.getLogger("nova.file"); attach the rotating
    # handler with a pass-through formatter so the NDJSON line is written
    # verbatim.  Single eval-able expressions; every dependency passed in.
    var logger = Python.evaluate("lambda lg: lg.getLogger('nova.file')")(logging_mod)
    # Accept everything at the Python level (Nova's level filter already ran);
    # propagate=False keeps records from leaking to the root logger.
    Python.evaluate(
        "lambda L: (L.setLevel(__import__('logging').DEBUG), setattr(L, 'propagate', False))"
    )(logger)

    var handler = Python.evaluate(
        "lambda rh, p, mb, bc: rh.RotatingFileHandler("
        "p, maxBytes=mb, backupCount=bc, encoding='utf-8')"
    )(handlers_mod, PythonObject(path), Python.int(max_bytes), Python.int(backup_count))
    # Formatter that emits the raw message — we already serialized NDJSON.
    Python.evaluate(
        "lambda lg, h: h.setFormatter(lg.Formatter('%(message)s'))"
    )(logging_mod, handler)
    _ = Python.evaluate("lambda L, h: L.addHandler(h)")(logger, handler)

    # Publish the active sink so log_json fans out to it.
    Python.evaluate(
        "lambda s, L, h: (setattr(s, '_nova_log_file_logger', L), setattr(s, '_nova_log_file_handler', h))"
    )(sys_mod, logger, handler)


def log_close_file() raises:
    """Close and detach the file sink (idempotent).

    Flushes and closes the current ``RotatingFileHandler`` and removes the
    ``nova.file`` logger from ``logging`` so future records go to stderr only.
    Safe to call when no sink is configured.
    """
    var logging_mod = Python.import_module("logging")
    var sys_mod = Python.import_module("sys")
    var logger = Python.evaluate("lambda s: getattr(s, '_nova_log_file_logger', None)")(sys_mod)
    if _is_py_none(logger):
        return
    # Close the handler and remove it from the logger.
    var handler = Python.evaluate("lambda s: getattr(s, '_nova_log_file_handler', None)")(sys_mod)
    if not _is_py_none(handler):
        _ = Python.evaluate("lambda L, h: L.removeHandler(h)")(logger, handler)
        Python.evaluate("lambda h: h.close()")(handler)
    Python.evaluate("lambda s: setattr(s, '_nova_log_file_logger', None)")(sys_mod)
    Python.evaluate("lambda s: setattr(s, '_nova_log_file_handler', None)")(sys_mod)
