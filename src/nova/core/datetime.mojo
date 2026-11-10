"""Python-``datetime``-shaped timestamps without the module round-trip.

The task broker, task history, and the A2A store only used the
``datetime`` module for two things: rendering ``isoformat()`` strings
and diffing two of them back into milliseconds.  This module
replicates exactly those shapes:

* ``now_utc_isoformat()`` — ``YYYY-MM-DDTHH:MM:SS[.ffffff]+00:00``,
  byte-identical to ``datetime.now(timezone.utc).isoformat()`` (the
  fractional part is omitted when the microsecond field is zero,
  exactly like CPython does)
* ``now_local_isoformat_naive()`` — ``YYYY-MM-DDTHH:MM:SS[.ffffff]``,
  matching naive ``datetime.now().isoformat()`` via ``localtime_r``
* ``iso_diff_ms(a, b)`` — milliseconds from *a* to *b*, replacing
  ``fromisoformat`` subtraction

Civil decomposition shares flare's ``unix_seconds_to_civil`` (the
same Howard Hinnant identity as ``nova.core.clock``); the inverse
days-from-civil arithmetic below is the standard counterpart of that
identity.
"""

from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation

from flare.runtime.date_cache import unix_seconds_to_civil


def _pad2(v: Int) -> String:
    """Zero-pad *v* to two digits (caller guarantees 0 <= v <= 99)."""
    if v < 10:
        return "0" + String(v)
    return String(v)


def _pad6(v: Int) -> String:
    """Zero-pad *v* to six digits (caller guarantees 0 <= v <= 999999)."""
    if v < 10:
        return "00000" + String(v)
    if v < 100:
        return "0000" + String(v)
    if v < 1000:
        return "000" + String(v)
    if v < 10000:
        return "00" + String(v)
    if v < 100000:
        return "0" + String(v)
    return String(v)


def _days_from_civil(y: Int, m: Int, d: Int) -> Int:
    """Howard Hinnant's ``days_from_civil`` (proleptic Gregorian).

    Inverse of the ``unix_seconds_to_civil`` identity flare exports.
    """
    var yy = y - (1 if m <= 2 else 0)
    var era = (yy if yy >= 0 else yy - 399) // 400
    var yoe = yy - era * 400
    var mp = (m + 9) % 12  # March = 0
    var doy = (153 * mp + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def now_utc_isoformat() raises -> String:
    """Current UTC time as ``datetime.now(timezone.utc).isoformat()``.

    Fractional microseconds are emitted as ``.ffffff`` unless zero
    (CPython omits the field for exact seconds); the timezone suffix
    is always ``+00:00``, never ``Z`` — matching CPython byte-for-byte
    keeps task-history records readable by both old and new builds.

    Raises:
        Error: If ``clock_gettime`` fails (never observed in practice).
    """
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    var nsec: Int64 = 0
    for i in range(8):
        nsec |= Int64(Int((buf.unsafe_offset(8 + i)).unsafe_load())) << Int64(8 * i)
    if Int(rc) != 0:
        raise Error("datetime: clock_gettime(CLOCK_REALTIME) failed")
    var us = Int(nsec) // 1000
    var ct = unix_seconds_to_civil(Int(sec))
    var out = (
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
    )
    if us > 0:
        out += "." + _pad6(us)
    return out + "+00:00"


def _read_int32(buf: Pointer[UInt8, MutUntrackedOrigin], off: Int) -> Int:
    """Read a little-endian ``int32`` at byte offset *off*."""
    var v: Int64 = 0
    for i in range(4):
        v |= Int64(Int((buf.unsafe_offset(off + i)).unsafe_load())) << Int64(8 * i)
    return Int(v)


def now_local_isoformat_naive() raises -> String:
    """Current local time as naive ``datetime.now().isoformat()``.

    The A2A wire format uses naive local timestamps; ``localtime_r``
    applies the same TZ database CPython consults, so both sides
    agree within the same process lifetime.  Fractional microseconds
    follow CPython's emit-unless-zero rule; no timezone suffix.

    Raises:
        Error: If ``localtime_r`` fails (returns NULL).
    """
    var sec = _realtime_seconds()
    var tbuf = stack_allocation[8, UInt8]()
    var tptr = tbuf.unsafe_bitcast[Int64]()
    tptr.unsafe_write(copy=Int64(sec))
    var tm = stack_allocation[64, UInt8]()
    for i in range(64):
        (tm.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    var rc = external_call["localtime_r", UInt64](
        tbuf.unsafe_bitcast[NoneType](), tm.unsafe_bitcast[NoneType]()
    )
    if rc == 0:
        raise Error("datetime: localtime_r failed")
    var year = _read_int32(tm, 20) + 1900
    var month = _read_int32(tm, 16) + 1
    var day = _read_int32(tm, 12)
    var hour = _read_int32(tm, 8)
    var minute = _read_int32(tm, 4)
    var second = _read_int32(tm, 0)
    var us = (_realtime_ns() % 1_000_000_000) // 1000
    var out = (
        String(year)
        + "-"
        + _pad2(month)
        + "-"
        + _pad2(day)
        + "T"
        + _pad2(hour)
        + ":"
        + _pad2(minute)
        + ":"
        + _pad2(second)
    )
    if us > 0:
        out += "." + _pad6(us)
    return out


def _realtime_seconds() raises -> Int:
    """Current ``CLOCK_REALTIME`` seconds (shared scratch read)."""
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    if Int(rc) != 0:
        raise Error("datetime: clock_gettime(CLOCK_REALTIME) failed")
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    return Int(sec)


def _realtime_ns() raises -> Int:
    """Current ``CLOCK_REALTIME`` nanoseconds (shared scratch read)."""
    var buf = stack_allocation[16, UInt8]()
    for i in range(16):
        (buf.unsafe_offset(i)).unsafe_write(copy=UInt8(0))
    var rc = external_call["clock_gettime", c_int](
        c_int(0), buf.unsafe_bitcast[NoneType]()
    )
    if Int(rc) != 0:
        raise Error("datetime: clock_gettime(CLOCK_REALTIME) failed")
    var sec: Int64 = 0
    for i in range(8):
        sec |= Int64(Int((buf.unsafe_offset(i)).unsafe_load())) << Int64(8 * i)
    var nsec: Int64 = 0
    for i in range(8):
        nsec |= Int64(Int((buf.unsafe_offset(8 + i)).unsafe_load())) << Int64(8 * i)
    return Int(sec) * 1_000_000_000 + Int(nsec)


def _digits(s: String, a: Int, b: Int) raises -> Int:
    """Parse ``s[a:b]`` as a decimal integer (positions are byte offsets)."""
    if b > s.byte_length():
        raise Error("datetime: truncated timestamp '" + s + "'")
    return Int(s[byte=a:b])


def _parse_iso_ms(s: String) raises -> Int:
    """Parse an ISO-8601 timestamp into Unix epoch milliseconds.

    Accepts the shapes this module and CPython ``isoformat()`` emit:
    ``YYYY-MM-DDTHH:MM:SS``, optional ``.ffffff``, optional ``Z`` /
    ``+00:00`` suffix.  Only the local-UTC family is accepted — task
    timestamps are always produced on the host that consumes them.

    Raises:
        Error: If *s* does not match the expected shape.
    """
    if s.byte_length() < 19:
        raise Error("datetime: cannot parse '" + s + "'")
    var year = _digits(s, 0, 4)
    if (
        String(s[byte=4:5]) != "-"
        or String(s[byte=7:8]) != "-"
        or String(s[byte=13:14]) != ":"
        or String(s[byte=16:17]) != ":"
    ):
        raise Error("datetime: cannot parse '" + s + "'")
    var month = _digits(s, 5, 7)
    var day = _digits(s, 8, 10)
    if String(s[byte=10:11]) != "T":
        raise Error("datetime: cannot parse '" + s + "'")
    var hour = _digits(s, 11, 13)
    var minute = _digits(s, 14, 16)
    var second = _digits(s, 17, 19)
    var ms = 0
    var pos = 19
    var n = s.byte_length()
    if pos < n and String(s[byte=pos:pos+1]) == ".":
        var frac_end = pos + 1
        while frac_end < n:
            var c = String(s[byte=frac_end:frac_end+1])
            if c >= "0" and c <= "9":
                frac_end += 1
            else:
                break
        var frac_len = frac_end - (pos + 1)
        if frac_len == 0:
            raise Error("datetime: cannot parse '" + s + "'")
        # 取前 3 位为毫秒（Python 端微秒差值四舍五入过，这里截断到毫秒
        # 粒度——时长断言以毫秒为单位）
        var frac = _digits(s, pos + 1, pos + 1 + (frac_len if frac_len < 3 else 3))
        if frac_len < 3:
            frac *= 10 ** (3 - frac_len)
        ms = frac
        pos = frac_end
    if pos < n:
        var suffix = String(s[byte=pos:n])
        if suffix != "Z" and suffix != "+00:00":
            raise Error("datetime: unsupported offset '" + suffix + "'")
    # Calendar validation: days_from_civil is pure arithmetic and rolls
    # out-of-range components silently (2020-13-01 became 2021-01-01,
    # 1900-02-29 became 1900-03-01), while CPython's fromisoformat
    # rejects them.  A wrong-by-a-month duration computed from task
    # timestamps is silent data corruption, so reject like fromisoformat.
    if month < 1 or month > 12:
        raise Error("datetime: month out of range in '" + s + "'")
    var leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0
    var dim = List[Int]()
    dim.append(31)
    dim.append(29 if leap else 28)
    dim.append(31)
    dim.append(30)
    dim.append(31)
    dim.append(30)
    dim.append(31)
    dim.append(31)
    dim.append(30)
    dim.append(31)
    dim.append(30)
    dim.append(31)
    if day < 1 or day > dim[month - 1]:
        raise Error("datetime: day out of range in '" + s + "'")
    var days = _days_from_civil(year, month, day)
    return (
        days * 86_400_000
        + hour * 3_600_000
        + minute * 60_000
        + second * 1000
        + ms
    )


def iso_diff_ms(a: String, b: String) raises -> Int:
    """Milliseconds from timestamp *a* to timestamp *b*.

    Replaces ``fromisoformat`` subtraction + ``total_seconds()`` in
    ``TaskHistory._compute_duration``.

    Raises:
        Error: If either timestamp cannot be parsed.
    """
    return _parse_iso_ms(b) - _parse_iso_ms(a)
