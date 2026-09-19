"""Tests for ``nova.tasks`` — BackgroundTasks and TaskRunner."""

from std.collections import List
from std.python import Python, PythonObject

from nova.tasks.types import (
    BackgroundTasks,
    TaskRunner,
)


# ── Test helpers ────────────────────────────────────────────────────────


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        var err = "FAIL: " + msg
        raise Error(err)


def assert_false(cond: Bool, msg: String) raises:
    if cond:
        var err = "FAIL: " + msg
        raise Error(err)


# ── BackgroundTasks ─────────────────────────────────────────────────────


def test_bg_empty() raises:
    """New BackgroundTasks is empty."""
    var bg = BackgroundTasks()
    assert_true(bg.is_empty(), "should be empty initially")


def test_bg_add_one() raises:
    """Add one task, then run_all executes it."""
    var bg = BackgroundTasks()
    # Use Python list as side-channel to verify execution
    var py = Python.import_module("builtins")
    var results = Python.list()

    var _make_task = Python.evaluate(
        "lambda results: lambda: results.append('done')"
    )
    var task = _make_task(results)
    bg.add_simple(task)
    assert_true(not bg.is_empty(), "should not be empty after add")
    bg.run_all()
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "task should have been executed")


def test_bg_add_multiple() raises:
    """Add multiple tasks, run_all executes all."""
    var bg = BackgroundTasks()
    var results = Python.list()

    var _make_task = Python.evaluate(
        "lambda results, tag: lambda: results.append(tag)"
    )
    bg.add_simple(_make_task(results, PythonObject("a")))
    bg.add_simple(_make_task(results, PythonObject("b")))
    bg.add_simple(_make_task(results, PythonObject("c")))

    bg.run_all()

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 3, "all 3 tasks should execute")


def test_bg_empty_run_all_noop() raises:
    """Run_all on empty tasks is a no-op."""
    var bg = BackgroundTasks()
    bg.run_all()  # Should not raise
    assert_true(bg.is_empty(), "still empty after no-op run")


def test_bg_move_transfer() raises:
    """BackgroundTasks can be moved via ownership transfer (^)."""
    var bg1 = BackgroundTasks()
    var results = Python.list()
    var _make_task = Python.evaluate(
        "lambda results, tag: lambda: results.append(tag)"
    )
    bg1.add_simple(_make_task(results, PythonObject("x")))

    # Transfer ownership
    var bg2 = bg1^

    bg2.run_all()
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "bg2 should execute the task")


# ── TaskRunner ──────────────────────────────────────────────────────────


def test_runner_create() raises:
    """TaskRunner creates a ThreadPoolExecutor."""
    var runner = TaskRunner(max_workers=2)


def test_runner_submit() raises:
    """Submit a task and get a Future back."""
    var runner = TaskRunner(max_workers=2)
    var results = Python.list()
    var _make_task = Python.evaluate(
        "lambda results: lambda: results.append('done')"
    )
    var future = runner.submit(_make_task(results))
    # Wait for result
    var _result = Python.evaluate("lambda f: f.result()")
    _ = _result(future)
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "submitted task should execute")


def test_runner_submit_with_args() raises:
    """Submit with positional arguments."""
    var runner = TaskRunner(max_workers=2)
    var results = Python.list()
    var _make_task = Python.evaluate(
        "lambda results: lambda a, b: results.append(a + b)"
    )
    var future = runner.submit_with_two_args(
        _make_task(results),
        PythonObject("hello "),
        PythonObject("world"),
    )
    var _result = Python.evaluate("lambda f: f.result()")
    _ = _result(future)
    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 1, "task with args should execute")


def test_runner_shutdown() raises:
    """Shutdown cleans up the executor."""
    var runner = TaskRunner(max_workers=2)
    runner.shutdown(wait=True)


def test_runner_multiple_submissions() raises:
    """Multiple tasks run concurrently."""
    var runner = TaskRunner(max_workers=4)
    var results = Python.list()
    var _make_task = Python.evaluate(
        "lambda results, tag: lambda: results.append(tag)"
    )

    var futures = List[PythonObject]()
    for i in range(10):
        var f = runner.submit(
            _make_task(results, PythonObject(i)),
        )
        futures.append(f)

    # Wait for all
    var _result = Python.evaluate("lambda f: f.result()")
    for i in range(len(futures)):
        _ = _result(futures[i])

    var _py_len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=_py_len(results))
    assert_true(n == 10, "all 10 tasks should complete")


# ── Test runner ─────────────────────────────────────────────────────────


def main() raises:
    var tests = List[String]()
    tests.append("test_bg_empty")
    tests.append("test_bg_add_one")
    tests.append("test_bg_add_multiple")
    tests.append("test_bg_empty_run_all_noop")
    tests.append("test_bg_move_transfer")
    tests.append("test_runner_create")
    tests.append("test_runner_submit")
    tests.append("test_runner_submit_with_args")
    tests.append("test_runner_shutdown")
    tests.append("test_runner_multiple_submissions")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_bg_empty":
                test_bg_empty()
            if name == "test_bg_add_one":
                test_bg_add_one()
            if name == "test_bg_add_multiple":
                test_bg_add_multiple()
            if name == "test_bg_empty_run_all_noop":
                test_bg_empty_run_all_noop()
            if name == "test_bg_move_transfer":
                test_bg_move_transfer()
            if name == "test_runner_create":
                test_runner_create()
            if name == "test_runner_submit":
                test_runner_submit()
            if name == "test_runner_submit_with_args":
                test_runner_submit_with_args()
            if name == "test_runner_shutdown":
                test_runner_shutdown()
            if name == "test_runner_multiple_submissions":
                test_runner_multiple_submissions()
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
