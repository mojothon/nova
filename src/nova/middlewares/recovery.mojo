"""RecoveryMiddleware — panic recovery for Nova.

Wraps the downstream pipeline in try/except so any uncaught exception
becomes a structured 500 JSON error response instead of crashing the
server.

Usage::

    var recovery = RecoveryMiddleware()
    app.add_middleware(recovery.install()^)

    # Custom error response builder:
    var recovery = RecoveryMiddleware(_my_500_handler)
    app.add_middleware(recovery.install()^)
"""

from nova.http import Response
from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json, text
from nova.middlewares._config import (
    _next_id, _mw_config_store, _mw_config_get, _py_bool_val, _py_bool_from_obj,
)


# ── RecoveryMiddleware ───────────────────────────────────────────────────────

struct RecoveryMiddleware(Movable, Copyable):
    """Catch unhandled exceptions and return a structured error.

    Fields:
        include_detail: When True, include the exception message in
            the response body (useful for dev; disable in production).
        custom_handler: Optional Python callable ``(status, detail) → str``
            for custom error body formatting. When absent, uses the
            default ``{"error": "Internal Server Error"}`` JSON.
        log_to_stderr: When True, write exception details to stderr.
    """

    var include_detail: Bool
    var log_to_stderr: Bool

    def __init__(out self):
        self.include_detail = False
        self.log_to_stderr = True

    def __init__(
        out self,
        include_detail: Bool,
        log_to_stderr: Bool,
    ):
        self.include_detail = include_detail
        self.log_to_stderr = log_to_stderr

    def install(mut self) raises -> MiddlewareHandler:
        """Store config and return a ``MiddlewareHandler``."""
        var config = Python.dict()
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(config, PythonObject("include_detail"), _py_bool_val(self.include_detail))
        _ = _set(config, PythonObject("log_to_stderr"), _py_bool_val(self.log_to_stderr))

        var key = "recovery_" + String(_next_id())
        _mw_config_store(key, config)

        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_recovery_key = PythonObject(key)

        return MiddlewareHandler(_recovery_fn)


# ── Middleware function ──────────────────────────────────────────────────────

def _recovery_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Catch exceptions and return 500 JSON."""
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_recovery_key)
    )
    var include_detail = _py_bool_from_obj(config["include_detail"])
    var log_to_stderr = _py_bool_from_obj(config["log_to_stderr"])

    var url = req.url
    var method = req.method

    try:
        return pipeline.next(req^)
    except e:
        var err_str = String(e)
        if log_to_stderr:
            _stderr_line(
                "[Recovery] EXCEPTION " + method + " " + url
                + " | " + err_str
            )
        return _error_response(err_str, include_detail)


def _error_response(detail: String, include_detail: Bool) raises -> Response:
    """Build a 500 error response."""
    var msg: String
    if include_detail:
        msg = '{"error":"Internal Server Error","detail":"' + _escape_json(detail) + '"}\n'
    else:
        msg = '{"error":"Internal Server Error"}\n'

    var body = List[UInt8]()
    var src = msg.unsafe_ptr()
    for i in range(msg.byte_length()):
        body.append(src.unsafe_offset(i)[])
    var resp = Response(status=500, body=body^)
    resp.headers.set("Content-Type", "application/json; charset=utf-8")
    resp.headers.set("Content-Length", String(msg.byte_length()))
    return resp^


def _escape_json(s: String) -> String:
    """Minimal JSON string escaping."""
    var out = String(capacity=s.byte_length() * 2)
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        var c = Int(p.unsafe_offset(i)[])
        if c == 34:  # '"'
            out += "\\\""
        elif c == 92:  # backslash
            out += "\\\\"
        elif c == 10:  # newline
            out += "\\n"
        elif c == 13:  # carriage return
            out += "\\r"
        elif c == 9:  # tab
            out += "\\t"
        elif c < 32:
            # _hex4 already emits the "\\u" prefix — do not prepend it
            # again or the escape becomes an invalid "\\u\\uXXXX".
            out += _hex4(c)
        else:
            out += chr(c)
    return out^


def _hex4(v: Int) -> String:
    """Format an int as 4-digit hex string."""
    var hex_chars = "0123456789abcdef"
    var out = String(capacity=6)  # "\\uXXXX"
    out += "\\u"
    for j in range(3, -1, -1):
        var nibble = hex_chars.unsafe_ptr().unsafe_offset((v >> (j * 4)) & 0xF)[]
        out += chr(Int(nibble))
    return out^


def _stderr_line(msg: String) raises:
    """Write to stderr."""
    var sys_mod = Python.import_module("sys")
    try:
        _ = sys_mod._nova_stderr.write(msg + "\n")
        _ = sys_mod._nova_stderr.flush()
    except:
        _ = sys_mod.stderr.write(msg + "\n")
        _ = sys_mod.stderr.flush()
