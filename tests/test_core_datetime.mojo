"""Regression net for ``core.datetime`` — the ISO-8601 timestamp layer
that task history and the devtools run on.

``_parse_iso_ms`` was pure arithmetic on top of Hinnant's
``days_from_civil``, which never validates the calendar: ``2020-13-01``
silently rolled into 2021-01-01 and ``1900-02-29`` (a non-leap century
year) produced the 1900-03-01 timestamp, while CPython's
``fromisoformat`` rejects both.  A wrong-by-a-month duration computed
from task timestamps is a silent data-corruption class of bug, so the
parser now validates the calendar and this file locks that in.

Covered:

* anchor timestamps byte-exact with CPython (epoch, day 2, the
  2000-02-29 leap day, pre-1970 dates);
* fractional seconds: ``.5`` → 500 ms, ``.999999`` truncated to
  999 ms (documented truncation, not rounding);
* calendar validation — months 0/13, day 0/32, February 30, and the
  two classic leap-year traps (1900-02-29 invalid, 2000-02-29 valid)
  all behave like ``fromisoformat``: reject the impossible, accept
  the real;
* ``iso_diff_ms`` — known deltas, sub-second fractions, and negative
  direction (b before a);
* ``now_utc_isoformat`` shape — ``YYYY-MM-DDTHH:MM:SS[.ffffff]+00:00``
  with ``Z`` never emitted, and it round-trips through ``_parse_iso_ms``
  within a second of CPython's own ``datetime.now(timezone.utc)``.
"""

from std.python import Python, PythonObject

from nova.core.datetime import (
    _days_from_civil,
    _pad2,
    _pad6,
    _parse_iso_ms,
    iso_diff_ms,
    now_local_isoformat_naive,
    now_utc_isoformat,
)
from nova.testing.check import check


def _raises_on(s: String) raises -> Bool:
    var raised = False
    try:
        var _ = _parse_iso_ms(s)
    except e:
        raised = True
        var msg = String(e)
        check(
            msg.startswith("datetime: ")
            and (
                msg.find("cannot parse") >= 0
                or msg.find("out of range") >= 0
                or msg.find("unsupported offset") >= 0
                or msg.find("truncated timestamp") >= 0
            ),
            "the error names the problem: " + msg,
        )
    return raised


# ── anchors ───────────────────────────────────────────────────────


def case_anchor_timestamps() raises:
    check(
        _parse_iso_ms("1970-01-01T00:00:00Z") == 0,
        "epoch is zero",
    )
    check(
        _parse_iso_ms("1970-01-02T00:00:00Z") == 86_400_000,
        "day 2 is 86400 s",
    )
    check(
        _parse_iso_ms("2000-02-29T00:00:00Z") == 951_782_400_000,
        "2000-02-29 matches CPython",
    )
    check(
        _parse_iso_ms("1969-12-31T23:59:59Z") == -1000,
        "pre-epoch second is negative",
    )
    check(
        _parse_iso_ms("2024-03-01T12:30:45+00:00") == 1_709_296_245_000,
        "the +00:00 suffix parses like Z",
    )


def case_fractional_seconds() raises:
    check(
        _parse_iso_ms("1970-01-01T00:00:00.5Z") == 500,
        "a single fractional digit scales to ms",
    )
    check(
        _parse_iso_ms("1970-01-01T00:00:00.25Z") == 250,
        "two fractional digits scale to ms",
    )
    check(
        _parse_iso_ms("1970-01-01T00:00:00.999999Z") == 999,
        "microseconds truncate to ms (documented)",
    )
    check(
        _parse_iso_ms("1970-01-01T00:00:00.000001Z") == 0,
        "sub-millisecond fractions truncate to 0",
    )


# ── calendar validation (the bug) ────────────────────────────────


def case_calendar_validation() raises:
    check(_raises_on("2020-13-01T00:00:00Z"), "month 13 is rejected")
    check(_raises_on("2020-00-01T00:00:00Z"), "month 0 is rejected")
    check(_raises_on("2020-01-32T00:00:00Z"), "day 32 is rejected")
    check(_raises_on("2020-01-00T00:00:00Z"), "day 0 is rejected")
    check(_raises_on("2020-02-30T00:00:00Z"), "February 30 is rejected")
    check(_raises_on("2020-04-31T00:00:00Z"), "April 31 is rejected")
    check(_raises_on("1900-02-29T00:00:00Z"), "1900 is not a leap year")
    check(_raises_on("2100-02-29T00:00:00Z"), "2100 is not a leap year")
    # The real leap days still parse.
    check(
        _parse_iso_ms("2000-02-29T00:00:00Z") == 951_782_400_000,
        "2000-02-29 accepted (divisible by 400)",
    )
    check(
        _parse_iso_ms("2024-02-29T00:00:00Z") == 1_709_164_800_000,
        "2024-02-29 accepted (divisible by 4, not 100)",
    )


def case_bad_shapes_rejected() raises:
    check(_raises_on("not-a-timestamp"), "garbage is rejected")
    check(_raises_on("2020-01-01 00:00:00"), "space separator is rejected")
    check(_raises_on("2020-01-01T00:00:00+01:00"), "non-UTC offset rejected")
    check(_raises_on("2020-01-01T00:00:00."), "bare dot is rejected")
    check(_raises_on("2020-01-01T00"), "truncated input is rejected")
    check(_raises_on("2020-01-01_00:00:00"), "a wrong T separator is rejected")
    check(_raises_on("2020_01-01T00:00:00"), "a wrong dash is rejected")


# ── iso_diff_ms ───────────────────────────────────────────────────


def case_civil_anchor_days() raises:
    # days_from_civil is the shared substrate of every date math here;
    # pin its value at points where the three era/year corrections can
    # each hide a bug: the epoch, the March boundary (yy adjustment),
    # century non-leaps (the % 100 branch), a leap day (the % 400
    # branch), and year 1 (negative-era floor arithmetic).
    check(_days_from_civil(1970, 1, 1) == 0, "epoch is day zero")
    check(_days_from_civil(1969, 12, 31) == -1, "pre-epoch is -1")
    check(
        _days_from_civil(1900, 2, 28) == -25509,
        "century non-leap February",
    )
    check(_days_from_civil(1900, 3, 1) == -25508, "1900-03-01 is next day")
    check(_days_from_civil(2000, 2, 29) == 11016, "400-year leap day")
    check(_days_from_civil(2100, 3, 1) == 47541, "2100-03-01")
    check(_days_from_civil(1, 1, 1) == -719162, "proleptic year 1")
    check(_days_from_civil(1, 3, 1) == -719103, "year 1 March boundary")
    check(_days_from_civil(4, 2, 29) == -718008, "year 4 leap day")
    check(_days_from_civil(100, 2, 28) == -682945, "year 100 non-leap")
    check(_days_from_civil(400, 2, 29) == -573372, "year 400 leap day")


def case_iso_diff_known_deltas() raises:
    var d = iso_diff_ms(
        "1970-01-01T00:00:00Z", "1970-01-01T00:00:01.500Z"
    )
    check(d == 1500, "1.5 s reads as 1500 ms, got " + String(d))

    var neg = iso_diff_ms(
        "1970-01-02T00:00:00Z", "1970-01-01T00:00:00Z"
    )
    check(neg == -86_400_000, "b before a is negative")

    var leap = iso_diff_ms(
        "2000-02-28T00:00:00Z", "2000-03-01T00:00:00Z"
    )
    check(leap == 2 * 86_400_000, "leap day counts in the delta")

    var zero = iso_diff_ms(
        "2020-06-15T08:00:00.123Z", "2020-06-15T08:00:00.123Z"
    )
    check(zero == 0, "identical timestamps differ by zero")


# ── now_utc_isoformat ─────────────────────────────────────────────


def case_iso_diff_long_spans() raises:
    """Deltas Python's datetime computed first — leap-year year lengths
    and the century span are exactly where month and day weights
    compound.  2020 (leap) is a day longer than 2019; Feb in a leap
    year is 29 days, in a common one 28; the 2000-2100 span carries
    25 leap years, 75 common ones."""
    check(
        iso_diff_ms("2020-01-01T00:00:00Z", "2021-01-01T00:00:00Z")
        == 31_622_400_000,
        "a leap year is 366 days",
    )
    check(
        iso_diff_ms("2019-01-01T00:00:00Z", "2020-01-01T00:00:00Z")
        == 31_536_000_000,
        "a common year is 365 days",
    )
    check(
        iso_diff_ms("2020-02-01T00:00:00Z", "2020-03-01T00:00:00Z")
        == 2_505_600_000,
        "leap February is 29 days",
    )
    check(
        iso_diff_ms("2021-02-01T00:00:00Z", "2021-03-01T00:00:00Z")
        == 2_419_200_000,
        "common February is 28 days",
    )
    check(
        iso_diff_ms("2000-01-01T00:00:00Z", "2100-01-01T00:00:00Z")
        == 3_155_760_000_000,
        "a century is 36525 days (25 leaps)",
    )


def case_now_shape_and_roundtrip() raises:
    var t = now_utc_isoformat()
    check(t.find("T") == 10, "T separates date and time")
    check(t.byte_length() >= 25, "at least the second-precision shape")
    check(t.find("Z") < 0, "never emits Z (CPython isoformat parity)")
    check(
        t.find("+00:00") == t.byte_length() - 6,
        "the suffix is always +00:00",
    )
    # Round trip: parsing our own output lands within a second of
    # CPython's clock reading at (almost) the same moment.
    var dt = Python.import_module("datetime")
    var py_ms = Int(
        py=(dt.datetime.now(dt.timezone.utc) - dt.datetime(1970, 1, 1,
            tzinfo=dt.timezone.utc)).total_seconds() * 1000
    )
    var ours = _parse_iso_ms(t)
    var drift = py_ms - ours
    check(
        drift >= -1000 and drift <= 1000,
        "round trip within 1 s of CPython, drift " + String(drift),
    )


def case_local_now_naive_shape_and_clock() raises:
    """``now_local_isoformat_naive`` had no direct witness.

    The A2A wire format carries naive local timestamps; the contract
    is CPython's ``datetime.now().isoformat()``: no timezone suffix,
    fractional microseconds only when non-zero, and the same TZ
    database CPython consults (localtime_r).  The tm offsets (+1900
    year, +1 month) had nothing checking them against a real clock.
    """
    var t = now_local_isoformat_naive()
    check(t.find("T") == 10, "T separates date and time")
    check(t.byte_length() >= 19, "naive second-precision shape")
    check(t.find("Z") < 0, "naive: never a Z suffix")
    check(t.find("+") < 0 and t.find("GMT") < 0, "naive: never an offset")

    # CPython is the oracle for BOTH axes: the shape (fromisoformat is
    # strict about month/day ranges) and the clock (a wrong tm offset
    # -- year+1899, month 0-based -- lands far away from now, in a
    # different century or an invalid month).
    var b = Python.import_module("builtins")
    var dt = Python.import_module("datetime")
    var py_now = dt.datetime.now()
    var parsed = dt.datetime.fromisoformat(PythonObject(t))
    var delta_s = b.abs(
        (py_now - parsed).total_seconds()
    )
    check(
        Int(py=Python.int(delta_s)) <= 5,
        "the local clock reads now (shape and offsets are honest)",
    )

    # The emit-unless-zero rule: a fractional part is only microseconds
    # wide, and when present it starts with a dot.
    var dot = t.find(".")
    if dot >= 0:
        var frac_len = t.byte_length() - dot - 1
        check(
            frac_len <= 6,
            "the fraction is microseconds (<=6 digits), got "
            + String(frac_len),
        )
    print("[OK] case_local_now_naive_shape_and_clock")


def case_bare_timestamps() raises:
    """Timestamps with NO suffix and NO fraction — the plain shape.

    Every existing parse witness carries ``Z`` / ``+00:00`` or a
    fraction, so the bare form ``YYYY-MM-DDTHH:MM:SS`` (length
    exactly 19, ``pos == n`` after the second field, ``b == len``
    inside ``_digits``) was never walked — the length guard, the
    dot probe, the suffix branch and the digit bound all behave
    differently there.
    """
    check(_parse_iso_ms("1970-01-01T00:00:00") == 0,
          "a bare epoch timestamp parses")
    check(_parse_iso_ms("2024-03-01T12:30:45") == 1_709_296_245_000,
          "a bare timestamp parses like the suffixed one")
    check(_parse_iso_ms("1970-01-01T00:00:00.5") == 500,
          "a bare timestamp with a fraction parses")
    print("[OK] case_bare_timestamps")


def case_pad6_ladder_boundaries() raises:
    """Zero-padding at every rung of the digit ladder.

    The pad ladder branches at 10/100/1000/10000/100000 — witnesses
    that only visit deep values cannot see a rung boundary shift
    (``<`` to ``<=``) where the two arms of one rung meet.
    """
    check(_pad6(9) == "000009", "one digit")
    check(_pad6(10) == "000010", "the 10 boundary")
    check(_pad6(99) == "000099", "two digits")
    check(_pad6(100) == "000100", "the 100 boundary")
    check(_pad6(999) == "000999", "three digits")
    check(_pad6(1000) == "001000", "the 1000 boundary")
    check(_pad6(9999) == "009999", "four digits")
    check(_pad6(10000) == "010000", "the 10000 boundary")
    check(_pad6(99999) == "099999", "five digits")
    check(_pad6(100000) == "100000", "the 100000 boundary")
    check(_pad6(999999) == "999999", "six digits")
    print("[OK] case_pad6_ladder_boundaries")


def case_pad2_ten_is_not_padded() raises:
    """The two-digit rung: 10 is the first value that is NOT padded.

    A flipped bound renders October, the tenth minute, and every
    other 10 with a leading zero. Calendar components run 0..99,
    so the 10 and 99 rungs are reachable values, not dead branches.
    """
    check(_pad2(10) == "10", "10 is the first two-digit value")
    check(_pad2(9) == "09", "9 is still padded")
    check(_pad2(0) == "00", "0 is padded")
    check(_pad2(99) == "99", "99 passes through")

def main() raises:
    print()
    print("=== core datetime regression net ===")
    print()

    case_pad2_ten_is_not_padded()
    case_local_now_naive_shape_and_clock()
    case_anchor_timestamps()
    case_fractional_seconds()
    case_bare_timestamps()
    case_pad6_ladder_boundaries()
    case_civil_anchor_days()
    case_calendar_validation()
    case_bad_shapes_rejected()
    case_iso_diff_known_deltas()
    case_iso_diff_long_spans()
    case_now_shape_and_roundtrip()

    print()
    print("all core datetime cases passed")
