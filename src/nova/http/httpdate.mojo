"""HTTP dates — the one date format RFC 9110 allows on the wire.

:func:`http_date` formats Unix seconds as an IMF-fixdate
(``Sun, 06 Nov 1994 08:49:37 GMT``); :func:`parse_http_date` reads any of
the three formats a sender is allowed to use. Both are pure integer
arithmetic over the proleptic Gregorian calendar — no locale, no Python
hop, no syscall — because this runs per request on the static path.

Three things worth knowing before touching the arithmetic:

* The calendar conversion is Howard Hinnant's ``civil_from_days`` /
  ``days_from_civil``, which is exact for every date a four-digit year
  can express and has no month-length table to get wrong.
* **One-second resolution is the format's ceiling, not a shortcut.**
  A file rewritten twice inside the same second is indistinguishable on
  the wire, which is why ``If-Modified-Since`` is the weaker of the two
  conditional axes and why ``If-None-Match`` takes precedence over it
  (RFC 9110 §13.2.2).
* Parsing is deliberately forgiving on the way in and strict on the way
  out: all three formats are accepted (§5.6.7 requires it), ``UTC`` is
  taken for ``GMT``, and an HTTP/1.0 ``; length=N`` tail is dropped —
  but anything that is not a date yields ``-1``, never ``0``, because
  "epoch" would call every resource on the server stale.
"""

from std.collections import List


comptime _DAY_NAMES = "SunMonTueWedThuFriSat"
comptime _MONTH_NAMES = "JanFebMarAprMayJunJulAugSepOctNovDec"
comptime _SECONDS_PER_DAY = 86400
comptime _MAX_SECONDS = 253402300799
"""9999-12-31T23:59:59Z — the last second an IMF-fixdate can carry."""


# ── Formatting ──────────────────────────────────────────────────────


def _day_name(i: Int) -> String:
    """Three-letter English day name for weekday index *i* (0 = Sunday)."""
    return String(_DAY_NAMES[byte=i * 3:i * 3 + 3])


def _month_name(i: Int) -> String:
    """Three-letter English month name for *i* (0 = January)."""
    return String(_MONTH_NAMES[byte=i * 3:i * 3 + 3])


def _two_digits(n: Int) -> String:
    """*n* zero-padded to two digits (0–99)."""
    if n < 10:
        return "0" + String(n)
    return String(n)


def _four_digits(n: Int) -> String:
    """*n* zero-padded to four digits (0–9999)."""
    if n < 10:
        return "000" + String(n)
    if n < 100:
        return "00" + String(n)
    if n < 1000:
        return "0" + String(n)
    return String(n)


def http_date(seconds: Int) -> String:
    """Format Unix *seconds* as an IMF-fixdate (RFC 9110 §5.6.7).

    For example::

        Sun, 06 Nov 1994 08:49:37 GMT

    Returns an empty string for a value the format cannot carry —
    negative, or past the last second of year 9999 — so a caller can
    skip the header instead of publishing something that is not a date.
    """
    if seconds < 0 or seconds > _MAX_SECONDS:
        return ""
    var days = seconds // _SECONDS_PER_DAY
    var rem = seconds - days * _SECONDS_PER_DAY
    var hour = rem // 3600
    var minute = (rem - hour * 3600) // 60
    var second = rem - hour * 3600 - minute * 60

    # 1970-01-01 was a Thursday, and the weekday never skips: no calendar
    # arithmetic, just an offset that has not moved since the epoch.
    var weekday = (days + 4) % 7

    # civil_from_days — Howard Hinnant's algorithm.
    var z = days + 719468
    var era = (z if z >= 0 else z - 146096) // 146097
    var doe = z - era * 146097  # [0, 146096]
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)  # [0, 365]
    var mp = (5 * doy + 2) // 153  # [0, 11]
    var day = doy - (153 * mp + 2) // 5 + 1  # [1, 31]
    var month = mp + (3 if mp < 10 else -9)  # [1, 12]
    # The last step is the easy one to lose: the year the algorithm counts
    # starts in March, so January and February belong to the next one.
    var year = yoe + era * 400 + (1 if month <= 2 else 0)

    return (
        _day_name(weekday)
        + ", "
        + _two_digits(day)
        + " "
        + _month_name(month - 1)
        + " "
        + _four_digits(year)
        + " "
        + _two_digits(hour)
        + ":"
        + _two_digits(minute)
        + ":"
        + _two_digits(second)
        + " GMT"
    )


# ── Parsing ─────────────────────────────────────────────────────────


def _is_leap(year: Int) -> Bool:
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0


def _days_in_month(year: Int, month: Int) -> Int:
    """Days in *month* (1–12) of *year*, so that 30 February is rejected."""
    if month == 2:
        return 29 if _is_leap(year) else 28
    if month == 4 or month == 6 or month == 9 or month == 11:
        return 30
    return 31


def _days_from_civil(year: Int, month: Int, day: Int) -> Int:
    """Days since 1970-01-01 for a Gregorian date (Hinnant, inverted).

    Works before the epoch too, which matters for parsing: a sender may
    well send a date in 1969, and "before 1970" has to compare as older
    rather than being rejected.
    """
    var y = year - (1 if month <= 2 else 0)
    var era = (y if y >= 0 else y - 399) // 400
    var yoe = y - era * 400  # [0, 399]
    var doy = (153 * (month + (-3 if month > 2 else 9)) + 2) // 5 + day - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy  # [0, 146096]
    return era * 146097 + doe - 719468


def _is_digit(c: Int) -> Bool:
    return c >= 48 and c <= 57


def _parse_uint(s: String) -> Int:
    """*s* as a non-negative integer, or ``-1`` when it is not one."""
    if s.byte_length() == 0:
        return -1
    var n = 0
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        var c = Int(p[unsafe_offset=i])
        if not _is_digit(c):
            return -1
        n = n * 10 + (c - 48)
    return n


def _month_index(name: String) -> Int:
    """A month name (any case, first three letters) → 0–11, or ``-1``."""
    if name.byte_length() < 3:
        return -1
    var p = name.unsafe_ptr()
    var c0 = Int(p[unsafe_offset=0])
    var c1 = Int(p[unsafe_offset=1])
    var c2 = Int(p[unsafe_offset=2])
    if c0 >= 97 and c0 <= 122:
        c0 -= 32
    if c1 >= 65 and c1 <= 90:
        c1 += 32
    if c2 >= 65 and c2 <= 90:
        c2 += 32
    var probe = chr(c0) + chr(c1) + chr(c2)
    for i in range(12):
        if probe == _month_name(i):
            return i
    return -1


def _parse_clock(t: String) -> Int:
    """``HH:MM:SS`` → seconds since midnight, or ``-1``.

    ``SS`` may be ``60``: RFC 9110 keeps the leap second that asctime
    allowed, and a date is not the place to be stricter than the wire.
    """
    if t.byte_length() != 8:
        return -1
    var p = t.unsafe_ptr()
    if Int(p[unsafe_offset=2]) != ord(":"):
        return -1
    if Int(p[unsafe_offset=5]) != ord(":"):
        return -1
    var hour = _parse_uint(String(t[byte=0:2]))
    var minute = _parse_uint(String(t[byte=3:5]))
    var second = _parse_uint(String(t[byte=6:8]))
    if hour < 0 or minute < 0 or second < 0:
        return -1
    if hour > 23 or minute > 59 or second > 60:
        return -1
    return hour * 3600 + minute * 60 + second


def _is_gmt(t: String) -> Bool:
    """The zone token. ``GMT`` is what the format says; ``UTC`` is what
    senders actually write."""
    if t.byte_length() != 3:
        return False
    var p = t.unsafe_ptr()
    var c0 = Int(p[unsafe_offset=0])
    var c1 = Int(p[unsafe_offset=1])
    var c2 = Int(p[unsafe_offset=2])
    if c0 >= 97 and c0 <= 122:
        c0 -= 32
    if c1 >= 97 and c1 <= 122:
        c1 -= 32
    if c2 >= 97 and c2 <= 122:
        c2 -= 32
    var zone = chr(c0) + chr(c1) + chr(c2)
    return zone == "GMT" or zone == "UTC"


def _split_spaces(value: String) -> List[String]:
    """Split on runs of spaces, discarding the empties between them.

    asctime pads a single-digit day with two spaces (``Nov  6``), so the
    split has to collapse runs rather than emit blanks.
    """
    var out = List[String]()
    var n = value.byte_length()
    var p = value.unsafe_ptr()
    var start = -1
    for i in range(n + 1):
        var space = True
        if i < n:
            var c = Int(p[unsafe_offset=i])
            space = c == 32 or (c >= 9 and c <= 13)
        if space:
            if start >= 0:
                out.append(String(value[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    return out^


def _strip_tail(value: String) -> String:
    """Drop an HTTP/1.0 ``; length=N`` tail (and anything after a ``;``).

    Fifteen years of clients still send it on ``If-Modified-Since``, and
    the length was never part of the date.
    """
    var n = value.byte_length()
    var p = value.unsafe_ptr()
    for i in range(n):
        if Int(p[unsafe_offset=i]) == ord(";"):
            return String(value[byte=0:i])
    return value


def _seconds_from(year: Int, month: Int, day: Int, clock: Int) -> Int:
    """Assemble a parsed date, or ``-1`` if the parts are not a date.

    Keeping the checks in one place is what stops a branch from growing
    its own idea of what is valid (a month out of range, 30 February).
    """
    if day < 1 or month < 0 or year < 1 or clock < 0:
        return -1
    if day > _days_in_month(year, month + 1):
        return -1
    return _days_from_civil(year, month + 1, day) * _SECONDS_PER_DAY + clock


def parse_http_date(value: String) -> Int:
    """Parse an HTTP-date into Unix seconds, or ``-1`` if it is not one.

    All three RFC 9110 §5.6.7 formats are accepted, because a recipient
    MUST accept all three::

        Sun, 06 Nov 1994 08:49:37 GMT    IMF-fixdate (preferred)
        Sunday, 06-Nov-94 08:49:37 GMT   RFC 850 (obsolete)
        Sun Nov  6 08:49:37 1994         asctime (obsolete)

    ``-1`` rather than ``0`` for a value that is not a date: an
    unparseable conditional has to be *ignored* (§13.2.2), and reading
    it as the epoch would answer "modified" for everything.
    """
    var parts = _split_spaces(_strip_tail(value))
    var n = len(parts)

    if n == 6:
        # IMF-fixdate: Sun, 06 Nov 1994 08:49:37 GMT
        if not _is_gmt(parts[5]):
            return -1
        return _seconds_from(
            _parse_uint(parts[3]),
            _month_index(parts[2]),
            _parse_uint(parts[1]),
            _parse_clock(parts[4]),
        )

    if n == 4:
        # RFC 850: Sunday, 06-Nov-94 08:49:37 GMT
        if not _is_gmt(parts[3]):
            return -1
        var d = parts[1]
        if d.byte_length() != 9:
            return -1
        if Int(d.unsafe_ptr()[unsafe_offset=2]) != ord("-"):
            return -1
        if Int(d.unsafe_ptr()[unsafe_offset=6]) != ord("-"):
            return -1
        var two_digit_year = _parse_uint(String(d[byte=7:9]))
        if two_digit_year < 0:
            return -1
        # The 70 cut is what every implementation settled on: two-digit
        # years below it are 20xx, the rest 19xx.
        var year = 1900 + two_digit_year if two_digit_year >= 70 else 2000 + two_digit_year
        return _seconds_from(
            year,
            _month_index(String(d[byte=3:6])),
            _parse_uint(String(d[byte=0:2])),
            _parse_clock(parts[2]),
        )

    if n == 5:
        # asctime: Sun Nov  6 08:49:37 1994
        return _seconds_from(
            _parse_uint(parts[4]),
            _month_index(parts[1]),
            _parse_uint(parts[2]),
            _parse_clock(parts[3]),
        )

    return -1
