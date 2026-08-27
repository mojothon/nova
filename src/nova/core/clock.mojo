"""Native wall-clock helpers — no Python ``time`` round-trip.

Mojo 1.0's ``std.time`` is monotonic-only; the HTTP layer needs
``CLOCK_REALTIME`` epoch time for JWT ``iat``/``exp`` claims, SSE
heartbeat scheduling, and NDJSON log timestamps.  The 8-byte
``clock_gettime`` read below mirrors
``flare.runtime.date_cache._realtime_seconds`` (private there), and
civil-date formatting reuses flare's public ``unix_seconds_to_civil``
identity so nova and flare share one calendar implementation.

The stack scratch buffer is zero-initialised so a rare
``clock_gettime`` failure (sandbox denial / EINVAL) yields the Unix
epoch (0) instead of an uninitialised read; the accompanying
``debug_assert`` makes that failure visible in ``ASSERT=safe``
builds without aborting release builds.
"""

from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation
from std.sys import CompilationTarget

from flare.runtime.date_cache import unix_seconds_to_civil


def wall_clock_s() -> Int:
    """Return the current ``CLOCK_REALTIME`` epoch second.

    ``CLOCK_REALTIME`` is constant 0 on Linux and macOS, so the call
    is portable across both platforms.
    """
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=(UInt8(0)))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    debug_assert[assert_mode="safe"](
        Int(rc) == 0, "clock_gettime(CLOCK_REALTIME) failed; rc=", Int(rc)
    )
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    return Int(sec)


def wall_clock_ms() -> Int:
    """Return the current ``CLOCK_REALTIME`` epoch millisecond.

    Reads both ``tv_sec`` and ``tv_nsec`` so sub-second intervals are
    observable — quantising to whole seconds (as ``wall_clock_s() * 1000``
    did) made SSE heartbeat interval checks and log timestamps resolve
    against second boundaries instead of real elapsed time.
    """
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=(UInt8(0)))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    debug_assert[assert_mode="safe"](
        Int(rc) == 0, "clock_gettime(CLOCK_REALTIME) failed; rc=", Int(rc)
    )
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    var nsec: Int64 = 0
    for i in range(8):
        nsec |= Int64(Int((buf.unsafe_offset(8 + i)).unsafe_load())) << Int64(8 * i)
    return Int(sec * 1000 + nsec // 1_000_000)


def wall_clock_ns() -> Int:
    """Return the current ``CLOCK_REALTIME`` epoch nanosecond."""
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=(UInt8(0)))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    debug_assert[assert_mode="safe"](
        Int(rc) == 0, "clock_gettime(CLOCK_REALTIME) failed; rc=", Int(rc)
    )
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    var nsec: Int64 = 0
    for i in range(8):
        nsec |= Int64(Int((buf.unsafe_offset(8 + i)).unsafe_load())) << Int64(8 * i)
    return Int(sec * 1_000_000_000 + nsec)


def monotonic_ms() -> UInt64:
    """Return the monotonic clock in milliseconds (``CLOCK_MONOTONIC``).

    Flare's ``QuicListener.advance_timers`` expects a monotonic
    millisecond timestamp (flare keeps its own private
    ``_monotonic_ms``); the QUIC idle/retransmission timers must never
    see wall-clock jumps, so nova exposes the same primitive.  The
    clock id is 1 on Linux and 6 on macOS (same as flare's
    ``_CLOCK_MONOTONIC``).
    """
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=(UInt8(0)))
    var clk = c_int(6) if CompilationTarget.is_macos() else c_int(1)
    _ = external_call["clock_gettime", c_int](clk, buf.unsafe_bitcast[NoneType]())
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    var nsec: Int64 = 0
    for i in range(8):
        nsec |= Int64(Int((buf.unsafe_offset(8 + i)).unsafe_load())) << Int64(8 * i)
    return UInt64(Int(sec) * 1000 + Int(nsec) // 1_000_000)


def iso8601_utc_ms(unix_ns: Int) -> String:
    """Format *unix_ns* (Unix-epoch nanoseconds) as ``YYYY-MM-DDTHH:MM:SS.mmmZ``.

    Civil-date decomposition uses the Howard Hinnant identity shared
    with flare (``unix_seconds_to_civil``); zero-padded fields match
    the ISO-8601 layout Python's ``datetime.now(...).isoformat``
    produces for logging.
    """
    var ms_total = unix_ns // 1_000_000
    var ms = ms_total % 1000
    var secs = ms_total // 1000
    var ct = unix_seconds_to_civil(secs)
    return (
        String(ct.year)
        + "-"
        + _pad2(ct.month)
        + "-"
        + _pad2(ct.day)
        + "T"
        + _pad2(ct.hour)
        + ":"
        + _pad2(ct.minute)
        + ":"
        + _pad2(ct.second)
        + "."
        + _pad3(ms)
        + "Z"
    )


def _pad2(v: Int) -> String:
    """Zero-pad *v* to two digits (caller guarantees 0 <= v <= 99)."""
    if v < 10:
        return "0" + String(v)
    return String(v)


def _pad3(v: Int) -> String:
    """Zero-pad *v* to three digits (caller guarantees 0 <= v <= 999)."""
    if v < 10:
        return "00" + String(v)
    if v < 100:
        return "0" + String(v)
    return String(v)
