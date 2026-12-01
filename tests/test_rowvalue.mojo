"""Unit tests for ``nova/orm/rowvalue.mojo`` — ``DbValue`` and ``Row``.

These two types are what rows become once the drivers stop returning
Python tuples, so they get their own tests rather than being covered
incidentally by the ORM suite.

What is pinned down here:

- each kind round-trips through the reader it is meant for
- widening works (int -> float -> text) and NULL reads as the empty
  value rather than raising, which is what the Python tuples did
- the text fallbacks parse signs, fractions and exponents
- ``bool`` accepts what PostgreSQL, SQLite and MySQL actually emit
- a bad read raises instead of quietly returning zero

The raising cases matter more than they look: an out-of-range column or
text that is not a number is exactly what a refactor of the drivers would
otherwise turn into a silent zero.
"""

from nova.orm.rowvalue import DbValue, Row, _parse_float, _parse_int
from nova.testing.check import check


def test_kinds() raises:
    check(DbValue.null().is_null(), "null() is NULL")
    check(not DbValue.integer(1).is_null(), "an integer is not NULL")
    check(DbValue.integer(1).is_number(), "an integer is a number")
    check(DbValue.real(1.0).is_number(), "a float is a number")
    check(not DbValue.text("x").is_number(), "text is not a number")
    print("[OK] kinds")


def test_int_reads() raises:
    check(DbValue.integer(42).as_int() == 42, "an integer round-trips")
    check(DbValue.integer(-7).as_int() == -7, "a negative integer round-trips")
    check(DbValue.real(3.75).as_int() == 3, "a float truncates toward zero")
    check(DbValue.real(-3.75).as_int() == -3, "a negative float truncates toward zero")
    check(DbValue.null().as_int() == 0, "NULL reads as 0")
    check(DbValue.text("123").as_int() == 123, "text parses as an integer")
    check(DbValue.text("-123").as_int() == -123, "signed text parses")
    check(DbValue.text("+5").as_int() == 5, "a leading + is allowed")
    # A trailing non-digit stops the parse instead of poisoning it.
    check(DbValue.text("12abc").as_int() == 12, "parsing stops at the first non-digit")
    # digit rungs: '0' (48) and '9' (57) sit ON the range boundaries —
    # witnesses above only use 1..3, so a shifted rung is invisible
    check(DbValue.text("10").as_int() == 10, "a '0' digit parses")
    check(DbValue.text("19").as_int() == 19, "a '9' digit parses")
    check(DbValue.text("0").as_int() == 0, "a lone zero reads as zero")
    check(DbValue.text("9").as_int() == 9, "a lone nine reads as nine")
    print("[OK] integer reads")


def test_float_reads() raises:
    check(DbValue.real(2.5).as_float() == 2.5, "a float round-trips")
    check(DbValue.integer(7).as_float() == 7.0, "an integer widens to a float")
    check(DbValue.null().as_float() == 0.0, "NULL reads as 0.0")
    check(DbValue.text("1.5").as_float() == 1.5, "text parses as a float")
    check(DbValue.text("1.5e2").as_float() == 150.0, "an exponent is honoured")
    check(DbValue.text("-0.25").as_float() == -0.25, "a negative fraction parses")
    check(DbValue.text("3.").as_float() == 3.0, "a trailing point is allowed")
    # boundary digits in the fraction and the exponent
    check(DbValue.text("1.09").as_float() == 1.09, "a fraction with '0' and '9'")
    check(DbValue.text("1e0").as_float() == 1.0, "a zero exponent")
    check(DbValue.text("1e9").as_float() == 1e9, "a nine exponent")
    # a '0' INSIDE the exponent: the loop must keep walking after it
    check(DbValue.text("1e10").as_float() == 1e10, "a two-digit exponent with a zero")
    print("[OK] float reads")


def test_text_reads() raises:
    check(DbValue.text("alice").as_text() == "alice", "text round-trips")
    check(DbValue.blob("raw").as_text() == "raw", "a blob reads back its bytes")
    check(DbValue.integer(9).as_text() == "9", "an integer renders in decimal")
    check(DbValue.integer(-9).as_text() == "-9", "a negative integer keeps its sign")
    check(DbValue.real(2.5).as_text() == "2.5", "a float renders in decimal")
    check(DbValue.null().as_text() == "", "NULL reads as the empty string")
    print("[OK] text reads")


def test_bool_reads() raises:
    check(DbValue.integer(1).as_bool(), "1 is true")
    check(not DbValue.integer(0).as_bool(), "0 is false")
    check(not DbValue.null().as_bool(), "NULL is false")
    check(DbValue.text("t").as_bool(), "PostgreSQL's 't' is true")
    check(not DbValue.text("f").as_bool(), "PostgreSQL's 'f' is false")
    check(DbValue.text("TRUE").as_bool(), "'TRUE' is true")
    check(not DbValue.text("False").as_bool(), "'False' is false")
    check(not DbValue.text("no").as_bool(), "'no' is false")
    check(not DbValue.text("").as_bool(), "empty text is false")
    check(DbValue.text("admin").as_bool(), "any other non-empty text is true")
    print("[OK] bool reads")


def test_bool_literal_words() raises:
    """Every accepted boolean literal word reads as true/false."""
    var trues = List[String]()
    trues.append("1")
    trues.append("t")
    trues.append("T")
    trues.append("true")
    trues.append("True")
    trues.append("TRUE")
    trues.append("yes")
    trues.append("Yes")
    trues.append("YES")
    trues.append("on")
    trues.append("On")
    trues.append("ON")
    for w in trues:
        check(DbValue.text(w).as_bool(), "the literal " + w + " reads true")
    var falses = List[String]()
    falses.append("0")
    falses.append("f")
    falses.append("F")
    falses.append("false")
    falses.append("False")
    falses.append("FALSE")
    falses.append("no")
    falses.append("No")
    falses.append("NO")
    falses.append("off")
    falses.append("Off")
    falses.append("OFF")
    for w in falses:
        check(not DbValue.text(w).as_bool(), "the literal " + w + " reads false")


def test_row() raises:
    var row = Row()
    row.append("id", DbValue.integer(42))
    row.append("name", DbValue.text("alice"))
    check(len(row) == 2, "the row has two columns")
    check(row[0].as_int() == 42, "a positional read works")
    check(row.get("name").as_text() == "alice", "a read by name works")
    check(row.column_name(1) == "name", "column names keep their order")
    check(row.has("id"), "has() finds a column that is there")
    check(not row.has("nope"), "has() misses one that is not")

    # A row built from whole lists behaves the same way.
    var empty = Row()
    check(len(empty) == 0, "a fresh row is empty")
    print("[OK] Row")


def test_error_paths() raises:
    var row = Row()
    row.append("id", DbValue.integer(1))

    var raised = False
    var oob_err = ""
    try:
        _ = row[9]
    except e:
        raised = True
        oob_err = String(e)
    check(raised, "an out-of-range column raises")
    check(oob_err.find("Row: column") != -1,
        "the index rejection names its rule: " + oob_err)

    raised = False
    try:
        _ = row[0 - 1]
    except:
        raised = True
    check(raised, "a negative column raises")

    # exactly one past the end: the >= bound must catch i == len
    raised = False
    try:
        _ = row[1]
    except:
        raised = True
    check(raised, "the column AT the length raises")

    raised = False
    var cn_err = ""
    try:
        _ = row.column_name(1)
    except e:
        raised = True
        cn_err = String(e)
    check(raised, "column_name AT the length raises")
    check(cn_err.find("Row: column") != -1,
        "the column-index rejection names its rule: " + cn_err)

    raised = False
    var get_err = ""
    try:
        _ = row.get("nope")
    except e:
        raised = True
        get_err = String(e)
    check(raised, "an unknown column name raises")
    check(get_err.find("Row: no column named") != -1,
        "the unknown-column rejection names its rule: " + get_err)

    raised = False
    var int_err = ""
    try:
        _ = DbValue.text("abc").as_int()
    except e:
        raised = True
        int_err = String(e)
    check(
        raised,
        "text that is not a number raises rather than reading as 0",
    )
    check(int_err.find("DbValue: cannot read") != -1,
        "the int rejection names its rule: " + int_err)

    raised = False
    var float_err = ""
    try:
        _ = DbValue.text("abc").as_float()
    except e:
        raised = True
        float_err = String(e)
    check(raised, "text that is not a number raises for as_float too")
    check(float_err.find("DbValue: cannot read") != -1,
        "the float rejection names its rule: " + float_err)
    print("[OK] error paths")




def test_boundary_edges() raises:
    """Exactly-at-the-edge inputs for the row and the text fallbacks.

    An index exactly at the column count raises, the empty string
    cannot be read as a number, and digit runs that end the string
    parse cleanly through every parser stage.
    """
    # -- an index exactly at the column count raises (217/245) --
    var row = Row()
    row.append("a", DbValue.integer(1))
    var raised = False
    try:
        var _ = row[1]
    except err_r1:
        raised = True
        check(String(err_r1).find("out of range") != -1, "one-past-end says so")
    check(raised, "index 1 on a 1-column row must raise")

    raised = False
    try:
        var _ = row.column_name(1)
    except err_r2:
        raised = True
    check(raised, "column_name at exactly the column count must raise")

    # -- the empty string is not a number (266/295) --
    raised = False
    try:
        var _ = _parse_int("")
    except err_r3:
        raised = True
    check(raised, "_parse_int of an empty string must raise")

    raised = False
    try:
        var _ = _parse_float("")
    except err_r4:
        raised = True
    check(raised, "_parse_float of an empty string must raise")

    # -- digit runs that end the string parse through every stage --
    check(_parse_int("42") == 42, "digits ending at string end")
    check(_parse_float("42") == 42.0, "whole part ending at string end")
    check(_parse_float("4.5") == 4.5, "fraction ending at string end")
    check(_parse_float("42e2") == 4200.0, "exponent ending at string end")
    check(_parse_float("42e-2") == 0.42, "signed exponent ending at end")
    check(_parse_int("-42") == -42, "signed int digits ending at end")

def main() raises:
    test_kinds()
    test_int_reads()
    test_float_reads()
    test_text_reads()
    test_bool_reads()
    test_row()
    test_error_paths()
    test_boundary_edges()
    print("──────────────────────────────────────")
    print(" ALL TESTS PASSED — DbValue / Row")
    print("──────────────────────────────────────")
