"""Tests for ``nova.httpdate`` — HTTP dates, formatted and parsed.

This suite exists because the calendar arithmetic is the kind of code
that is right for every date you think to test and wrong for the one you
do not. So it is checked against a second implementation rather than
against hand-written expectations alone: 3000 random timestamps are
formatted and compared with Python's ``email.utils.formatdate``, which
is the reference every other HTTP implementation agrees with.

Validates:
- IMF-fixdate formatting, including the weekday and the leap years
- All three formats a sender is allowed to use (RFC 9110 §5.6.7)
- Rejection: not a date, impossible date, wrong zone
- Round-tripping, and the two-digit year of the obsolete format
- Cross-check against Python over 3000 random timestamps
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http.httpdate import _four_digits, http_date, parse_http_date
from nova.testing.check import check


# ── Fixtures ───────────────────────────────────────────────────────

comptime _IMF = "Sun, 06 Nov 1994 08:49:37 GMT"
comptime _RFC850 = "Sunday, 06-Nov-94 08:49:37 GMT"
comptime _ASCTIME = "Sun Nov  6 08:49:37 1994"
comptime _SECONDS = 784111777
"""1994-11-06T08:49:37Z — RFC 9110's own example, all three ways."""


# ── Formatting ─────────────────────────────────────────────────────


def _test_formats_the_rfc_example() raises:
    """The three formats in the RFC all describe one second."""
    check(
        http_date(_SECONDS) == _IMF,
        "format: the RFC's own example, " + http_date(_SECONDS),
    )
    check(
        parse_http_date(_IMF) == _SECONDS
        and parse_http_date(_RFC850) == _SECONDS
        and parse_http_date(_ASCTIME) == _SECONDS,
        "parse: all three formats agree on the second",
    )


def _test_epoch_and_weekday() raises:
    """1970-01-01 is a Thursday, and the weekday must move with the date.

    A calendar that counts days right and weekdays wrong still parses,
    so the two are pinned separately: a client comparing weekdays would
    silently cache with the wrong day.
    """
    check(
        http_date(0) == "Thu, 01 Jan 1970 00:00:00 GMT",
        "format: the epoch, " + http_date(0),
    )
    check(
        http_date(1000000000) == "Sun, 09 Sep 2001 01:46:40 GMT",
        "format: 1e9 seconds, " + http_date(1000000000),
    )
    check(
        http_date(86400) == "Fri, 02 Jan 1970 00:00:00 GMT",
        "format: one day later is a Friday, " + http_date(86400),
    )


def _test_leap_years() raises:
    """29 February exists in 2000 and 2024 and does not in 1900 or 2100.

    The century rule is the one that gets lost: divisible by 100 is not
    a leap year unless it is also divisible by 400.
    """
    check(
        http_date(951782400) == "Tue, 29 Feb 2000 00:00:00 GMT",
        "leap: 2000 is divisible by 400, " + http_date(951782400),
    )
    check(
        http_date(1709164800) == "Thu, 29 Feb 2024 00:00:00 GMT",
        "leap: 2024, " + http_date(1709164800),
    )
    check(
        http_date(951868800) == "Wed, 01 Mar 2000 00:00:00 GMT",
        "leap: and the day after it, " + http_date(951868800),
    )
    check(
        http_date(4107542399) == "Sun, 28 Feb 2100 23:59:59 GMT",
        "leap: 2100 ends February at the 28th, " + http_date(4107542399),
    )
    check(
        http_date(4107542400) == "Mon, 01 Mar 2100 00:00:00 GMT",
        "leap: and goes straight to March, " + http_date(4107542400),
    )
    check(
        parse_http_date("Tue, 29 Feb 1900 00:00:00 GMT") < 0,
        "leap: 1900-02-29 is not a date",
    )


def _test_month_name_case_insensitive() raises:
    """The month token matches in any case — senders write ``nov``,
    ``Nov`` and ``NOV``; rejecting a legal date on spelling is worse
    than accepting one the spec would also accept."""
    check(
        parse_http_date("Sun, 06 nov 1994 08:49:37 GMT") == _SECONDS,
        "lower-case month name",
    )
    check(
        parse_http_date("sun, 06 NOV 1994 08:49:37 gmt") == _SECONDS,
        "mixed case everywhere, still the same instant",
    )


def _test_out_of_range_is_absent_not_wrong() raises:
    """A value the wire format cannot carry yields no header at all.

    ``""`` rather than a best-effort date: a caller that skips the
    header leaves the client on the ETag, which is the stronger axis.
    """
    check(http_date(-1) == "", "range: negative is not a date")
    check(
        http_date(253402300800) == "",
        "range: past year 9999 is not a date",
    )
    check(
        http_date(253402300799) == "Fri, 31 Dec 9999 23:59:59 GMT",
        "range: the last second we can carry, " + http_date(253402300799),
    )


# ── Parsing ────────────────────────────────────────────────────────


def _test_rejects_what_is_not_a_date() raises:
    """Everything that is not a date is ``-1`` — never ``0``.

    Reading an unparseable conditional as the epoch would answer
    "modified" for every resource on the server, which is the opposite
    of what RFC 9110 §13.2.2 asks for: ignore what you cannot read.
    """
    var junk = List[String]()
    junk.append("")
    junk.append("not a date")
    junk.append("Sun, 06 Nov 1994")
    junk.append("Sun, 06 Nov 1994 08:49:37 EST")
    junk.append("Sun, 06 Nov 1994 25:49:37 GMT")
    junk.append("Sun, 32 Nov 1994 08:49:37 GMT")
    junk.append("Sun, 06 Foo 1994 08:49:37 GMT")
    junk.append("Sun, 06 Nov 1994 08-49-37 GMT")
    junk.append("Sunday, 6-Nov-94 08:49:37 GMT")
    junk.append("Sun Nov 6 08:49:37 1994 extra")
    for i in range(len(junk)):
        var bad = String(junk[i])
        check(
            parse_http_date(bad) < 0,
            "reject: " + bad + " -> " + String(parse_http_date(bad)),
        )


def _test_accepts_the_lenient_things() raises:
    """Two leniences are deliberate, because real senders depend on them:
    ``UTC`` for ``GMT``, and the HTTP/1.0 ``; length=N`` tail that
    fifteen years of clients still append to ``If-Modified-Since``.
    """
    check(
        parse_http_date("Sun, 06 Nov 1994 08:49:37 UTC") == _SECONDS,
        "lenient: UTC is the same instant",
    )
    check(
        parse_http_date("Sun, 06 Nov 1994 08:49:37 gmt") == _SECONDS,
        "lenient: and so is lower-case gmt",
    )
    check(
        parse_http_date("Sun, 06 Nov 1994 08:49:37 GMT; length=1234")
        == _SECONDS,
        "lenient: the ;length= tail is not part of the date",
    )
    check(
        parse_http_date("Sun, 06 Nov 1994 08:49:60 GMT") == _SECONDS + 23,
        "lenient: the leap second asctime allowed",
    )
    check(
        parse_http_date("Sun Nov 06 08:49:37 1994") == _SECONDS,
        "lenient: a zero-padded day in asctime",
    )


def _test_two_digit_years() raises:
    """RFC 850 carries two digits, and the 70 cut is the settled reading."""
    check(
        parse_http_date("Thursday, 01-Jan-70 00:00:00 GMT") == 0,
        "2-digit: 70 is 1970, " + String(parse_http_date("Thursday, 01-Jan-70 00:00:00 GMT")),
    )
    check(
        parse_http_date("Tuesday, 01-Jan-69 00:00:00 GMT") == 3124224000,
        "2-digit: 69 is 2069, "
        + String(parse_http_date("Tuesday, 01-Jan-69 00:00:00 GMT")),
    )
    check(
        parse_http_date("Wednesday, 01-Jan-00 00:00:00 GMT") == 946684800,
        "2-digit: 00 is 2000, not rejected as a bad number",
    )


def _test_boundary_letters_and_padding() raises:
    """Boundary letters in the case ladder and rung boundaries in the
    year pad.

    The month normalizer shifts the FIRST letter up (lowercase 97-122
    → uppercase) and the REST down (uppercase 65-90 → lowercase); the
    existing witnesses use ``nov``/``NOV`` whose letters never sit on
    the 97/65 rungs. ``apr``/``aug`` start with 'a' (exactly 97) and
    an all-caps ``jAN`` puts 'A' (exactly 65) in the second slot —
    a rung shift mis-normalizes exactly there. The four-digit year
    pad has the same ladder at 10/100/1000.
    """
    check(
        parse_http_date("Sun, 06 apr 1994 08:49:37 GMT")
            == parse_http_date("Sun, 06 Apr 1994 08:49:37 GMT"),
        "a month starting with 'a' (97) still normalizes",
    )
    check(
        parse_http_date("Sun, 06 jAN 1994 08:49:37 GMT")
            == parse_http_date("Sun, 06 Jan 1994 08:49:37 GMT"),
        "an 'A' (65) in the second slot still normalizes",
    )
    check(
        parse_http_date("Sun, 06 auG 1994 08:49:37 GMT")
            == parse_http_date("Sun, 06 Aug 1994 08:49:37 GMT"),
        "a lowercase 'a' first letter in the second month spelling",
    )
    # the year pad ladder: every rung boundary renders four digits
    check(_four_digits(9) == "0009", "one digit year pads")
    check(_four_digits(10) == "0010", "the 10 rung")
    check(_four_digits(99) == "0099", "two digit year pads")
    check(_four_digits(100) == "0100", "the 100 rung")
    check(_four_digits(999) == "0999", "three digit year pads")
    check(_four_digits(1000) == "1000", "the 1000 rung")


def _test_round_trips() raises:
    """Every second we can format, we can read back exactly."""
    var bad = 0
    for i in range(0, 4000000, 9973):
        var seconds = i * 251
        if http_date(seconds) == "":
            continue
        if parse_http_date(http_date(seconds)) != seconds:
            bad += 1
    check(bad == 0, "round-trip: " + String(bad) + " disagreements")


def _test_agrees_with_python() raises:
    """3000 random timestamps, formatted both ways.

    This is the test that would have caught an off-by-one in the
    calendar that no hand-written example happened to cross — the
    year-2000 case, the century rule, a month boundary at a leap day.
    """
    var utils = Python.import_module("email.utils")
    var random = Python.import_module("random")
    random.seed(20260916)
    var bad = 0
    var sample = ""
    for _ in range(3000):
        var seconds = Int(py=Python.int(random.randint(0, 4102444800)))
        var mine = http_date(seconds)
        var theirs = String(
            py=Python.str(
                utils.formatdate(PythonObject(seconds), usegmt=True)
            )
        )
        if mine != theirs:
            bad += 1
            if bad == 1:
                sample = "first mismatch at " + String(seconds) + ": " + mine + " vs " + theirs
    check(bad == 0, "cross-check: " + String(bad) + " of 3000 differ. " + sample)


# ── Main ───────────────────────────────────────────────────────────


def main() raises:
    _test_formats_the_rfc_example()
    _test_epoch_and_weekday()
    _test_leap_years()
    _test_out_of_range_is_absent_not_wrong()
    _test_month_name_case_insensitive()
    _test_rejects_what_is_not_a_date()
    _test_accepts_the_lenient_things()
    _test_two_digit_years()
    _test_boundary_letters_and_padding()
    _test_round_trips()
    _test_agrees_with_python()
    print("httpdate: all passed")
