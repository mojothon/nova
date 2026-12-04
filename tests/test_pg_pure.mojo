"""Regression net for the pure-logic half of ``nova.orm.pg``.

The package is ~5.9k lines of libpq FFI and had **zero** test references:
no test file imported ``nova.orm.pg`` at all.  The FFI half needs a live
server, but the encoding / config / builder layers are pure functions
and carry real risk -- a wrong conninfo escape breaks every password
containing a quote or a control byte, silently.

Covers:

* ``ConnectionConfig`` -- conninfo quoting/escaping over libpq's
  ``isspace()`` set (space, tab, newline, CR, FF, VT) plus a single
  quote and a backslash; extra-key dedupe and ordering.
* ``text`` -- encode/decode round trips for the types that have a
  canonical text form (bool, integer, float, bytea, date, time,
  timestamp, timestamptz).
* ``Params`` -- chainable builder, OID/null bookkeeping.
"""

from std.math import isnan
from std.memory import ArcPointer

from nova.orm.pg.config import (
    ConnectionConfig,
    _escape_conninfo_value,
    _needs_quoting,
)
from nova.orm.pg._ffi import (
    PG_DIAG_SQLSTATE,
    PGRES_TUPLES_OK,
    _c_string,
    _cstr_to_string,
)
from nova.orm.pg._ffi import (
    CONNECTION_BAD,
    PGRES_FATAL_ERROR,
    PQTRANS_UNKNOWN,
    _param_arrays,
    libpq,
)
from nova.orm.pg.connection import (
    Connection,
    _ConnCell,
    _affected_rows,
    _open_conn,
    _quote_ident,
    _result_error,
    _trim,
    _bind,
)
from nova.orm.pg.params import Params
from nova.orm.pg.result import Row, _Columns

from nova.orm.pg.sqlstate import (
    PostgresError,
    _SQL_DISPLAY_LIMIT,
    _display_sql,
    sqlstate_class,
    sqlstate_of,
    is_connection_error,
    is_deadlock,
    is_integrity_violation,
    is_retryable,
    is_serialization_failure,
    is_unique_violation,
)
from nova.orm.pg.text import (
    OID_BOOL,
    OID_BYTEA,
    OID_DATE,
    OID_FLOAT4,
    OID_FLOAT8,
    OID_INT2,
    OID_INT4,
    OID_INT8,
    OID_JSON,
    OID_BPCHAR,
    OID_JSONB,
    OID_VARCHAR,
    OID_NUMERIC,
    OID_TEXT,
    OID_TIME,
    OID_TIMESTAMP,
    OID_TIMESTAMPTZ,
    OID_UUID,
    decode_bool,
    decode_bytea,
    decode_date,
    decode_float64,
    decode_int16,
    decode_int32,
    decode_int64,
    decode_time,
    decode_timestamp,
    decode_timestamptz,
    _format_date,
    encode_bool,
    encode_bytea,
    encode_date,
    decode_float32,
    encode_float32,
    encode_float64,
    encode_int16,
    encode_int32,
    encode_int64,
    encode_time,
    encode_timestamp,
    encode_timestamptz,
    decode_text,
    is_infinite,
    is_text_oid,
    oid_name,
)
from nova.testing.check import check


# ── conninfo quoting ──────────────────────────────────────────────


def case_quoting_needs() raises:
    """``_needs_quoting`` must cover libpq's whole isspace() set.

    libpq terminates an unquoted value at any ``isspace()`` byte, so a
    value holding CR (a password pasted from a CRLF file), FF or VT
    needs quoting just as much as one holding a plain space.
    """
    check(not _needs_quoting("localhost"), "bare host quotes nothing")
    for byte, name in [
        (" ", "space"),
        ("\t", "tab"),
        ("\n", "newline"),
        ("\r", "carriage return"),
        ("\x0b", "vertical tab"),
        ("\x0c", "form feed"),
        ("'", "single quote"),
        ("\\", "backslash"),
    ]:
        var value = "a" + byte + "b"
        check(
            _needs_quoting(value),
            "a value containing " + name + " must be quoted",
        )
    check(_needs_quoting(""), "empty value must be quoted")


def case_escape_is_reversible() raises:
    """Quoted values escape ``'`` and ``\\``; the result is single-quoted."""
    check(_escape_conninfo_value("plain") == "plain", "plain stays bare")
    check(
        _escape_conninfo_value("a b") == "'a b'",
        "space: got " + _escape_conninfo_value("a b"),
    )
    check(
        _escape_conninfo_value("a'b") == "'a\\'b'",
        "quote: got " + _escape_conninfo_value("a'b"),
    )
    check(
        _escape_conninfo_value("a\\b") == "'a\\\\b'",
        "backslash: got " + _escape_conninfo_value("a\\b"),
    )
    check(_escape_conninfo_value("") == "''", "empty becomes ''")
    # A CR inside a quoted value needs no extra escaping beyond quoting
    # itself: libpq treats the quoted bytes verbatim.
    check(
        _escape_conninfo_value("a\rb") == "'a\rb'",
        "CR value must be quoted, got " + _escape_conninfo_value("a\rb"),
    )


def case_conninfo_escapes_password() raises:
    """A password with a quote and a space cannot break the conninfo."""
    var cfg = ConnectionConfig(
        host="db.internal",
        port=6543,
        dbname="app",
        user="svc",
        password="p a'ss",
    )
    var s = cfg.to_conninfo()
    check(
        s.find("password='p a\\'ss'") >= 0,
        "escaped password in conninfo: " + s,
    )
    check(s.find("host=db.internal") >= 0, "bare host: " + s)
    check(s.find("port=6543") >= 0, "port rendered: " + s)


def case_conninfo_omits_empty_fields() raises:
    """Empty dbname/user/password are omitted; ordering stays stable."""
    var cfg = ConnectionConfig()
    var s = cfg.to_conninfo()
    check(s.find("dbname=") < 0, "no dbname when empty: " + s)
    check(s.find("user=") < 0, "no user when empty: " + s)
    check(s.find("password=") < 0, "no password when empty: " + s)
    check(
        s.find("host=localhost port=5432") == 0,
        "stable prefix: " + s,
    )


def case_extra_keys_dedupe_and_order() raises:
    """``set()`` replaces in place and keeps first-set order."""
    var cfg = ConnectionConfig()
    cfg.set("options", "-c search_path=app")
    cfg.set("target_session_attrs", "read-write")
    cfg.set("options", "-c search_path=other")
    var s = cfg.to_conninfo()
    check(
        s.find("options='-c search_path=other'") >= 0,
        "re-set key keeps the new value: " + s,
    )
    check(
        s.find("options='-c search_path=app'") < 0,
        "old value must be gone: " + s,
    )
    var first = s.find("options=")
    var second = s.find("target_session_attrs=")
    check(first < second, "first-set order preserved: " + s)
    check(
        s.find("options=", first + 1) < 0,
        "the re-set key appears exactly once: " + s,
    )


def case_defaults_render_and_extra_values_escape() raises:
    """The untyped defaults land verbatim, and an extra value that
    needs quoting is escaped by the same rule as typed fields."""
    var cfg = ConnectionConfig()
    var s = cfg.to_conninfo()
    check(
        s.find(" application_name=postgres.mojo") > 0,
        "default application name: " + s,
    )
    check(s.find(" sslmode=prefer") > 0, "default sslmode: " + s)
    check(
        s.find(" connect_timeout=10") > 0,
        "default connect timeout: " + s,
    )

    var cfg2 = ConnectionConfig()
    cfg2.set("options", "a'b")
    var s2 = cfg2.to_conninfo()
    check(
        s2.find("options='a\\'b'") >= 0,
        "extra values escape like typed ones: " + s2,
    )


# ── text codecs ───────────────────────────────────────────────────


def case_bool_roundtrip() raises:
    check(encode_bool(True) == "t", "True encodes to t")
    check(encode_bool(False) == "f", "False encodes to f")
    check(decode_bool("t"), "t decodes true")
    check(not decode_bool("f"), "f decodes false")
    check(decode_bool("true"), "COPY CSV true accepted")
    check(not decode_bool("false"), "COPY CSV false accepted")
    var raised2 = False
    var bool_err = ""
    try:
        var _ = decode_bool("yes")
    except e:
        raised2 = True
        bool_err = String(e)
    check(raised2, "invalid bool text must raise")
    check(bool_err.find("postgres.text: invalid bool text") >= 0,
        "the bool rejection names the rule: " + bool_err)


def case_integer_roundtrip_and_bounds() raises:
    check(encode_int64(Int64(-9223372036854775807 - 1)) == "-9223372036854775808",
          "int8 min text")
    check(decode_int64("-9223372036854775808") == Int64.MIN, "int8 min back")
    check(decode_int64("9223372036854775807") == Int64.MAX, "int8 max")
    check(encode_int16(Int16(-32768)) == "-32768", "int2 min text")
    check(decode_int16("32767") == Int16.MAX, "int2 max bound")
    check(decode_int32("2147483647") == Int32.MAX, "int4 max")
    var raised = False
    try:
        var _ = decode_int16("40000")
    except:
        raised = True
    check(raised, "int2 overflow must raise")
    var raised2 = False
    try:
        var _ = decode_int64("12x")
    except:
        raised2 = True
    check(raised2, "trailing garbage must raise")
    # A value beyond UInt64 makes the accumulator wrap: 2**64 + 1 mod
    # 2**64 reads back as 1, so a parser that loses the per-digit
    # overflow guard answers 1 instead of raising.  max_pos (i64) can
    # never see the true value, only the wrapped one.
    var raised3 = False
    try:
        var _ = decode_int64("18446744073709551617")
    except:
        raised3 = True
    check(raised3, "a u64-wrapping int8 must raise")
    var raised4 = False
    try:
        var _ = decode_int32("18446744073709551617")
    except:
        raised4 = True
    check(raised4, "a u64-wrapping int4 must raise")


def case_float_specials() raises:
    check(encode_float64(Float64(1.5)) == "1.5", "plain float")
    check(decode_float64("1.5") == Float64(1.5), "plain float back")
    var inf = Float64(1.7976931348623157e308) * Float64(2.0)
    check(encode_float64(inf) == "Infinity", "inf spelling")
    check(decode_float64("Infinity") == inf, "inf reads")
    check(encode_float64(-inf) == "-Infinity", "-inf spelling")
    var nan = decode_float64("NaN")
    # IEEE 754: NaN is never equal to itself.
    check(nan != nan, "NaN reads as NaN")


def case_bytea_roundtrip() raises:
    var empty = List[UInt8]()
    var enc_empty = encode_bytea(Span(empty))
    check(enc_empty == "\\x", "empty bytea is \\x, got " + enc_empty)
    var back_empty = decode_bytea(enc_empty)
    check(len(back_empty) == 0, "empty bytea roundtrip")

    var raw = List[UInt8]()
    raw.append(UInt8(0))
    raw.append(UInt8(255))
    raw.append(UInt8(65))
    var enc = encode_bytea(Span(raw))
    check(enc == "\\x00ff41", "hex spelling, got " + enc)
    var back = decode_bytea(enc)
    check(len(back) == 3, "bytea length roundtrip")
    check(back[0] == UInt8(0) and back[1] == UInt8(255) and back[2] == UInt8(65),
          "bytea bytes roundtrip")


def case_bytea_formats() raises:
    # The two wire formats and the odd-length guard: hex is the server
    # default, escape is the legacy form legacy clients can still send.
    var back_hex = decode_bytea("\\x48656c6c6f")
    check(
        len(back_hex) == 5 and back_hex[0] == UInt8(72)
        and back_hex[4] == UInt8(111),
        "hex decode: Hello",
    )
    var raised = False
    try:
        var _ = decode_bytea("\\xabc")
    except:
        raised = True
    check(raised, "odd-length hex must raise, not half-decode")

    var back_esc = decode_bytea("a\\101\\134z")
    check(
        len(back_esc) == 4 and back_esc[0] == UInt8(97)
        and back_esc[1] == UInt8(65) and back_esc[2] == UInt8(92)
        and back_esc[3] == UInt8(122),
        "escape decode: literal, \\101 octal, \\\\ literal backslash",
    )
    var esc_backslash = decode_bytea("\\\\")
    check(len(esc_backslash) == 1 and esc_backslash[0] == UInt8(92),
          "escape: \\\\ is one literal backslash byte")
    raised = False
    try:
        var _ = decode_bytea("a\\9z")
    except:
        raised = True
    check(raised, "a backslash that is neither \\\\ nor \\ooo must raise")


def case_date_roundtrip() raises:
    check(encode_date(Int32(0)) == "1970-01-01", "epoch date")
    check(decode_date("1970-01-01") == Int32(0), "epoch date back")
    # 2026-11-09 is 20766 days after the epoch (14 leap years in the
    # 56 whole years 1970..2025, plus 312 days into 2026).
    check(decode_date("2026-11-09") == Int32(20766),
          "decode 2026-11-09, got " + String(decode_date("2026-11-09")))
    check(encode_date(Int32(20766)) == "2026-11-09", "encode 2026-11-09")
    check(decode_date("1969-12-31") == Int32(-1), "day before epoch")
    # The leap-century boundary sits inside the FIRST era divergence
    # window of the 400-year civil calendar (z 730480..730484): 2000-02-29
    # is day 11016, and a mutant era divisor (146096) puts that z in the
    # NEXT era, computing doe = -1 and garbage month/day.
    check(decode_date("2000-02-29") == Int32(11016),
          "decode the leap-century day, got " + String(decode_date("2000-02-29")))
    check(encode_date(Int32(11016)) == "2000-02-29", "encode the leap-century day")
    check(decode_date("2000-02-28") == Int32(11015),
          "the day before it is still in the window")
    check(encode_date(Int32(-1)) == "1969-12-31", "encode day before epoch")
    var raised = False
    try:
        var _ = decode_date("infinity")
    except:
        raised = True
    check(raised, "infinite date reads via raw text, not epoch")


def case_time_and_timestamp_roundtrip() raises:
    check(encode_time(Int64(0)) == "00:00:00.000000", "midnight")
    check(decode_time("00:00:00") == Int64(0), "midnight back")
    var micros = (
        Int64(12) * 3600 * 1_000_000 + Int64(34) * 60 * 1_000_000 + Int64(56) * 1_000_000
        + Int64(789012)
    )
    var enc = encode_time(micros)
    check(enc == "12:34:56.789012", "time with micros, got " + enc)
    check(decode_time(enc) == micros, "time roundtrip")

    var ts = Int64(0)
    check(encode_timestamp(ts) == "1970-01-01 00:00:00.000000", "epoch ts")
    check(decode_timestamp("1970-01-01 00:00:00") == Int64(0), "epoch ts back")
    # Negative micros: one second before the epoch.
    check(
        encode_timestamp(Int64(-1_000_000)) == "1969-12-31 23:59:59.000000",
        "negative ts, got " + encode_timestamp(Int64(-1_000_000)),
    )
    check(
        decode_timestamp("1969-12-31 23:59:59") == Int64(-1_000_000),
        "negative ts back",
    )


def case_timestamp_year_span() raises:
    # A non-epoch date pins the civil-conversion math in both
    # directions: 2026-11-09 is 20766 days after the epoch (same
    # anchor as case_date_roundtrip).
    var want = (
        Int64(20766) * 86_400_000_000
        + Int64(12) * 3_600_000_000
        + Int64(34) * 60_000_000
        + Int64(56) * 1_000_000
    )
    check(
        decode_timestamp("2026-11-09 12:34:56") == want,
        "decode a 2026 timestamp, got "
        + String(decode_timestamp("2026-11-09 12:34:56")),
    )
    check(
        encode_timestamp(want) == "2026-11-09 12:34:56.000000",
        "encode it back, got " + encode_timestamp(want),
    )


def case_timestamptz_offset_math() raises:
    """A +02 offset moves UTC two hours earlier."""
    # 1970-01-01 02:00:00+02 == 1970-01-01 00:00:00 UTC == 0.
    check(
        decode_timestamptz("1970-01-01 02:00:00+02") == Int64(0),
        "positive offset",
    )
    # 1969-12-31 22:00:00-02 == 1970-01-01 00:00:00 UTC == 0.
    check(
        decode_timestamptz("1969-12-31 22:00:00-02") == Int64(0),
        "negative offset",
    )
    check(
        encode_timestamptz(Int64(0)) == "1970-01-01 00:00:00.000000+00",
        "encode utc suffix",
    )





# ── Row / column metadata ─────────────────────────────────────────


def _sample_row() raises -> Row:
    """Four columns: int8 id, text name, nullable text note, empty text."""
    var names = List[String]()
    names.append("id")
    names.append("name")
    names.append("note")
    names.append("blank")
    var oids = List[UInt32]()
    oids.append(OID_INT8)
    oids.append(OID_TEXT)
    oids.append(OID_TEXT)
    oids.append(OID_TEXT)
    var values = List[String]()
    values.append("7")
    values.append("ada")
    values.append("")
    values.append("")
    var nulls = List[Bool]()
    nulls.append(False)
    nulls.append(False)
    nulls.append(True)
    nulls.append(False)
    var cols = ArcPointer(_Columns(names^, oids^))
    return Row(values^, nulls^, cols)


def case_timestamptz_offset_forms() raises:
    # Sub-hour zones arrive as +HH:MM or +HH:MM:SS; a wrong component
    # weight or a dropped one silently shifts the instant.  Garbage
    # after the offset must raise, not parse partially.
    check(
        decode_timestamptz("1970-01-01 03:30:00+02:30") == Int64(3_600_000_000),
        "minute component of the offset",
    )
    check(
        decode_timestamptz("1970-01-01 03:30:30+02:29:30") == Int64(3_660_000_000),
        "second component of the offset",
    )
    var raised = False
    try:
        var _ = decode_timestamptz("1970-01-01 00:00:00+")
    except:
        raised = True
    check(raised, "a sign with no digits must raise")
    raised = False
    try:
        var _ = decode_timestamptz("1970-01-01 00:00:00+00x")
    except:
        raised = True
    check(raised, "trailing garbage after the offset must raise")
    raised = False
    try:
        var _ = decode_timestamptz("1970-01-01 00:00:00 00")
    except:
        raised = True
    check(raised, "a missing sign must raise, not parse as local")


def case_datetime_bounds_reject() raises:
    # Every range guard on the wire-format parsers: months 1-12, days
    # 1-31, hours 0-23, minutes/seconds 0-59, fraction at most 6 digits.
    # A dropped guard turns wire garbage into a wrong instant instead
    # of an error.
    var bad_dates = List[String]()
    bad_dates.append("2026-13-01")
    bad_dates.append("2026-00-10")
    bad_dates.append("2026-11-00")
    bad_dates.append("2026-11-32")
    for bad in bad_dates:
        var raised = False
        try:
            var _ = decode_timestamp(bad + " 00:00:00")
        except:
            raised = True
        check(raised, "date out of range must raise: " + bad)

    var bad_times = List[String]()
    bad_times.append("24:00:00")
    bad_times.append("00:60:00")
    bad_times.append("00:00:60")
    for bad in bad_times:
        var raised = False
        try:
            var _ = decode_timestamp("2026-11-09 " + bad)
        except:
            raised = True
        check(raised, "time out of range must raise: " + bad)

    check(
        decode_time("00:00:00.123456") == Int64(123456),
        "6-digit fraction is the accepted maximum",
    )
    var raised = False
    try:
        var _ = decode_time("00:00:00.1234567")
    except:
        raised = True
    check(raised, "7-digit fraction must raise, not truncate")


def case_row_shape_and_lookup() raises:
    """Index/name lookup, OIDs, and the NULL-vs-empty-string split."""
    var row = _sample_row()
    check(row.num_cols() == 4, "four columns")
    check(row.column_name(1) == "name", "column_name")
    check(row.column_index("note") == 2, "column_index by name")
    check(row.column_oid(0) == OID_INT8, "column_oid carries the type")

    check(row.int64("id") == Int64(7), "int64 decodes text")
    check(row.text("name") == "ada", "text by name")

    # libpq renders SQL NULL and the empty string identically; only the
    # NULL flag can tell them apart.
    check(row.is_null("note"), "NULL flagged")
    check(not row.is_null("blank"), "empty string is not NULL")
    check(row.text("blank") == "", "empty string reads as empty")
    check(
        row.opt_text("note").or_else("MISSING") == "MISSING",
        "NULL opt_text is None",
    )
    check(row.opt_text("name").or_else("MISSING") == "ada", "opt_text passthrough")

    # Reading a NULL cell through text() must say what to use instead.
    var note_msg = ""
    try:
        var _ = row.text("note")
    except e:
        note_msg = String(e)
    check(note_msg.find("is NULL") >= 0, "NULL error names the problem: " + note_msg)
    check(note_msg.find("opt_text") >= 0, "NULL error points at opt_text")


def case_row_rejects_bad_lookups() raises:
    """Out-of-range indexes and unknown names raise with useful text."""
    var row = _sample_row()
    var oob = ""
    try:
        var _ = row.text(9)
    except e:
        oob = String(e)
    check(oob.find("out of range") >= 0, "out of range says so: " + oob)
    check(oob.find("9") >= 0, "out of range names the index: " + oob)
    check(oob.find("column") >= 0, "the column accessor names its axis: " + oob)

    var unknown = ""
    try:
        var _ = row.column_index("nope")
    except e:
        unknown = String(e)
    check(
        unknown.find("available columns") >= 0,
        "unknown column lists the alternatives: " + unknown,
    )
    check(unknown.find("nope") >= 0, "unknown name is echoed: " + unknown)


def case_columns_listing() raises:
    """``listing`` joins names for error messages; ``index_of`` misses -1."""
    var names = List[String]()
    names.append("a")
    names.append("b")
    var oids = List[UInt32]()
    oids.append(OID_TEXT)
    oids.append(OID_TEXT)
    var cols = _Columns(names^, oids^)
    check(cols.listing() == "a, b", "listing joins with comma-space")
    check(cols.index_of("b") == 1, "index_of hit")
    check(cols.index_of("zzz") == -1, "index_of miss is -1")
    check(len(cols) == 2, "Sized len")

# ── SQLSTATE classification ───────────────────────────────────────


def case_sqlstate_extraction() raises:
    """Only the first well-shaped ``[SQLSTATE XXXXX]`` token counts."""
    check(
        sqlstate_of("connection lost [SQLSTATE 08006] during read")
        == "08006",
        "token between prose extracts",
    )
    check(
        sqlstate_of("first [SQLSTATE 40P01] then [SQLSTATE 23505]")
        == "40P01",
        "first token wins",
    )
    check(sqlstate_of("no token here") == "", "no token means empty")
    check(
        sqlstate_of("[SQLSTATE 2350] truncated") == "",
        "four-character token rejected",
    )
    check(
        sqlstate_of("[SQLSTATE 2350a] lowercase") == "",
        "lowercase byte rejected",
    )
    check(
        sqlstate_of("[SQLSTATE 235055] too long") == "",
        "six-character token rejected",
    )
    # The Error overload parses the same way.
    var err = Error("boom [SQLSTATE 23505] detail")
    check(sqlstate_of(err) == "23505", "Error overload parses too")


def case_sqlstate_class_and_predicates() raises:
    """Class grouping and the retry predicates on bare codes."""
    check(sqlstate_class("23505") == "23", "integrity class")
    check(sqlstate_class("40001") == "40", "transaction-rollback class")
    check(sqlstate_class("08006") == "08", "connection class")
    check(sqlstate_class("2") == "", "short code has no class")

    check(is_unique_violation("23505"), "unique violation")
    check(not is_unique_violation("23503"), "FK is not unique")
    check(is_integrity_violation("23505"), "23 class covers unique")
    check(is_integrity_violation("23503"), "23 class covers FK")
    check(is_integrity_violation("23514"), "23 class covers check")
    check(not is_integrity_violation("22003"), "numeric is not integrity")

    check(is_connection_error("08006"), "connection failure")
    check(is_connection_error("08001"), "unable to establish")
    check(not is_connection_error("23505"), "unique is not connection")

    check(is_serialization_failure("40001"), "serialization failure")
    check(is_deadlock("40P01"), "deadlock")
    check(is_retryable("40001"), "serialization retryable")
    check(is_retryable("40P01"), "deadlock retryable")
    check(not is_retryable("23505"), "unique violation not retryable")
    check(not is_retryable("57014"), "cancel not retryable")
    check(not is_retryable("40000"), "class-40 prefix alone is not retryable")
# ── Params builder ────────────────────────────────────────────────


def case_params_chain() raises:
    """Chainable builder keeps values/nulls/OIDs index-aligned."""
    var p = Params().text("gold").int64(Int64(7))
    p = p^.null()
    p = p^.bool(True)
    check(len(p) == 4, "four params, got " + String(len(p)))
    check(p.value(0) == "gold", "value 0")
    check(p.oid(0) == 0, "untyped .text() binds OID 0")
    check(p.value(1) == "7", "value 1")
    check(p.oid(1) == OID_INT8, "int64 OID")
    check(p.is_null(2), "null flag set")
    check(p.oid(2) == 0, "null default OID 0")
    check(p.oid(3) == OID_BOOL, "bool OID")
    check(p.value(3) == "t", "bool encodes t")


def case_params_typed_escape_hatch() raises:
    var p = Params().typed("2026-11-09", OID_DATE)
    check(p.oid(0) == OID_DATE, "explicit OID kept")
    check(p.value(0) == "2026-11-09", "explicit value kept")


def case_oid_constants() raises:
    """The OID table must match PostgreSQL's pg_type fixed OIDs."""
    check(OID_BOOL == 16, "bool oid")
    check(OID_BYTEA == 17, "bytea oid")
    check(OID_INT8 == 20, "int8 oid")
    check(OID_TEXT == 25, "text oid")
    check(OID_FLOAT8 == 701, "float8 oid")
    check(OID_DATE == 1082, "date oid")
    check(OID_TIMESTAMP == 1114, "timestamp oid")
    check(OID_TIMESTAMPTZ == 1184, "timestamptz oid")


def case_postgres_error_format_and_roundtrip() raises:
    """The formatted error is the contract with the log line, and
    `to_error()` must survive `sqlstate_of()` on the far side."""
    var e = PostgresError(
        severity="ERROR",
        sqlstate="23505",
        message="duplicate key value violates unique constraint",
        detail="Key (email)=(a@b) already exists.",
        hint="Maybe you already signed up.",
        sql="INSERT INTO users \n  (email) VALUES \r\n  ('a@b')",
    )
    var f = e.format()
    check(
        f.find("postgres [SQLSTATE 23505] duplicate key value violates unique constraint") == 0,
        "line one carries the state and the message",
    )
    check(f.find("\n  DETAIL: Key (email)=(a@b) already exists.") > 0, "the DETAIL line follows")
    check(f.find("\n  HINT: Maybe you already signed up.") > 0, "the HINT line follows")
    var sql_line = f.find("\n  SQL: ")
    check(sql_line > 0, "the SQL line is present")
    check(
        f.find("\n", sql_line + 7) < 0,
        "the SQL was collapsed to one line",
    )

    var round = sqlstate_of(e.to_error())
    check(round == "23505", "the raised error yields the state back")

    # No state → "postgres:" prefix, no SQLSTATE token for anyone to
    # mis-parse later down the log pipeline.
    var plain = PostgresError(message="connection reset").format()
    check(plain.find("postgres: connection reset") == 0, "no state keeps the plain prefix")
    check(plain.find("[SQLSTATE") < 0, "and carries no state token")

    var minimal = PostgresError(message="gone").format()
    check(minimal == "postgres: gone", "empty detail/hint/sql add no lines")

    # Struct predicates mirror the free functions on self.sqlstate.
    var p = PostgresError(sqlstate="40001")
    check(p.is_retryable(), "the struct retryable mirrors the free one")
    check(not p.is_connection_error(), "and the class check too")


def case_small_codec_family() raises:
    """The small codecs: int32, float32 pair, text identity, ts infinity.

    encode_float64\'s specials are witnessed; the Float32 sibling,
    the int32/float32 thin wrappers, the text identity decoder and
    the infinity literal matcher had no caller. is_infinite is
    case-sensitive: PostgreSQL emits lowercase, so \'Infinity\'
    (the float spelling) is NOT an unbounded timestamp.
    """
    check(encode_int32(Int32(0)) == "0", "int32 zero")
    check(encode_int32(Int32(-2147483648)) == "-2147483648",
        "int32 minimum")
    check(encode_int32(Int32(2147483647)) == "2147483647",
        "int32 maximum")

    check(encode_float32(Float32(1.5)) == "1.5", "plain float32")
    var f32inf = Float32(3.4028234663852886e38) * Float32(2.0)
    check(encode_float32(Float32(0.0) / Float32(0.0)) == "NaN", "nan spelling")
    check(encode_float32(f32inf) == "Infinity", "inf spelling")
    check(encode_float32(-f32inf) == "-Infinity", "-inf spelling")

    check(decode_float32("1.5") == Float32(1.5), "float32 parses")
    check(isnan(decode_float32("NaN")), "float32 nan parses")
    try:
        _ = decode_float32("not-a-number")
        check(False, "invalid float4 text must raise")
    except e:
        check(String(e).find("invalid float4 text: 'not-a-number'") >= 0,
            "the float4 rejection names its type: " + String(e))

    check(is_infinite("infinity") and is_infinite("-infinity"),
        "the two unbounded timestamp literals")
    check(not is_infinite("Infinity"),
        "the float spelling is NOT a timestamp infinity (case-sensitive)")
    check(not is_infinite("inf"), "the short form is not matched")

    check(decode_text("héllo") == "héllo",
        "the text decoder is an identity, bytes untouched")

def case_display_sql_cap_and_multibyte() raises:
    """The SQL line is capped in codepoints, not bytes, and the mark
    replaces what was cut."""
    var long_sql = String("")
    for _ in range(150):
        long_sql += "世界"
    var shown = _display_sql(long_sql)
    check(
        shown.byte_length() == _SQL_DISPLAY_LIMIT * 3 + 3,
        "300 multibyte codepoints cap at 200 plus the mark, got "
        + String(shown.byte_length()),
    )
    check(shown[byte=_SQL_DISPLAY_LIMIT * 3:] == "…", "the mark replaces what was cut")
    check(
        shown[byte=0:6] == "世界",
        "the surviving prefix is whole characters",
    )
    check(_display_sql("SELECT 1") == "SELECT 1", "short sql passes untouched")
    check(_display_sql("a\nb") == "a b", "newlines collapse")
    check(_display_sql("a\r\nb") == "a  b", "CRLF is two control bytes, each one space")


def case_row_typed_accessors_by_index_and_null_guards() raises:
    """The index-form typed accessors decode, NULL always raises.

    The existing cases only drove ``text``/``int64`` by *name*.  The
    index overloads are the ones every name lookup delegates to, so
    their decode paths need their own witness: bool, float32, bytea
    (round trip), numeric's literal text (trailing zeros kept), and
    the uuid/json passthroughs.  And a typed accessor on NULL raises —
    even though ``text`` on NULL already raises, each accessor owns
    its own NULL guard before its codec runs.
    """
    var names = List[String]()
    var name_texts = (
        "flag", "small", "f4", "f8", "blob", "num", "uid", "js",
    )
    names.append(name_texts[0])
    names.append(name_texts[1])
    names.append(name_texts[2])
    names.append(name_texts[3])
    names.append(name_texts[4])
    names.append(name_texts[5])
    names.append(name_texts[6])
    names.append(name_texts[7])
    var oids = List[UInt32]()
    oids.append(OID_BOOL)
    oids.append(OID_INT2)
    oids.append(OID_FLOAT4)
    oids.append(OID_FLOAT8)
    oids.append(OID_BYTEA)
    oids.append(OID_NUMERIC)
    oids.append(OID_UUID)
    oids.append(OID_JSON)
    var values = List[String]()
    values.append("true")
    values.append("-3")
    values.append("2.5")
    values.append("6.25")
    values.append("\\x010203")
    values.append("12345.678900")
    values.append("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11")
    values.append('{"a":1}')
    var nulls = List[Bool]()
    for _ in range(8):
        nulls.append(False)
    var cols = ArcPointer(_Columns(names^, oids^))
    var row = Row(values^, nulls^, cols)

    check(row.bool(0), "bool decodes t/f")
    check(row.int16(1) == Int16(-3), "int16 decodes")
    check(row.int32("small") == Int32(-3), "int32 parses whatever text is there")
    check(row.float32(2) == Float32(2.5), "float32 decodes")
    check(row.float64(3) == Float64(6.25), "float64 decodes")

    var bytes = row.bytea(4)
    check(
        len(bytes) == 3 and bytes[0] == 1 and bytes[2] == 3,
        "bytea round trips",
    )

    check(
        row.numeric(5) == "12345.678900",
        "numeric keeps the server's literal digits",
    )
    check(
        row.uuid(6) == "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "uuid passes the canonical text through",
    )
    check(row.json(7) == '{"a":1}', "json passes the text through")

    # NULL guards run before the codec, per accessor.
    var null_values = List[String]()
    var null_flag = List[Bool]()
    null_values.append("")
    null_flag.append(True)
    var one = List[String]()
    one.append("flag")
    var one_oids = List[UInt32]()
    one_oids.append(OID_BOOL)
    var null_row = Row(
        null_values^, null_flag^, ArcPointer(_Columns(one^, one_oids^))
    )
    var msg = ""
    try:
        var _ = null_row.bool(0)
    except e:
        msg = String(e)
    check(msg.find("is NULL") >= 0, "bool on NULL raises: " + msg)



def case_params_oid_pairing_per_builder() raises:
    """Every typed builder pairs its value with its own OID.

    The read side the FFI layer fills libpq's `Oid*` array from is
    index-aligned with values — one copy-pasted OID between two
    adjacent builders (int16/int32, float32/float64, json/jsonb,
    timestamp/timestamptz all share neighbours) and the server casts
    the parameter as the wrong type without any local error.  Also:
    a typed NULL keeps its explicit OID, and the passthrough builders
    (numeric/uuid/json/jsonb) hand the text to the server verbatim.
    """
    var p = Params().text("gold").int16(Int16(-3)).int32(Int32(5))
    p = p^.float32(Float32(2.5)).float64(Float64(6.25))
    p = p^.numeric("12345.678900")
    p = p^.date_days(Int32(0)).time_micros(Int64(1_800_000_000))
    p = p^.timestamp_micros(Int64(60_000_000))
    p = p^.timestamptz_micros(Int64(3_600_000_000))
    p = p^.uuid("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11")
    p = p^.json('{"a":1}').jsonb('{"b":2}')
    p = p^.null(OID_JSON)
    check(len(p) == 14, "fourteen params, got " + String(len(p)))

    check(p.oid(0) == 0, "text stays untyped")
    check(p.oid(1) == OID_INT2, "int16 pairs OID_INT2")
    check(p.oid(2) == OID_INT4, "int32 pairs OID_INT4")
    check(p.oid(3) == OID_FLOAT4, "float32 pairs OID_FLOAT4")
    check(p.oid(4) == OID_FLOAT8, "float64 pairs OID_FLOAT8")
    check(p.oid(5) == OID_NUMERIC, "numeric pairs OID_NUMERIC")
    check(p.oid(6) == OID_DATE, "date pairs OID_DATE")
    check(p.oid(7) == OID_TIME, "time pairs OID_TIME")
    check(p.oid(8) == OID_TIMESTAMP, "timestamp pairs OID_TIMESTAMP")
    check(p.oid(9) == OID_TIMESTAMPTZ, "timestamptz pairs OID_TIMESTAMPTZ")
    check(p.oid(10) == OID_UUID, "uuid pairs OID_UUID")
    check(p.oid(11) == OID_JSON, "json pairs OID_JSON")
    check(p.oid(12) == OID_JSONB, "jsonb pairs OID_JSONB")
    check(p.oid(13) == OID_JSON, "a typed NULL keeps its explicit OID")
    check(p.is_null(13), "and is flagged NULL")

    check(p.value(5) == "12345.678900", "numeric passes through verbatim")
    check(
        p.value(10) == "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
        "uuid passes through verbatim",
    )
    check(p.value(11) == '{"a":1}', "json passes through verbatim")
    check(p.value(12) == '{"b":2}', "jsonb passes through verbatim")
    check(p.value(13) == "", "a NULL binds the conventional empty text")


def case_oid_tables_hex_case_pad_and_ts_infinity() raises:
    """The OID tables, uppercase hex nibbles, zero-padding, and infinity.

    ``oid_name`` feeds error messages and ``is_text_oid`` decides which
    accessor a column reads through — the NUMERIC entry is a *deliberate*
    inclusion (numeric stays a string), so dropping it silently routes
    numerics through the float path.  ``_hex_nibble``'s uppercase arm has
    no round-trip witness (encode always emits lower-case), the date
    encoder's zero-pad never shows for month/day > 9, and only ``date``
    was proven to reject ``infinity`` — timestamp/timestamptz share the
    check but no test called it.
    """
    check(is_text_oid(OID_TEXT), "text is a text oid")
    check(is_text_oid(OID_UUID), "uuid is a text oid")
    check(
        is_text_oid(OID_NUMERIC),
        "numeric is deliberately a text oid (arbitrary precision)",
    )
    check(not is_text_oid(OID_INT8), "int8 is not a text oid")

    check(oid_name(OID_BYTEA) == "bytea", "oid_name bytea")
    check(oid_name(OID_TIMESTAMPTZ) == "timestamptz", "oid_name timestamptz")
    check(oid_name(OID_NUMERIC) == "numeric", "oid_name numeric")
    check(
        oid_name(UInt32(9999)) == "oid:9999",
        "unknown oids keep their number: " + oid_name(UInt32(9999)),
    )

    var upper = decode_bytea("\\xAB")
    check(
        len(upper) == 1 and upper[0] == UInt8(171),
        "uppercase hex nibbles decode",
    )

    check(
        encode_date(Int32(20521)) == "2026-03-09",
        "single-digit month zero-pads: " + encode_date(Int32(20521)),
    )

    # The guard's own message must fire — the date parser *also* rejects
    # "infinity", so "it raised" proves nothing about the infinite check.
    var ts_msg = ""
    try:
        var _ = decode_timestamp("infinity")
    except e:
        ts_msg = String(e)
    check(
        ts_msg.find("is infinite") >= 0,
        "timestamp's infinity guard names the problem: " + ts_msg,
    )
    var tz_msg = ""
    try:
        var _ = decode_timestamptz("infinity")
    except e:
        tz_msg = String(e)
    check(
        tz_msg.find("is infinite") >= 0,
        "timestamptz's infinity guard names the problem: " + tz_msg,
    )


def case_ffi_c_string_roundtrip_and_field_codes() raises:
    """C-string marshalling and the libpq field codes, without libpq.

    ``_c_string`` builds the NUL-terminated byte copy libpq reads with
    ``strlen`` — it must append exactly one terminator (and only one),
    because a ``String``'s heap buffer can hold stale bytes past its
    logical end and a double terminator truncates nothing but a missing
    one reads into the neighbourhood.  ``_cstr_to_string``'s NULL
    contract (empty, never a crash) is assertable; its live copy path
    needs a real libpq address.  And the ``PG_DIAG_*`` codes are libpq's
    field letters — one typo routes every error report through the
    wrong field.
    """
    var text = String("h", "\u00e9", "llo")
    var buf = _c_string(text)
    check(
        len(buf) == text.byte_length() + 1,
        "the copy is the text plus exactly one terminator",
    )
    check(buf[len(buf) - 1] == UInt8(0), "the last byte is the NUL")
    check(
        buf[len(buf) - 2] == UInt8(ord("o")),
        "the text bytes are untouched",
    )
    var empty_buf = _c_string("")
    check(
        len(empty_buf) == 1 and empty_buf[0] == UInt8(0),
        "an empty string still gets its terminator",
    )

    # The inverse copy (`_cstr_to_string` on a live address) cannot be
    # witnessed from Mojo alone: the address Mojo hands back for its own
    # buffers reads differently depending on where the optimizer put
    # them, while libpq addresses arrive through `external_call` and
    # carry no such provenance.  So only the NULL contract is asserted
    # here; the live copy path is witnessed by the PG live tests.
    check(
        _cstr_to_string(0) == "",
        "a NULL char pointer reads as empty, never a crash",
    )

    # libpq field codes are the ASCII letters of the field names.
    check(PG_DIAG_SQLSTATE == 67, "SQLSTATE is 'C'")
    check(PGRES_TUPLES_OK == 2, "TUPLES_OK is 2")


def case_connection_trim_quote_ident_and_bind() raises:
    """The pure marshalling helpers: trim, quote, and bind.

    ``_trim`` strips the newline libpq promises on every error message —
    but only at the edges; interior whitespace is part of the message.
    ``_quote_ident`` is the one place a value reaches the server inside
    SQL text (``DEALLOCATE``/``SAVEPOINT`` take identifiers, which
    cannot be parameters) — a name containing ``"`` must be doubled or
    a hostile identifier ends the quoting early.  ``_bind`` flattens a
    ``Params`` into three parallel lists, and the FFI layer indexes
    them blindly: one misaligned slot and every subsequent parameter
    is sent as the wrong value.
    """
    check(_trim("  err\n\t ") == "err", "edges trimmed, message kept")
    check(
        _trim("a b\nc") == "a b\nc",
        "interior whitespace is part of the message",
    )
    check(_trim(" \t\r\n ") == "", "all-whitespace trims to empty")
    check(_trim("") == "", "the empty string stays empty")

    check(_quote_ident("users") == "\"users\"", "plain identifier quoted")
    check(
        _quote_ident("my\"stmt") == "\"my\"\"stmt\"",
        "an embedded quote is doubled, not a quoting escape",
    )
    check(_quote_ident("") == "\"\"", "the empty identifier still quotes")

    var p = Params().text("gold").int64(Int64(7)).null(OID_JSON)
    var bnd = _bind(p)
    check(len(bnd.values) == 3, "values aligned, got " + String(len(bnd.values)))
    check(len(bnd.nulls) == 3, "nulls aligned")
    check(len(bnd.oids) == 3, "oids aligned")
    check(bnd.values[0] == "gold", "value 0 carried")
    check(bnd.values[1] == "7", "value 1 encoded")
    check(bnd.values[2] == "", "the NULL carries the empty text")
    check(not bnd.nulls[0] and not bnd.nulls[1], "non-nulls stay False")
    check(bnd.nulls[2], "the NULL flag carried")
    check(bnd.oids[0] == 0, "untyped stays 0")
    check(bnd.oids[1] == OID_INT8, "int64 oid carried")
    check(bnd.oids[2] == OID_JSON, "the typed NULL keeps its oid")




def case_pgconn_guards_without_a_server() raises:
    """FFI-face guards reachable purely, without a live server.

    A refused conninfo still allocates a non-0 ``PGconn`` in the BAD
    state, and a never-opened cell holds ``0`` -- between them the
    connect-failure path (08001), the closed-connection guard (08006),
    the NULL-result error fallback, and the empty ``PQcmdTuples`` -> 0
    rule are all reachable.
    """
    # -- a rejected conninfo raises 08001, not silent success --
    var raised = False
    try:
        var c = Connection(
            "host=127.0.0.1 port=1 dbname=nova_mut connect_timeout=2"
        )
        _ = c
    except err:
        raised = True
        check(String(err).find("08001") != -1, "refused connect carries 08001")
    check(raised, "a refused conninfo must raise")

    # -- _open_conn on an empty cell raises the closed error --
    var cell = ArcPointer(_ConnCell(0))
    var closed = False
    try:
        _ = _open_conn(cell)
    except err2:
        closed = True
        check(String(err2).find("08006") != -1, "closed cell carries 08006")
    check(closed, "_open_conn on a 0 cell must raise")

    # -- a NULL result falls back to libpq's own message --
    ref pq = libpq()
    var conn = pq.PQconnectdb(
        "host=127.0.0.1 port=1 dbname=nova_mut connect_timeout=2"
    )
    check(conn != 0, "a refused connect still allocates a non-0 handle")
    var nerr = _result_error(0, conn, "SELECT 1")
    check(
        String(nerr.message).find("could not be sent") == -1,
        "the NULL-result message comes from libpq, not the fallback",
    )
    check(String(nerr.sqlstate) == "08006", "a NULL result maps to 08006")
    pq.PQfinish(conn)

    # -- an empty PQcmdTuples reports zero affected rows --
    check(_affected_rows(0) == 0, "a NULL result reports zero rows")



def case_ffi_zero_handle_contracts() raises:
    """The FFI zero-handle contracts, pinned at the boundary.

    A raw libpq call with a NULL handle or NULL result dereferences
    straight into a crash; every wrapper here guards ``0`` and returns
    the documented safe value instead.  A flipped guard reaches the
    raw symbol -- these asserts are what the guards are for.  Also
    pinned: the empty-COPY no-op, ``_param_arrays``' alignment and
    wire-limit validation.
    """
    ref pq = libpq()

    # -- connection handles: 0 is ignored or reads as its safe value --
    pq.PQfinish(0)
    pq.PQreset(0)
    check(pq.PQstatus(0) == CONNECTION_BAD, "a NULL conn reads as BAD")
    check(pq.PQerrorMessage(0) == "", "a NULL conn has no message")
    check(pq.PQserverVersion(0) == 0, "a NULL conn has no version")
    check(pq.PQtransactionStatus(0) == PQTRANS_UNKNOWN, "a NULL conn is UNKNOWN")
    check(not pq.PQconsumeInput(0), "a NULL conn consumes nothing")
    check(pq.PQbackendPID(0) == 0, "a NULL conn has no backend")

    # -- result handles: 0 reads as its safe value, never a deref --
    check(pq.PQresultStatus(0) == PGRES_FATAL_ERROR, "a NULL result is FATAL")
    check(pq.PQresultErrorMessage(0) == "", "a NULL result has no message")
    check(
        pq.PQresultErrorField(0, PG_DIAG_SQLSTATE) == "",
        "a NULL result has no fields",
    )
    check(pq.PQntuples(0) == 0, "a NULL result has no tuples")
    check(pq.PQnfields(0) == 0, "a NULL result has no columns")
    check(pq.PQfname(0, 0) == "", "a NULL result has no names")
    check(pq.PQfnumber(0, "x") == -1, "a NULL result has no column numbers")
    check(pq.PQftype(0, 0) == 0, "a NULL result has no types")
    check(pq.PQgetvalue(0, 0, 0) == "", "a NULL result has no values")
    check(pq.PQgetisnull(0, 0, 0), "a NULL result reads as NULL cells")
    check(pq.PQgetlength(0, 0, 0) == 0, "a NULL result has no lengths")
    check(pq.PQcmdTuples(0) == "", "a NULL result counts no rows")

    # -- an empty COPY payload queues without touching libpq --
    var empty = String("").as_bytes()
    var conn = pq.PQconnectdb(
        "host=127.0.0.1 port=1 dbname=nova_mut connect_timeout=2"
    )
    check(pq.PQputCopyData(conn, empty) == 1, "an empty chunk is a queued no-op")
    pq.PQfinish(conn)

    # -- _param_arrays validates alignment --
    var vals = List[String](capacity=2)
    vals.append("a")
    vals.append("b")
    var mis = List[Bool](capacity=1)
    mis.append(True)
    var no_oids = List[UInt32]()
    var raised_n = False
    try:
        _ = _param_arrays(vals, mis, no_oids^)
    except err_a:
        raised_n = True
    check(raised_n, "misaligned null flags must raise")
    var bad_oids = List[UInt32](capacity=1)
    bad_oids.append(UInt32(25))
    var raised_o = False
    try:
        _ = _param_arrays(vals, List[Bool](), bad_oids^)
    except err_b:
        raised_o = True
    check(raised_o, "misaligned oids must raise")

    # -- 65535 is the wire limit; exactly at it is still accepted --
    var many = List[String](capacity=65535)
    for _ in range(65535):
        many.append("x")
    _ = _param_arrays(many, List[Bool](), List[UInt32]())



def case_pure_boundary_edges() raises:
    """Exactly-at-the-edge inputs for the pure guard faces.

    A token at byte 0, a two-byte SQLSTATE class, a display string
    one codepoint over the limit, and a column index exactly one
    past the end of a row -- each is the input a one-sided bound
    flip mishandles.
    """
    # -- a token at byte 0 is found (109) --
    check(sqlstate_of("[SQLSTATE 08006]") == "08006", "token at byte 0")

    # -- a two-byte code is its own class (135) --
    check(sqlstate_class("23") == "23", "exactly two bytes is a class")

    # -- one codepoint over the display limit truncates with the mark (317) --
    var long_sql = String("")
    for _ in range(_SQL_DISPLAY_LIMIT + 1):
        long_sql += "a"
    var shown = _display_sql(long_sql)
    check(shown.find("\u2026") != -1, "over-limit display carries the mark")
    check(
        shown.byte_length() == _SQL_DISPLAY_LIMIT * 1 + 3,
        "200 kept 'a' bytes plus the 3-byte mark",
    )

    # -- a column index exactly one past the end raises (259) --
    var row = _sample_row()
    var raised = False
    try:
        var _ = row.text(4)
    except err_x:
        raised = True
        check(
            String(err_x).find("out of range") != -1,
            "one-past-end says out of range",
        )
    check(raised, "index 4 on a 4-column row must raise")



def case_text_boundary_edges() raises:
    """Exactly-at-the-edge inputs for the wire text codec.

    Zero encodes positive Infinity, the top hex digits '9' and 'F'
    are inclusive, octal ``\\377`` is exactly 255, year 1 is not BC,
    and digit runs that end the string must hit the trailing
    separator guards (not read past the end).
    """
    # -- hex digits '9' and 'F' are inclusive (297/301) --
    var nine = decode_bytea("\\x39")
    check(nine[0] == UInt8(0x39), "hex digit 9 decodes")
    var ef = decode_bytea("\\x4F")
    check(ef[0] == UInt8(0x4F), "hex digit F decodes")

    # -- octal \\377 is exactly 255 (353) --
    var esc = decode_bytea("\\377")
    check(esc[0] == UInt8(255), "octal 377 is the top byte")

    # -- year 1 formats without the BC suffix (460) --
    check(_format_date(1, 1, 1) == "0001-01-01", "year 1 is not BC")

    # -- digit runs that end the string hit the trailing guards (481-530) --
    var raised = False
    try:
        var _ = decode_date("2024")
    except err_d:
        raised = True
    check(raised, "'2024' must raise")

    raised = False
    try:
        var _ = decode_date("2024-01")
    except err_e:
        raised = True
    check(raised, "'2024-01' must raise")

    raised = False
    try:
        var _ = decode_time("10")
    except err_f:
        raised = True
    check(raised, "time '10' must raise")

    raised = False
    try:
        var _ = decode_time("10:30")
    except err_g:
        raised = True
    check(raised, "time '10:30' must raise")

    # -- a timestamp with no time part, and a zoned one with no offset --
    raised = False
    try:
        var _ = decode_timestamp("2024-01-02")
    except err_h:
        raised = True
    check(raised, "timestamp without a time part must raise")

    raised = False
    try:
        var _ = decode_timestamptz("2024-01-02")
    except err_i:
        raised = True
    check(raised, "timestamptz without a time part must raise")

    raised = False
    try:
        var _ = decode_timestamptz("2024-01-02 10:30:00")
    except err_j:
        raised = True
    check(raised, "timestamptz without an offset must raise")

def case_oid_name_table() raises:
    """Every well-known OID reports its PostgreSQL type name."""
    check(oid_name(OID_BOOL) == "bool", "OID_BOOL name")
    check(oid_name(OID_BYTEA) == "bytea", "OID_BYTEA name")
    check(oid_name(OID_INT8) == "int8", "OID_INT8 name")
    check(oid_name(OID_INT2) == "int2", "OID_INT2 name")
    check(oid_name(OID_INT4) == "int4", "OID_INT4 name")
    check(oid_name(OID_TEXT) == "text", "OID_TEXT name")
    check(oid_name(OID_JSON) == "json", "OID_JSON name")
    check(oid_name(OID_FLOAT4) == "float4", "OID_FLOAT4 name")
    check(oid_name(OID_FLOAT8) == "float8", "OID_FLOAT8 name")
    check(oid_name(OID_DATE) == "date", "OID_DATE name")
    check(oid_name(OID_TIME) == "time", "OID_TIME name")
    check(oid_name(OID_TIMESTAMP) == "timestamp", "OID_TIMESTAMP name")
    check(oid_name(OID_TIMESTAMPTZ) == "timestamptz", "OID_TIMESTAMPTZ name")
    check(oid_name(OID_NUMERIC) == "numeric", "OID_NUMERIC name")
    check(oid_name(OID_UUID) == "uuid", "OID_UUID name")
    check(oid_name(OID_JSONB) == "jsonb", "OID_JSONB name")
    check(oid_name(OID_BPCHAR) == "bpchar", "OID_BPCHAR name")
    check(oid_name(OID_VARCHAR) == "varchar", "OID_VARCHAR name")


def case_decode_error_texts() raises:
    """Every decode rejection names its PostgreSQL type in the message."""
    var err_i2 = ""
    try:
        var _ = decode_int16("abc")
    except e:
        err_i2 = String(e)
    check(err_i2.find("postgres.text: invalid int2 text") >= 0,
        "the int2 rejection names its type: " + err_i2)

    var err_i4 = ""
    try:
        var _ = decode_int32("abc")
    except e:
        err_i4 = String(e)
    check(err_i4.find("postgres.text: invalid int4 text") >= 0,
        "the int4 rejection names its type: " + err_i4)

    var err_i8 = ""
    try:
        var _ = decode_int64("abc")
    except e:
        err_i8 = String(e)
    check(err_i8.find("postgres.text: invalid int8 text") >= 0,
        "the int8 rejection names its type: " + err_i8)

    var err_f8 = ""
    try:
        var _ = decode_float64("not-a-number")
    except e:
        err_f8 = String(e)
    check(err_f8.find("postgres.text: invalid float8 text") >= 0,
        "the float8 rejection names its type: " + err_f8)

    var err_date = ""
    try:
        var _ = decode_date("2024-13-77")
    except e:
        err_date = String(e)
    check(err_date.find("postgres.text: invalid date text") >= 0,
        "the date rejection names its type: " + err_date)

    var err_time = ""
    try:
        var _ = decode_time("25:99:99")
    except e:
        err_time = String(e)
    check(err_time.find("postgres.text: invalid time text") >= 0,
        "the time rejection names its type: " + err_time)

    var err_ts = ""
    try:
        var _ = decode_timestamp("2024-01-02Xbroken")
    except e:
        err_ts = String(e)
    check(err_ts.find("postgres.text: invalid timestamp text") >= 0,
        "the timestamp rejection names its type: " + err_ts)
    var err_bx = ""
    try:
        var _ = decode_bytea("\\xZZ")
    except e:
        err_bx = String(e)
    check(err_bx.find("postgres.text: invalid bytea hex text") >= 0,
        "the bytea rejection names its rule: " + err_bx)

    var err_dt2 = ""
    try:
        var _ = decode_date("2024-01-02XYZ")
    except e:
        err_dt2 = String(e)
    check(err_dt2.find("postgres.text: invalid date text") >= 0,
        "trailing garbage after a date names the rule: " + err_dt2)

    var err_dr = ""
    try:
        var _ = decode_date("999999999999-01-01")
    except e:
        err_dr = String(e)
    check(err_dr.find("postgres.text: date out of range") >= 0,
        "an out-of-range epoch date names its rule: " + err_dr)

    var err_t2 = ""
    try:
        var _ = decode_time("10:30:00XYZ")
    except e:
        err_t2 = String(e)
    check(err_t2.find("postgres.text: invalid time text") >= 0,
        "trailing garbage after a time names the rule: " + err_t2)


def main() raises:
    case_oid_name_table()
    case_decode_error_texts()
    print()
    print("=== nova.orm.pg pure-logic regression net ===")
    print()

    case_quoting_needs()
    case_escape_is_reversible()
    case_conninfo_escapes_password()
    case_conninfo_omits_empty_fields()
    case_extra_keys_dedupe_and_order()
    case_defaults_render_and_extra_values_escape()
    case_bool_roundtrip()
    case_integer_roundtrip_and_bounds()
    case_float_specials()
    case_bytea_roundtrip()
    case_bytea_formats()
    case_date_roundtrip()
    case_time_and_timestamp_roundtrip()
    case_timestamp_year_span()
    case_timestamptz_offset_math()
    case_datetime_bounds_reject()
    case_timestamptz_offset_forms()
    case_row_shape_and_lookup()
    case_row_rejects_bad_lookups()
    case_columns_listing()
    case_row_typed_accessors_by_index_and_null_guards()
    case_sqlstate_extraction()
    case_sqlstate_class_and_predicates()
    case_postgres_error_format_and_roundtrip()
    case_display_sql_cap_and_multibyte()
    case_small_codec_family()

    case_params_chain()
    case_params_typed_escape_hatch()
    case_params_oid_pairing_per_builder()
    case_oid_tables_hex_case_pad_and_ts_infinity()
    case_ffi_c_string_roundtrip_and_field_codes()
    case_connection_trim_quote_ident_and_bind()
    case_pgconn_guards_without_a_server()
    case_ffi_zero_handle_contracts()
    case_pure_boundary_edges()
    case_text_boundary_edges()
    case_oid_constants()

    print()
    print("all nova.orm.pg pure-logic cases passed")
