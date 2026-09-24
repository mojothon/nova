"""Offloaded raw lane: slow endpoints must not freeze the reactor.

``TestClient`` never enters the reactor loop, so these tests fork a
real server (``nova.testing.fork_offload_server``) and drive it over
sockets, one connection per request.

The regression they pin down: with every handler on the reactor, N
concurrent 60 ms requests serialise into N * 60 ms and a fast request
on another connection waits for all of them.  With raw routes parked
on worker pthreads, the fast path stays in microseconds.

The last case covers backpressure end to end: parked handlers are the
only ones that genuinely overlap, so they are the only ones a
concurrency gate can ever shed.
"""

from std.ffi import c_int, external_call
from std.collections import List
from std.memory.alloc import unsafe_alloc
from std.time import perf_counter_ns

from flare.net import SocketAddr
from flare.tcp import TcpStream

from nova.app import Nova
from nova.http import HttpServer, Request, Response, text
from nova.testing import fork_offload_server, kill_forked_server
from nova.testing.check import check

comptime PORT: Int = 18341
"""Base test port (off the range used by the other suites)."""
comptime PORT_STRIDE: Int = 20
"""Every case gets its own port range.

Reusing one port across cases races with the previous child's lingering
sockets, and a leaked child from an earlier run would turn a green
suite red for no reason that has anything to do with the code.
"""
comptime PORT_TRIES: Int = 12
"""How many consecutive ports each case may claim before giving up."""
comptime GATE_PORT: Int = 18421
"""Base port for the backpressure case."""
comptime SLOW_MS: Int = 60
"""How long ``/slow`` occupies its thread."""
comptime GATED_MS: Int = 250
"""Long enough that a second request certainly overlaps the first."""
comptime N_CONCURRENT: Int = 4
comptime SERIAL_BUDGET_MS: Int = 150
"""N_CONCURRENT * SLOW_MS would be 240 ms — serial execution."""
comptime FAST_BUDGET_MS: Int = 100
"""Still far below the 240 ms a queued fast request would take."""


def _sleep_ms(ms: Int):
    """Real sleep, so a parked worker does not burn a core."""
    _ = external_call["usleep", c_int, c_int](c_int(ms * 1000))


def slow_raw(req: Request) raises -> Response:
    """Slow raw route: occupies its thread for SLOW_MS."""
    _sleep_ms(SLOW_MS)
    return text("slow")


def fast_raw(req: Request) raises -> Response:
    """Fast raw route: answers immediately."""
    return text("ok")


def gated_raw(req: Request) raises -> Response:
    """Capped raw route: slow enough for a second request to overlap."""
    _sleep_ms(GATED_MS)
    return text("gated")


def _lane_app(offload: Bool) raises -> Nova:
    """``/slow`` parked or inline; ``/fast`` always inline."""
    var app = Nova()
    app.raw_get("/slow", slow_raw, offload=offload)
    app.raw_get("/fast", fast_raw, offload=False)
    return app^


# ── Raw HTTP/1.1 client (one connection per request) ─────────────────


def _send(port: Int, path: String) raises -> TcpStream:
    """Open a connection and send a keep-alive GET for ``path``."""
    var s = TcpStream.connect("127.0.0.1", UInt16(port))
    var raw = "GET " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
    s.write_all(raw.as_bytes())
    return s^


def _read_all(mut s: TcpStream) raises -> List[UInt8]:
    """Read the response (small, so a bounded number of reads)."""
    var out = List[UInt8]()
    var chunk = unsafe_alloc[UInt8](256)
    for _ in range(20):
        var n = s.read(chunk, 256)
        if n <= 0:
            break
        for i in range(n):
            out.append(chunk.unsafe_offset(i)[])
        if len(out) >= 64:
            break
    chunk.unsafe_free()
    return out^


def _contains(buf: List[UInt8], needle: String) -> Bool:
    """Byte-wise substring search."""
    var nb = needle.as_bytes()
    if len(nb) == 0 or len(buf) < len(nb):
        return False
    for i in range(len(buf) - len(nb) + 1):
        var matched = True
        for j in range(len(nb)):
            if buf[i + j] != nb[j]:
                matched = False
                break
        if matched:
            return True
    return False


def _now_ms() -> Int:
    """Monotonic clock in milliseconds."""
    return Int(perf_counter_ns()) // 1_000_000


def _bind_lane(start_port: Int, mut bound: List[Int]) raises -> HttpServer:
    """Bind the first free port at or above *start_port*, recording it.

    Every case gets its own port range: reusing one port across cases
    races with the previous child's lingering sockets, and a leaked
    child from an earlier run would otherwise turn a good suite red for
    reasons that have nothing to do with the code under test.
    """
    for offset in range(PORT_TRIES):
        var candidate = start_port + offset
        try:
            var srv = HttpServer.bind(SocketAddr.localhost(UInt16(candidate)))
            bound.append(candidate)
            return srv^
        except:
            continue
    raise Error("no free port found near " + String(start_port))


def _fork_lane(
    var app: Nova, start_port: Int, mut bound: List[Int]
) raises -> Int:
    """Fork a child running the real Nova handler with 4 workers.

    Returns the child pid; *bound* receives the port it is listening on.
    """
    var srv = _bind_lane(start_port, bound)
    var handler = app.build_handler()
    return fork_offload_server(srv^, handler^, 4)


# ── Tests ────────────────────────────────────────────────────────────


def main() raises:
    test_raw_lane_serves_requests()
    test_offload_parallellises_slow_requests()
    test_fast_not_blocked_by_parked_slow_requests()
    test_keepalive_after_parked_request()
    test_gate_sheds_over_cap()
    print("test_offload_lane: 5 passed")


def test_raw_lane_serves_requests() raises:
    """A raw route answers over a real socket, bypassing the pipeline."""
    var bound = List[Int]()
    var pid = _fork_lane(_lane_app(True), PORT, bound)
    var port = bound[0]
    try:
        var s = _send(port, "/slow")
        var body = _read_all(s)
        check(_contains(body, "200"), "expected status 200")
        check(_contains(body, "slow"), "expected body 'slow'")

        var f = _send(port, "/fast")
        var fbody = _read_all(f)
        check(_contains(fbody, "ok"), "expected body 'ok'")
    finally:
        kill_forked_server(pid)


def test_offload_parallellises_slow_requests() raises:
    """Four 60 ms requests finish in ~60 ms, not ~240 ms."""
    var bound = List[Int]()
    var pid = _fork_lane(_lane_app(True), PORT + PORT_STRIDE, bound)
    var port = bound[0]
    try:
        var start = _now_ms()
        var conns = List[TcpStream]()
        for _ in range(N_CONCURRENT):
            conns.append(_send(port, "/slow"))
        for i in range(N_CONCURRENT):
            _ = _read_all(conns[i])
        var elapsed = _now_ms() - start
        check(
            elapsed <= SERIAL_BUDGET_MS,
            "N_CONCURRENT slow requests took " + String(elapsed)
            + "ms; they were serialised (budget "
            + String(SERIAL_BUDGET_MS) + "ms)",
        )
    finally:
        kill_forked_server(pid)


def test_fast_not_blocked_by_parked_slow_requests() raises:
    """A fast request answers without queueing behind parked ones.

    The regression this module exists for: with the handler on the
    reactor, the fast request is served only after all four 60 ms
    handlers finish (>= 240 ms).  Parked, it answers in milliseconds.
    """
    var bound = List[Int]()
    var pid = _fork_lane(_lane_app(True), PORT + 2 * PORT_STRIDE, bound)
    var port = bound[0]
    try:
        var slow_conns = List[TcpStream]()
        for _ in range(N_CONCURRENT):
            slow_conns.append(_send(port, "/slow"))
        var start = _now_ms()
        var fast = _send(port, "/fast")
        var body = _read_all(fast)
        var elapsed = _now_ms() - start
        for i in range(N_CONCURRENT):
            _ = _read_all(slow_conns[i])
        check(_contains(body, "ok"), "expected body 'ok'")
        check(
            elapsed <= FAST_BUDGET_MS,
            "fast request waited " + String(elapsed)
            + "ms behind parked slow handlers (budget "
            + String(FAST_BUDGET_MS) + "ms)",
        )
    finally:
        kill_forked_server(pid)


def test_keepalive_after_parked_request() raises:
    """A connection serves inline again after a parked request."""
    var bound = List[Int]()
    var pid = _fork_lane(_lane_app(True), PORT + 3 * PORT_STRIDE, bound)
    var port = bound[0]
    try:
        var s = _send(port, "/slow")
        var first = _read_all(s)
        check(_contains(first, "slow"), "first response should be 'slow'")
        s.write_all("GET /fast HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".as_bytes())
        var second = _read_all(s)
        check(_contains(second, "ok"), "keep-alive request should be 'ok'")
    finally:
        kill_forked_server(pid)


def test_gate_sheds_over_cap() raises:
    """A capped raw route rejects the second concurrent request.

    Parked handlers are the only ones that overlap, so this is where a
    concurrency gate can actually trip: one slot taken for GATED_MS,
    the surplus answered 503 instead of queueing behind it.
    """
    var app = Nova()
    app.raw_get("/gated", gated_raw, offload=True, max_concurrent=1)
    var bound = List[Int]()
    var srv = _bind_lane(GATE_PORT, bound)
    var port = bound[0]
    var handler = app.build_handler()
    var pid = fork_offload_server(srv^, handler^, 4)
    try:
        var a = _send(port, "/gated")
        # Let the server take the only slot before the second request
        # arrives. Accept order across two connections is not guaranteed:
        # when b wins the race it is *a* that gets shed and the case fails
        # for a reason that has nothing to do with the gate. 50ms sits far
        # inside GATED_MS, so a is still parked when b shows up.
        _sleep_ms(50)
        var b = _send(port, "/gated")
        var first = _read_all(a)
        var second = _read_all(b)
        check(_contains(first, "200"), "first request should be admitted")
        check(
            _contains(second, "503"),
            "second concurrent request should be shed with 503",
        )
    finally:
        kill_forked_server(pid)
