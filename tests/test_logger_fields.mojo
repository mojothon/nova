"""NDJSON field rendering through the CPython C API (section 107).

``log_info`` used to compile a Python lambda per field —
``type(v).__name__``, ``len(l)``, ``l[i]``, ``d[k]`` … — three or four
``Python.evaluate`` calls per record.  Measured on 2026-09-21: ~65 µs for
a record with no fields and ~117 µs with one, before a single byte was
written.  The renderer now discriminates value types through the CPython
C API and walks the dict with ``PyDict_Next``.

These checks pin the **rendered text** of every value kind the classifier
has to recognise — int / negative int / float / True / False / None /
str / escaped str / non-ASCII — plus the ``json.dumps`` fallback that
nested containers still take, and the ``ensure_ascii=False`` contract
that fallback shares with the scalar path.

Records are captured through the file sink, the only place a record can
be read back, and every assertion round-trips the emitted line through a
real JSON parser.

**Why the classifier order matters:** ``bool`` subclasses ``int``, so
``True`` must be settled before the integer probe runs — otherwise it
renders as ``1``.  ``_scalars_render_natively`` pins that ordering.
"""

from std.python import Python, PythonObject

from nova.core import fsio
from nova.observability.logger import (
    fields_of,
    fields_of_str_str,
    log_close_file,
    log_configure_file,
    log_info,
)
from nova.testing.check import check
from nova.middlewares.logger import _hdr_line_wanted, _out_line_wanted
from nova.observability.logger import LOG_LEVEL_DEBUG, LOG_LEVEL_INFO, LOG_LEVEL_WARN


comptime PATH = "/tmp/nova_logger_fields.log"


# ── Capture helpers ───────────────────────────────────────────────────────


def _fresh(path: String) raises:
    """Delete *path* if a previous run left it behind."""
    var exists = Python.evaluate(
        "lambda p: int(__import__('os').path.exists(p))"
    )(PythonObject(path))
    if Int(py=Python.int(exists)) == 1:
        fsio.remove_file(path)


def _last_line() raises -> String:
    """The most recently emitted record, verbatim."""
    var lines = Python.evaluate(
        "lambda p: open(p, encoding='utf-8').read().splitlines()"
    )(PythonObject(PATH))
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(lines)))
    if n == 0:
        raise Error("logger-fields: log file is empty")
    return String(Python.evaluate("lambda l, i: l[i]")(lines, Python.int(n - 1)))


def _last_field(key: String) raises -> String:
    """Field *key* of the last record, re-dumped by ``json.dumps``.

    Comparing re-dumped JSON (rather than the raw slice) means the
    assertion is about the parsed value, so separator details inside the
    record cannot hide a wrong number.
    """
    return String(
        Python.evaluate(
            "lambda s, k: __import__('json').dumps("
            "__import__('json').loads(s)[k], ensure_ascii=False)"
        )(PythonObject(_last_line()), PythonObject(key))
    )


def _last_ts() raises -> String:
    """The raw ``ts`` member of the last record, verbatim."""
    return String(
        Python.evaluate(
            "lambda s: str(__import__('json').loads(s)['ts'])"
        )(PythonObject(_last_line()))
    )


def _last_keys() raises -> String:
    """Sorted key list of the last record, as Python ``repr``s it."""
    return String(
        Python.evaluate(
            "lambda s: str(sorted(__import__('json').loads(s).keys()))"
        )(PythonObject(_last_line()))
    )


# ── Checks ────────────────────────────────────────────────────────────────


def _scalars_render_natively() raises:
    log_info(
        "scalars",
        Python.evaluate(
            "lambda: {'i': 7, 'neg': -3, 'f': 1.5, 'tr': True, "
            "'fa': False, 'nil': None}"
        )(),
    )
    check(_last_field("i") == "7", "int renders as a bare JSON integer")
    check(_last_field("neg") == "-3", "negative int keeps its sign")
    check(_last_field("f") == "1.5", "float renders as a bare JSON number")
    # bool is a subclass of int — these two fail if the classifier probes
    # int before it settles bool.
    check(_last_field("tr") == "true", "True renders as JSON true, not 1")
    check(_last_field("fa") == "false", "False renders as JSON false, not 0")
    check(_last_field("nil") == "null", "None renders as JSON null")
    var ts = _last_ts()
    check(ts.find("-") != -1 and ts.endswith("+00:00"),
        "the ts member is the verbatim ISO stamp: " + ts,
    )
    check(ts.find("T") != -1, "the ts member carries the date-time T: " + ts)
    # control chars take the u00XX path through the hex table
    log_info("ctl", Python.evaluate("lambda: {'c': chr(1)}")())
    check(_last_field("c") == '"\\u0001"',
        "0x01 renders through the u00XX hex table",
    )


def _strings_keep_their_bytes() raises:
    # chr() keeps the backslash out of both the Mojo literal and the
    # Python one: quote, backslash, newline, then multibyte text.
    log_info(
        "text",
        Python.evaluate(
            "lambda: {'q': 'a' + chr(34) + 'b' + chr(92) + 'c' + chr(10) + 'd',"
            " 'u': '中文 héllo'}"
        )(),
    )
    check(
        _last_field("q") == '"a\\"b\\\\c\\nd"',
        "quote, backslash and newline are escaped the way json.dumps does",
    )
    check(
        _last_field("u") == '"中文 héllo"',
        "non-ASCII survives as UTF-8 in a scalar field",
    )
    var line = _last_line()
    check(
        _contains(line, "中文"),
        "ensure_ascii stays False: the record carries raw UTF-8, not \\uXXXX",
    )


def _nested_containers_take_the_dumps_fallback() raises:
    log_info("nested", Python.evaluate("lambda: {'lst': [1, 2], 'dct': {'k': 'v'}}")())
    check(_last_field("lst") == "[1, 2]", "nested list renders via json.dumps")
    check(_last_field("dct") == '{"k": "v"}', "nested dict renders via json.dumps")

    log_info("nested-utf8", Python.evaluate("lambda: {'dct': {'中': '文'}}")())
    check(
        _last_field("dct") == '{"中": "文"}',
        "the nested fallback keeps ensure_ascii=False too",
    )
    check(
        _contains(_last_line(), "中"),
        "nested non-ASCII is emitted raw, not escaped",
    )


def _no_fields_means_no_extra_keys() raises:
    log_info("bare")
    check(
        _last_keys() == "['level', 'msg', 'ts']",
        "a field-less record carries exactly ts/level/msg — no empty dict "
        "leaks into the output",
    )


def _field_builders() raises:
    log_info("two", fields_of_str_str("a", "1", "b", "2"))
    check(_last_field("a") == '"1"', "fields_of_str_str keeps its first pair")
    check(_last_field("b") == '"2"', "fields_of_str_str keeps its second pair")

    log_info("kv", fields_of(Python.evaluate("lambda: [('status', 200), ('ms', 12)]")()))
    check(_last_field("status") == "200", "fields_of keeps int values as ints")
    check(_last_field("ms") == "12", "fields_of keeps every pair in order")


def _contains(s: String, sub: String) raises -> Bool:
    return (
        Int(
            py=Python.int(
                Python.evaluate("lambda s, x: int(x in s)")(
                    PythonObject(s), PythonObject(sub)
                )
            )
        )
        == 1
    )


# ── Runner ────────────────────────────────────────────────────────────────


def _emission_ladder_boundaries() raises:
    """Exact boundaries of the middleware emission ladder.

    The decision lives in pure helpers precisely so these three
    boundaries (DEBUG, 400, INFO) are assertable without capturing
    native stderr — the flipped bounds sit exactly where the two
    arms of each rung meet.
    """
    check(_hdr_line_wanted(LOG_LEVEL_DEBUG), "HDR line at exactly DEBUG")
    check(
        not _hdr_line_wanted(LOG_LEVEL_INFO),
        "HDR line is off one rung above DEBUG",
    )
    check(_out_line_wanted(500, LOG_LEVEL_WARN), "a 500 logs at any level")
    check(_out_line_wanted(400, LOG_LEVEL_WARN), "a 400 logs at any level")
    check(_out_line_wanted(499, LOG_LEVEL_WARN), "the top of the 4xx band")
    check(
        _out_line_wanted(200, LOG_LEVEL_INFO),
        "a 200 logs at exactly INFO",
    )
    check(
        not _out_line_wanted(200, LOG_LEVEL_WARN),
        "a 200 is silent one rung above INFO",
    )

def main() raises:
    # Start clean: no inherited sink, no file left by an earlier run.
    log_close_file()
    _fresh(PATH)
    log_configure_file(PATH, 1 << 20, 2)

    _emission_ladder_boundaries()
    _scalars_render_natively()
    _strings_keep_their_bytes()
    _nested_containers_take_the_dumps_fallback()
    _no_fields_means_no_extra_keys()
    _field_builders()

    log_close_file()
    print(
        "test_logger_fields: every value kind renders through the C API "
        "exactly as json.dumps would, bool before int, UTF-8 unescaped on "
        "both the scalar and the nested path"
    )
