# ── utils/logging unit: level filtering observable via the file sink ──
# nova.utils.logging.Logger is a thin adapter over
# nova.observability.logger.log_json (structured NDJSON).  The level gate
# lives in utils.logging; the *output* is observable through the
# RotatingFileHandler fan-out that log_json honours when configured.
#
# Phase 1 (Logger at DEBUG):  error/warn/info/debug all emit NDJSON lines.
# Phase 2 (Logger at NONE):   error is always emitted, warn/info/debug are
#                             short-circuited before any Python call, so
#                             the file sink must stay quiet for them.
#
# Run: pixi run mojo run -I src tests/test_logging_unit.mojo

from std.python import Python, PythonObject

from nova.utils.logging import (
    Logger,
    LOG_LEVEL_NONE,
    LOG_LEVEL_ERROR,
    LOG_LEVEL_WARN,
    LOG_LEVEL_INFO,
    LOG_LEVEL_DEBUG,
)
from nova.observability.logger import (
    _json_str,
    log_close_file,
    log_configure_file,
)
from nova.testing.check import check


def check_eq(got: Int, want: Int, msg: String) raises:
    """Local Int equality helper (nova.testing.check has no check_eq)."""
    check(got == want, msg)


def _py_int(v: PythonObject) raises -> Int:
    return Int(py=Python.int(v))


def _read_text(path: String) raises -> PythonObject:
    return Python.evaluate(
        "lambda p: open(p, encoding='utf-8').read()")(path)


def _count(text: PythonObject, needle: String) raises -> Int:
    return _py_int(Python.evaluate("lambda t, n: t.count(n)")(text, needle))


def _has(text: PythonObject, needle: String) raises -> Bool:
    return _py_int(Python.evaluate("lambda t, n: 1 if n in t else 0")(text, needle)) == 1


def _truncate(path: String) raises:
    _ = Python.evaluate("lambda p: open(p, 'w', encoding='utf-8').close()")(path)


def check_json_str_escapes() raises:
    """_json_str: minimal escapes, u00XX for controls, verbatim UTF-8.

    The NDJSON string encoder had no direct test: an escape only showed
    up if a message happened to contain one, the 0x20 boundary was
    unpinned, and a re-encoded multibyte run (chr() on a UTF-8 byte —
    the 2026-08 bug class) would have doubled the byte count unnoticed.

    Backslashes are built with ``chr(92)``: a literal ``\\u`` sequence
    trips Mojo's unicode-escape scanner even inside a docstring.
    """
    var bs = chr(92)
    check(_json_str("") == '""', "empty string stays empty")
    check(_json_str("plain") == '"plain"', "no escapes needed")
    check(_json_str("a" + chr(34) + "b") == '"a' + bs + '"b"', "quote escaped")
    check(
        _json_str("a" + bs + "b") == '"a' + bs + bs + 'b"',
        "backslash escaped",
    )
    check(_json_str("a" + chr(10) + "b") == '"a' + bs + 'nb"', "LF escaped")
    check(_json_str("a" + chr(9) + "b") == '"a' + bs + 'tb"', "TAB escaped")
    check(_json_str("a" + chr(13) + "b") == '"a' + bs + 'rb"', "CR escaped")
    check(_json_str("a" + chr(8) + "b") == '"a' + bs + 'bb"', "BS escaped")
    check(_json_str("a" + chr(12) + "b") == '"a' + bs + 'fb"', "FF escaped")

    # control characters use the u00XX form; 0x1f is the last one,
    # 0x20 (space) and 0x7f are copied verbatim
    check(
        _json_str(chr(1)) == '"' + bs + "u0001" + '"',
        "0x01 becomes a u0001 escape",
    )
    check(
        _json_str(chr(31)) == '"' + bs + "u001f" + '"',
        "0x1f becomes a u001f escape",
    )
    check(_json_str(" a") == '" a"', "0x20 (space) is not escaped")
    var del_ch = chr(127)
    check(
        _json_str(del_ch) == '"' + del_ch + '"',
        "0x7f is not a control escape",
    )

    # multibyte UTF-8 runs pass through byte-for-byte
    var utf = "h" + chr(233) + "llo"  # héllo, 6 bytes
    check(_json_str(utf) == '"' + utf + '"', "UTF-8 text passes through")
    check(
        _json_str(utf).byte_length() == utf.byte_length() + 2,
        "only the quotes are added (no re-encoding)",
    )
    var eacute = chr(233)
    check(
        _json_str(eacute + chr(34) + eacute)
        == '"' + eacute + bs + '"' + eacute + '"',
        "an escape between multibyte runs keeps both runs intact",
    )


def main() raises:
    check_json_str_escapes()
    var tempfile = Python.import_module("tempfile")
    var shutil = Python.import_module("shutil")
    var tmpdir = Python.evaluate("lambda t: t.mkdtemp(prefix='nova_log_test_')")(tempfile)
    var s = Python.evaluate("lambda a: str(a)")
    var path = String(s(Python.evaluate("lambda d: d + '/out.ndjson'")(tmpdir)))

    try:
        # Phase 1: DEBUG logger emits every level to the file sink.
        log_configure_file(path, 5_000_000, 3)
        var dbg = Logger("unit", LOG_LEVEL_DEBUG)
        dbg.error("unit-error-a1")
        dbg.warn("unit-warn-b2")
        dbg.info("unit-info-c3")
        dbg.debug("unit-debug-d4")
        log_close_file()

        var text = _read_text(path)
        check_eq(_count(text, '"level": "error"'), 1, "one error line at DEBUG")
        check_eq(_count(text, '"level": "warn"'), 1, "one warn line at DEBUG")
        check_eq(_count(text, '"level": "info"'), 1, "one info line at DEBUG")
        check_eq(_count(text, '"level": "debug"'), 1, "one debug line at DEBUG")
        check(_has(text, "unit-error-a1"), "error message present")
        check(_has(text, "unit-debug-d4"), "debug message present")
        check(_has(text, '"tag": "unit"'), "structured tag field present")
        var lines1 = _py_int(Python.evaluate("lambda t: len(t.splitlines())")(text))
        check_eq(lines1, 4, "exactly 4 NDJSON records at DEBUG")

        # Phase 2: NONE logger — only error may reach the file.
        _truncate(path)  # start from an empty file (phase 1 wrote 4 records)
        log_configure_file(path, 5_000_000, 3)
        var quiet = Logger("gate", LOG_LEVEL_NONE)
        quiet.error("gate-error-e5")
        quiet.warn("gate-warn-f6")
        quiet.info("gate-info-g7")
        quiet.debug("gate-debug-h8")
        log_close_file()

        text = _read_text(path)
        check_eq(_count(text, '"level": "error"'), 1, "error always emitted at NONE")
        check_eq(_count(text, '"level": "warn"'), 0, "warn suppressed at NONE")
        check_eq(_count(text, '"level": "info"'), 0, "info suppressed at NONE")
        check_eq(_count(text, '"level": "debug"'), 0, "debug suppressed at NONE")
        check(not _has(text, "gate-warn-f6"), "suppressed warn absent")
        check(_has(text, "gate-error-e5"), "error message present at NONE")
        var lines2 = _py_int(Python.evaluate("lambda t: len(t.splitlines())")(text))
        check_eq(lines2, 1, "exactly 1 NDJSON record at NONE")

        # Phase 3: the gate boundaries.  DEBUG(all-pass) and NONE(all-
        # stop) say nothing about WARN/INFO: a `>` vs `>=` slip only
        # shows at the boundary level itself, and the default level is
        # its own contract (Logger(tag) must be INFO, not DEBUG).
        _truncate(path)
        log_configure_file(path, 5_000_000, 3)
        var w = Logger("warned", LOG_LEVEL_WARN)
        w.error("w-error-x1")
        w.warn("w-warn-y2")
        w.info("w-info-z3")
        w.debug("w-debug-z4")
        var bydef = Logger("bydef")
        bydef.info("i-info-z5")
        bydef.debug("d-debug-z6")
        log_close_file()

        text = _read_text(path)
        check_eq(_count(text, '"level": "error"'), 1, "error at WARN passes")
        check_eq(_count(text, '"level": "warn"'), 1, "warn passes AT its own level")
        check(_has(text, "w-warn-y2"), "the WARN message is present")
        check(not _has(text, "w-info-z3"), "info suppressed at WARN")
        check(not _has(text, "w-debug-z4"), "debug suppressed at WARN")
        check(_has(text, "i-info-z5"), "info passes AT its own level")
        check(not _has(text, "d-debug-z6"), "debug suppressed at INFO default")
        check_eq(_count(text, '"level": "debug"'), 0, "no debug record at all")
        check(_has(text, '"tag": "bydef"'), "the default-level logger tags its records")

        # The ordering of the level constants is the contract the gates
        # rely on: NONE < ERROR < WARN < INFO < DEBUG.
        # The constants are comptime: feed the chain through runtime
        # locals or the compiler folds it to True and warns about
        # dead code.
        var none_l = LOG_LEVEL_NONE
        var error_l = LOG_LEVEL_ERROR
        var warn_l = LOG_LEVEL_WARN
        var info_l = LOG_LEVEL_INFO
        var debug_l = LOG_LEVEL_DEBUG
        check(
            none_l < error_l
            and error_l < warn_l
            and warn_l < info_l
            and info_l < debug_l,
            "level constants are strictly ordered",
        )

        print("PASS: utils/logging level filter observable via file sink")
    finally:
        _ = Python.evaluate("lambda s, d: s.rmtree(d, ignore_errors=True)")(shutil, tmpdir)
