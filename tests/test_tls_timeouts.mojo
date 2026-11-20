"""Pin the HTTPS starvation fix (P0) — runner section 104.

``serve_tls`` serves one connection at a time. A peer that completed the
TCP handshake and then sent nothing used to park the whole listener for
as long as Flare's own handshake deadline ran (~10s, measured
2026-09-18) — and no Nova setting could shorten that, because the
blocking happens inside ``TlsAcceptor.handshake_fd``, which drives the
socket non-blockingly and ignores ``SO_RCVTIMEO``.

The fix is to stop entering the handshake blind: ``_await_client_hello``
waits for the peer's first byte on *our* clock, so a silent connection is
dropped in ``handshake_timeout_ms`` and never reaches Flare at all.

These tests pin that helper directly, with no live server, so they run in
milliseconds and cannot flake the way a fork-a-server case can.

- a silent peer is rejected and never handed to the handshake;
- a peer that did send bytes is accepted at once;
- the timeout argument genuinely governs the wait (the mutation that
  matters: a hard-coded window collapses this to one value);
- the socket deadline used for the steady-state path really lands, and
  ``0`` leaves the socket alone.

Fixture note: the socket pair is made with ``socketpair(2)`` and held as
raw fds, never as Python objects. A ``PythonObject`` passed to a helper
is consumed and released at the end of that call, which closes the
sockets it owns — the peer then reads as EOF (data) rather than as the
silence these cases are about, and every wait measures 0ms.
"""

from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation
from std.python import Python, PythonObject

from nova.core.clock import monotonic_ms
from nova.http.tls_server import (
    _arm_fd_deadlines,
    _await_client_hello,
    _hello_budget,
    _remaining_ms,
)
from nova.testing.check import check


comptime _AF_UNIX: c_int = 1
comptime _SOCK_STREAM: c_int = 1
comptime _SOL_SOCKET: c_int = 1
comptime _SO_RCVTIMEO: c_int = 20


def _u32_at(buf_ptr: Pointer[UInt8, _], off: Int) -> Int:
    var v: Int = 0
    for i in range(4):
        v |= Int((buf_ptr.unsafe_offset(off + i)).unsafe_load()) << (8 * i)
    return v


def _socketpair() raises -> Tuple[Int, Int]:
    """Two connected fds, owned by us and safe to hold across calls."""
    var sv = stack_allocation[8, UInt8]()
    for i in range(8):
        (sv.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    var rc = external_call["socketpair", c_int](
        _AF_UNIX, _SOCK_STREAM, c_int(0), sv.unsafe_bitcast[NoneType]()
    )
    if Int(rc) != 0:
        raise Error("socketpair failed, rc=" + String(Int(rc)))
    return (_u32_at(sv, 0), _u32_at(sv, 4))


def _poke(fd: Int) raises:
    """Send one byte from the far end so the near end has data to read.

    Goes through os.write rather than external_call["write"], which
    collides with an existing symbol of a different signature.
    """
    var poke = Python.evaluate("lambda fd: __import__('os').write(fd, b'x')")
    _ = poke(PythonObject(fd))


def _rcvtimeo_secs(fd: Int) raises -> Int:
    """Read back SO_RCVTIMEO's tv_sec; 0 means no deadline, -1 on error."""
    var buf = stack_allocation[16, UInt8]()
    var rlen = stack_allocation[4, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    (rlen.unsafe_offset(0)).unsafe_write(copy=UInt8(16))
    var rc = external_call["getsockopt", c_int](
        c_int(fd),
        _SOL_SOCKET,
        _SO_RCVTIMEO,
        buf.unsafe_bitcast[NoneType](),
        rlen.unsafe_bitcast[NoneType](),
    )
    if Int(rc) != 0:
        return -1
    var sec: Int = 0
    for i in range(8):
        sec |= Int((buf.unsafe_offset(i)).unsafe_load()) << (8 * i)
    return sec


def _close(fd: Int) raises:
    var closer = Python.evaluate("lambda fd: __import__('os').close(fd)")
    _ = closer(PythonObject(fd))


def test_budget_math_and_deadline_remaining() raises:
    """_hello_budget / _remaining_ms, pinned without a socket.

    The hello budget exists because two silent peers against
    ``max_in_flight=2`` once refused every legitimate client for the
    whole handshake window (measured).  Its decision table was only
    ever exercised end-to-end, through a live server — the three
    rules and their boundaries had no direct witness, and neither did
    the deadline arithmetic behind the steady-state path.
    """
    # 1. The hello-budget decision table.
    check(_hello_budget(5000, 300) == 300, "both enabled: the hello cap wins")
    check(
        _hello_budget(5000, 0) == 5000,
        "no hello cap: the wait shares the handshake budget",
    )
    check(
        _hello_budget(0, 300) == 0,
        "handshake disabled: nothing to bound",
    )
    check(
        _hello_budget(300, 5000) == 300,
        "a hello cap past the handshake budget is nonsense",
    )
    check(
        _hello_budget(300, 300) == 300,
        "equal budgets: the hello side answers (no earlier wait)",
    )

    # 2. Deadline arithmetic: disabled, expired, and in-flight.
    check(_remaining_ms(0, 0) == 0, "disabled stays disabled")
    check(_remaining_ms(0, 1) == -1, "an expired deadline reports expired")
    var future = Int64(monotonic_ms() + 500)
    var left = _remaining_ms(future, 1)
    check(left > 400 and left <= 500, "an in-flight deadline reports its remainder")

    print("[OK] test_budget_math_and_deadline_remaining")


def main() raises:
    test_budget_math_and_deadline_remaining()

    # ── 1. Silence is not a handshake candidate ────────────────────────────
    var silent = _socketpair()
    var t0 = monotonic_ms()
    var spoke = _await_client_hello(silent[1], 400)
    var waited = Int(monotonic_ms() - t0)
    check(
        spoke == False,
        "a peer that never sends is rejected — it never reaches the TLS "
        "handshake, which is what used to stall the loop for ~10s",
    )
    check(
        waited >= 250,
        "the loop waits the window out rather than returning early "
        "(waited " + String(waited) + "ms of 400ms)",
    )
    check(
        waited < 1300,
        "but not appreciably longer — the wait is bounded by our clock, "
        "not by Flare's unconfigurable handshake deadline (waited "
        + String(waited) + "ms)",
    )
    _close(silent[0])
    _close(silent[1])

    # ── 2. A peer that speaks is accepted at once ──────────────────────────
    var talker = _socketpair()
    _poke(talker[0])
    var t1 = monotonic_ms()
    var spoke2 = _await_client_hello(talker[1], 1200)
    var waited2 = Int(monotonic_ms() - t1)
    check(
        spoke2 == True,
        "a peer that sent bytes goes straight through to the handshake",
    )
    check(
        waited2 < 400,
        "and is accepted immediately instead of waiting out the window "
        "(waited " + String(waited2) + "ms)",
    )
    _close(talker[0])
    _close(talker[1])

    # ── 3. The timeout argument governs the wait ───────────────────────────
    # This is the mutation that matters: if the window were hard-coded,
    # both waits would measure the same and the gap below would vanish.
    var slow = _socketpair()
    var t2 = monotonic_ms()
    var spoke3 = _await_client_hello(slow[1], 1200)
    var waited_long = Int(monotonic_ms() - t2)
    check(
        spoke3 == False,
        "a longer window still rejects silence",
    )
    check(
        waited_long > waited + 400,
        "the timeout argument governs the wait: 1200ms took "
        + String(waited_long) + "ms where 400ms took " + String(waited) + "ms",
    )
    _close(slow[0])
    _close(slow[1])

    # ── 4. The steady-state socket deadline really lands ───────────────────
    var armed = _socketpair()
    _arm_fd_deadlines(armed[1], 2500)
    var secs = _rcvtimeo_secs(armed[1])
    check(
        secs == 2,
        "SO_RCVTIMEO lands on the socket, so request reads and the "
        "keep-alive wait are bounded by io_timeout_ms (tv_sec="
        + String(secs) + " for a 2500ms deadline)",
    )
    _close(armed[0])
    _close(armed[1])

    # ``0`` means "no deadline" and must leave the socket untouched —
    # that is the pre-fix behaviour, kept reachable on purpose.
    var bare = _socketpair()
    _arm_fd_deadlines(bare[1], 0)
    check(
        _rcvtimeo_secs(bare[1]) == 0,
        "passing 0 leaves the socket with no deadline at all, rather "
        "than clearing or defaulting it",
    )
    _close(bare[0])
    _close(bare[1])

    print("test_tls_timeouts: HTTPS starvation windows hold")
