"""Tests for ``nova.concurrent`` — blocking-offload utilities."""

from std.collections import List
from std.python import Python, PythonObject

from nova.http.cancel import Cancel, CancelCell, CancelReason

from nova.concurrent import (
    MAX_BLOCKING_POOL,
    run_blocking,
)


# ── Work functions (top-level `def` avoids lambda-in-overload
#    inference issues under Mojo 1.0) ─────────────────────────────────────


def _work_add() raises -> Int:
    return 2 + 3


def _work_mul() raises -> Int:
    return 7 * 6


def _work_string() raises -> String:
    return "hello" + " " + "nova"


def _work_boom() raises -> Int:
    raise Error("boom from blocking work")


def _work_literal() raises -> Int:
    return 123


# ── Test helpers ────────────────────────────────────────────────────────


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        var err = "FAIL: " + msg
        raise Error(err)


def assert_eq(actual: Int, expected: Int, msg: String) raises:
    if actual != expected:
        var err = "FAIL: " + msg + " (got " + String(actual) + ", want "
        err += String(expected) + ")"
        raise Error(err)


# ── run_blocking ─────────────────────────────────────────────────────────


def test_block_result() raises:
    """`run_blocking` returns the work() value."""
    var v = run_blocking[Int](_work_add)
    assert_eq(v, 5, "run_blocking should return work result")


def test_block_with_never_cancel() raises:
    """`run_blocking` with Cancel.never() behaves like the no-cancel form."""
    var v = run_blocking[Int](_work_mul, Cancel.never())
    assert_eq(v, 42, "should compute 7*6 on the offload thread")


def test_block_string_build() raises:
    """String work offloads correctly (allocating type T)."""
    var s = run_blocking[String](_work_string)
    var _py = Python.evaluate("lambda s: str(s)")
    assert_true(String(_py(s)) == "hello nova", "string should build")


def test_block_exception_propagates() raises:
    """An exception inside work() propagates to the caller."""
    var raised = False
    try:
        var _ = run_blocking[Int](_work_boom)
    except:
        raised = True
    assert_true(raised, "work() exception should propagate")


def test_block_precancelled_raises() raises:
    """A cancel token that is already set makes run_blocking raise."""
    var cell = CancelCell()
    cell.flip(CancelReason.PEER_CLOSED)
    var cancel = cell.handle()
    var raised = False
    try:
        var _ = run_blocking[Int](_work_literal, cancel)
    except:
        raised = True
    assert_true(raised, "pre-cancelled token should raise")


def test_block_pool_cap_exposed() raises:
    """MAX_BLOCKING_POOL mirrors Flare's cap and is positive."""
    assert_true(MAX_BLOCKING_POOL > 0, "pool cap should be positive")


# ── Test runner ─────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_block_result")
    tests.append("test_block_with_never_cancel")
    tests.append("test_block_string_build")
    tests.append("test_block_exception_propagates")
    tests.append("test_block_precancelled_raises")
    tests.append("test_block_pool_cap_exposed")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_block_result":
                test_block_result()
            if name == "test_block_with_never_cancel":
                test_block_with_never_cancel()
            if name == "test_block_string_build":
                test_block_string_build()
            if name == "test_block_exception_propagates":
                test_block_exception_propagates()
            if name == "test_block_precancelled_raises":
                test_block_precancelled_raises()
            if name == "test_block_pool_cap_exposed":
                test_block_pool_cap_exposed()
            passed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))

    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
