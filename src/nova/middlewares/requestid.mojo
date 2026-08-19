"""RequestIDMiddleware — X-Request-ID tracking for Nova.

Reads the ``X-Request-Id`` header from the inbound request (or
generates one if absent) and echoes it back on the response. Useful
for distributed tracing when paired with upstream gateways or load
balancers.

Usage::

    var rid = RequestIDMiddleware()
    app.add_middleware(rid.install()^)

    # Custom header name:
    var rid = RequestIDMiddleware(header_name="X-Correlation-Id")
    app.add_middleware(rid.install()^)
"""

from flare.http import Response
from std.python import Python, PythonObject
from std.time import perf_counter_ns

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.middlewares._config import (
    _next_id, _mw_config_store, _mw_config_get, _py_bool_val, _py_bool_from_obj,
)


# ── RequestIDMiddleware ──────────────────────────────────────────────────────

struct RequestIDMiddleware(Movable, Copyable):
    """Inject and echo a request ID for distributed tracing.

    Fields:
        header_name: Name of the request-id header (default
            ``"X-Request-Id"``).
        generate_id: When True and no inbound header is present,
            generate a deterministic id from ``perf_counter_ns``.
        prefix: Prefix for generated IDs (default ``"req-"``).
    """

    var header_name: String
    var generate_id: Bool
    var prefix: String

    def __init__(out self):
        self.header_name = "X-Request-ID"
        self.generate_id = True
        self.prefix = "req-"

    def __init__(
        out self,
        header_name: String,
        generate_id: Bool,
        prefix: String,
    ):
        self.header_name = header_name
        self.generate_id = generate_id
        self.prefix = prefix

    def install(mut self) raises -> MiddlewareHandler:
        """Store config and return a ``MiddlewareHandler``."""
        var config = Python.dict()
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(config, PythonObject("header_name"), PythonObject(self.header_name))
        _ = _set(config, PythonObject("generate_id"), _py_bool_val(self.generate_id))
        _ = _set(config, PythonObject("prefix"), PythonObject(self.prefix))

        var key = "requestid_" + String(_next_id())
        _mw_config_store(key, config)

        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_requestid_key = PythonObject(key)

        return MiddlewareHandler(_requestid_fn)


# ── Middleware function ──────────────────────────────────────────────────────

def _requestid_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Read/generate request ID and echo it on the response."""
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_requestid_key)
    )
    var header_name = String(config["header_name"])
    var generate_id = _py_bool_from_obj(config["generate_id"])
    var prefix = String(config["prefix"])

    # Read inbound header (case-insensitive lookup via lower-case)
    var req_id = req.header(header_name)
    if req_id == "" and generate_id:
        req_id = prefix + _short_id()

    # Store in req.state for downstream handlers
    if req_id != "":
        req.state["request_id"] = req_id

    var resp = pipeline.next(req^)

    # Echo on response
    if req_id != "":
        resp.headers.set(header_name, req_id)

    return resp^


def _short_id() -> String:
    """Generate a short unique-ish id from perf_counter_ns."""
    var ns = perf_counter_ns()
    # Format as hex
    var out = String(capacity=16)
    var hex_chars = "0123456789abcdef"
    for i in range(15, -1, -1):
        var nibble = hex_chars.unsafe_ptr().unsafe_offset(UInt((UInt64(ns) >> UInt64(i * 4)) & 0xF))[]
        out += chr(Int(nibble))
    # Trim leading zeros but keep at least 1 char
    var start = 0
    while start < 15 and out.unsafe_ptr().unsafe_offset(start)[] == 48:
        start += 1
    var result = String(capacity=16 - start)
    for i in range(start, 16):
        result += chr(Int(out.unsafe_ptr().unsafe_offset(i)[]))
    return result^



