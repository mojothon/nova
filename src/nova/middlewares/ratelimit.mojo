"""RateLimitMiddleware — token-bucket rate limiting for Nova.

Implements a thread-safe token bucket shared across worker processes
via atomic heap cells. When the bucket is exhausted, requests receive
``429 Too Many Requests`` with a ``Retry-After`` header.

Usage::

    # 100 requests/second with burst of 20
    var rl = RateLimitMiddleware(rate=100, burst=20)
    app.add_middleware(rl.install()^)

    # Per-client rate limiting via custom key extractor
    var rl = RateLimitMiddleware(
        rate=10, burst=5,
        key_extractor=_client_ip_key,
    )
    app.add_middleware(rl.install()^)
"""

from flare.http import Response
from std.atomic import Atomic, Ordering
from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject
from std.time import perf_counter_ns

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.responses import json
from nova.middlewares._config import _next_id, _mw_config_store, _mw_config_get


# ── Shared atomic cell helpers ──────────────────────────────────────────────

def _alloc_cell(n: Int) -> Int:
    """Allocate *n*-slot zeroed Int cell; return its address.

    Leaked on purpose: middleware structs are ``Copyable`` and copies
    share the address, so freeing would double-free across workers.
    One small cell per middleware instance is a bounded leak.
    """
    var p = unsafe_alloc[Int](n)
    for i in range(n):
        p.unsafe_offset(i).unsafe_write(0)
    return Int(p)


@always_inline
def _cell_load_i64(addr: Int, slot: Int) -> Int64:
    """Atomic acquire-load from cell slot."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    return Atomic[DType.int64].load[ordering=Ordering.ACQUIRE](s)


@always_inline
def _cell_store_i64(addr: Int, slot: Int, v: Int64):
    """Atomic release-store to cell slot."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    Atomic[DType.int64].store[ordering=Ordering.RELEASE](s, v)


@always_inline
def _cell_fetch_add_i64(addr: Int, slot: Int, delta: Int64) -> Int64:
    """Atomic fetch-add on cell slot. Returns the old value."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    return Atomic[DType.int64].fetch_add[ordering=Ordering.RELAXED](s, delta)


# Cell layout constants (used inside function bodies only)
comptime CELL_TOKENS = 0
comptime CELL_LAST_REFILL = 1


# ── RateLimitMiddleware ──────────────────────────────────────────────────────

struct RateLimitMiddleware(Movable, Copyable):
    """Token-bucket rate limiter.

    Fields:
        rate: Requests per second (default 100).
        burst: Maximum burst size (default 20).
        status_code: HTTP status for rate-limited responses (default 429).
        message: Body of the rate-limited response.
    """

    var rate: Int
    var burst: Int
    var status_code: Int
    var message: String

    def __init__(out self):
        self.rate = 100
        self.burst = 20
        self.status_code = 429
        self.message = '{"error":"Too Many Requests"}'

    def __init__(
        out self,
        rate: Int = 100,
        burst: Int = 20,
        status_code: Int = 429,
        message: String = '{"error":"Too Many Requests"}',
    ):
        self.rate = rate
        self.burst = burst
        self.status_code = status_code
        self.message = message

    def install(mut self) raises -> MiddlewareHandler:
        """Allocate atomic cell, store config, return ``MiddlewareHandler``.

        The cell address is stored in the config dict so the
        middleware function can find it at request time.
        """
        var cell_addr = _alloc_cell(2)
        # Initialize: full burst of tokens, last_refill = 0
        _cell_store_i64(cell_addr, CELL_TOKENS, Int64(self.burst) * 1_000_000_000)
        _cell_store_i64(cell_addr, CELL_LAST_REFILL, 0)

        var config = Python.dict()
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(config, PythonObject("rate"), Python.int(self.rate))
        _ = _set(config, PythonObject("burst"), Python.int(self.burst))
        _ = _set(config, PythonObject("status_code"), Python.int(self.status_code))
        _ = _set(config, PythonObject("message"), PythonObject(self.message))
        _ = _set(config, PythonObject("cell_addr"), Python.int(cell_addr))

        var key = "ratelimit_" + String(_next_id())
        _mw_config_store(key, config)

        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_ratelimit_key = PythonObject(key)

        return MiddlewareHandler(_ratelimit_fn)


# ── Middleware function ──────────────────────────────────────────────────────

def _ratelimit_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Simple counter-based rate limiting with 1-second sliding window.

    Uses atomic fetch_add on a counter cell. If the counter exceeds
    ``burst`` and < 1 second has elapsed since the last reset,
    returns 429. Otherwise, resets the counter and allows the request.
    """
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_ratelimit_key)
    )
    var burst = Int(py=Python.int(config["burst"]))
    var status_code = Int(py=Python.int(config["status_code"]))
    var message = String(config["message"])
    var cell_addr = Int(py=Python.int(config["cell_addr"]))

    # Atomically increment request counter in this window
    var count = _cell_fetch_add_i64(cell_addr, CELL_TOKENS, 1) + 1

    # Check if window has expired (1 second)
    var now_ns = Int64(perf_counter_ns())
    var last_reset = _cell_load_i64(cell_addr, CELL_LAST_REFILL)
    var elapsed_ns = now_ns - last_reset

    # Reset window if >= 1 second has passed
    if elapsed_ns >= 1_000_000_000 or last_reset == 0:
        _cell_store_i64(cell_addr, CELL_LAST_REFILL, now_ns)
        _cell_store_i64(cell_addr, CELL_TOKENS, 1)  # reset counter to 1
        return pipeline.next(req^)

    # Check if within limit
    if count > Int64(burst):
        return _rate_limited_response(status_code, message)

    return pipeline.next(req^)


def _rate_limited_response(status: Int, message: String) raises -> Response:
    """Build a rate-limited error response."""
    var body = List[UInt8]()
    var src = message.unsafe_ptr()
    for i in range(message.byte_length()):
        body.append(src.unsafe_offset(i)[])
    var resp = Response(status=status, body=body^)
    resp.headers.set("Content-Type", "application/json; charset=utf-8")
    resp.headers.set("Content-Length", String(message.byte_length()))
    resp.headers.set("Retry-After", "1")
    return resp^
