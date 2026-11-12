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
from nova.observability.logger import log_configure_file, log_close_file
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


def main() raises:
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
        check(
            LOG_LEVEL_NONE < LOG_LEVEL_ERROR
            and LOG_LEVEL_ERROR < LOG_LEVEL_WARN
            and LOG_LEVEL_WARN < LOG_LEVEL_INFO
            and LOG_LEVEL_INFO < LOG_LEVEL_DEBUG,
            "level constants are strictly ordered",
        )

        print("PASS: utils/logging level filter observable via file sink")
    finally:
        _ = Python.evaluate("lambda s, d: s.rmtree(d, ignore_errors=True)")(shutil, tmpdir)
