"""``core/clock`` — the native clock helpers and the ISO-8601
formatter, previously compile-only.

Pure value functions get Python-``datetime`` independent anchors
(the independent-anchor rule: same-formula re-derivation would just
echo the implementation).  The clock reads get sanity windows plus
a real-lapse sample that pins the sub-second weighting — a zero-
lapse test cannot see ``nsec`` at all.
"""

from std.python import Python

from nova.core.clock import iso8601_utc_ms, monotonic_ms, wall_clock_ms, wall_clock_ns, wall_clock_s
from nova.testing.check import check


def case_iso8601_known_instants() raises:
    """Anchors computed with Python's datetime, not the same formula.

    The 2025-10 anchor pins ``_pad2(10)`` (double digit, no leading
    zero), the .123 anchor pins ``_pad3`` on a three-digit field, and
    the 2027-01-01 anchor pins ``_pad2(1)`` and ``_pad2(0)`` (the
    single-digit zero-fill path).
    """
    check(
        iso8601_utc_ms(0) == "1970-01-01T00:00:00.000Z",
        "the epoch formats exactly",
    )
    check(
        iso8601_utc_ms(1_760_899_200_000_000_000) == "2025-10-19T18:40:00.000Z",
        "October anchors the double-digit month",
    )
    check(
        iso8601_utc_ms(1_760_899_200_123_000_000) == "2025-10-19T18:40:00.123Z",
        "a three-digit millisecond field survives",
    )
    check(
        iso8601_utc_ms(1_760_899_200_100_000_000) == "2025-10-19T18:40:00.100Z",
        "a two-digit millisecond keeps its zero",
    )
    check(
        iso8601_utc_ms(1_798_761_600_000_000_000) == "2027-01-01T00:00:00.000Z",
        "January first anchors the single-digit zero-fill",
    )


def case_wall_clocks_agree_within_one_second() raises:
    """The three granularities describe the same instant.

    Read s, then ms, then ns: monotonicity of the real-time clock
    makes each finer read at least as large as the coarser one's
    quantum, and within one coarse quantum of it.
    """
    var s = wall_clock_s()
    var ms = wall_clock_ms()
    var ns = wall_clock_ns()
    check(
        ms >= s * 1000 and ms <= s * 1000 + 1000,
        "wall ms agrees with wall s within a second",
    )
    check(
        ns >= ms * 1_000_000 and ns <= ms * 1_000_000 + 1_000_000,
        "wall ns agrees with wall ms within a millisecond",
    )
    # Sanity window: the project only exists in the 2020s.
    check(1_700_000_000 <= s and s <= 1_900_000_000, "the wall clock is in this decade")


def case_real_lapse_pins_subsecond_weighting() raises:
    """Sleep 30ms: the ms delta must be a real sub-second advance.

    A ``nsec`` term that is divided by the wrong power (a whole
    second instead of a millisecond) quantises the clock to second
    boundaries — the delta collapses to 0 (or jumps 1000 at a second
    edge).  The [20, 900) window rejects both shapes.
    """
    var a = wall_clock_ms()
    var py_sleep = Python.evaluate("lambda: __import__('time').sleep(0.03)")
    _ = py_sleep()
    var b = wall_clock_ms()
    var delta = b - a
    check(delta >= 20, "30ms of real time shows in the ms clock, got " + String(delta))
    check(delta < 900, "but far less than a second, got " + String(delta))

    var ns_a = wall_clock_ns()
    _ = py_sleep()
    var ns_b = wall_clock_ns()
    var ns_delta = ns_b - ns_a
    check(
        ns_delta >= 20_000_000 and ns_delta < 900_000_000,
        "the ns clock advances by the same real lapse, got " + String(ns_delta),
    )


def case_monotonic_ms_marches_forward() raises:
    """``CLOCK_MONOTONIC`` never goes backwards and advances on sleep."""
    var a = monotonic_ms()
    var b = monotonic_ms()
    check(b >= a, "two immediate reads never regress")
    var py_sleep = Python.evaluate("lambda: __import__('time').sleep(0.05)")
    _ = py_sleep()
    var c = monotonic_ms()
    check(c - b >= 40, "50ms of sleep advances the monotonic clock, got " + String(c - b))


def main() raises:
    case_iso8601_known_instants()
    case_wall_clocks_agree_within_one_second()
    case_real_lapse_pins_subsecond_weighting()
    case_monotonic_ms_marches_forward()
    print("all core clock cases passed")
