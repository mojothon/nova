"""Tests for ``nova.tasks`` — BackgroundTasks and TaskRunner."""

from std.collections import List
from std.python import Python, PythonObject

from nova.tasks.types import (
    BackgroundTasks,
    TaskRunner,
    TaskMessage,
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


def test_bg_failure_swallowed_and_later_tasks_run() raises:
    """A raising task never stops the batch, and run_all does not re-raise.

    The docstring used to promise "re-raised after all tasks have been
    attempted"; the code collects tracebacks and returns silently —
    which is the right contract for post-response work (a failed
    welcome email must not 500 a response that was already flushed).
    Pinned here: every task is still attempted in insertion order, the
    call itself does not raise, and the list is NOT cleared (a second
    run_all runs everything again — including the failing task).
    """
    var bg = BackgroundTasks()
    var order = Python.list()
    var _mk = Python.evaluate("lambda seq, tag: lambda: seq.append(tag)")
    var boom = Python.evaluate(
        "lambda: (_ for _ in ()).throw(RuntimeError('boom'))"
    )
    bg.add(_mk(order, PythonObject("first")))
    bg.add(boom)
    bg.add_simple(_mk(order, PythonObject("last")))

    bg.run_all()  # the failure must not escape
    var joined = String(py=Python.evaluate("lambda s: ','.join(s)")(order))
    assert_true(
        joined == "first,last",
        "the failing task must not stop the ones after it: " + joined,
    )

    # run_all keeps the tasks: a second pass runs all three again.
    bg.run_all()
    var joined2 = String(py=Python.evaluate("lambda s: ','.join(s)")(order))
    assert_true(
        joined2 == "first,last,first,last",
        "run_all must not clear its task list: " + joined2,
    )


def test_runner_submit_with_one_arg() raises:
    """The submit_with_args variant passes exactly one positional argument.

    Only the two-argument variant was exercised — a dropped or
    mis-ordered single argument went unnoticed.
    """
    var runner = TaskRunner(max_workers=1)
    var got = Python.list()
    var py_fn = Python.evaluate("lambda seq: lambda a: seq.append(a)")(got)
    var future = runner.submit_with_args(py_fn, PythonObject("solo"))
    _ = Python.evaluate("lambda f: f.result()")(future)
    var n = Int(py=Python.evaluate("lambda x: len(x)")(got))
    assert_true(n == 1, "the task should run exactly once")
    var first = String(py=Python.evaluate("lambda x: x[0]")(got))
    assert_true(first == "solo", "the single arg must arrive intact, got " + first)
    runner.shutdown()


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


def test_history_record_lock_is_mutually_exclusive() raises:
    """The per-record lock serializes record(): acquire blocks a rival.

    ``record()`` is a Redis read-merge-write; two workers recording the
    same task used to interleave and lose attempts/timestamps (the
    status-index lrem/lpush pair could also leave the id in both
    indexes). The fix is a per-record lock (SET NX PX via Lua + an
    owner-checked release). Exclusion is pinned deterministically here —
    a data race would need luck (and Mojo-side threads) to observe; the
    lock's correctness is what the whole concurrency story rests on.
    """
    from nova.tasks.history import TaskHistory

    var h = TaskHistory.connect()
    var lock_key = "nova:tasks:history:lock:test-lock-case"
    var keys = List[String]()
    keys.append(lock_key^)
    var args1 = List[String]()
    args1.append("token-one")
    args1.append("5000")
    var args2 = List[String]()
    args2.append("token-two")
    args2.append("5000")
    var got1 = h._acquire_record_lock(keys, args1)
    assert_true(got1 == 1, "first acquire must succeed")
    var got2 = h._acquire_record_lock(keys, args2)
    assert_true(got2 == 0, "second acquire while held must fail")
    # Non-owner release happens WHILE the lock is held: an unchecked
    # delete would free someone else's lock and this would return 1.
    var released_wrong = h._release_record_lock(keys, args2)
    assert_true(released_wrong == 0, "non-owner release must be a no-op")
    var released = h._release_record_lock(keys, args1)
    assert_true(released == 1, "owner release must succeed")
    var got3 = h._acquire_record_lock(keys, args2)
    assert_true(got3 == 1, "acquire after release must succeed")
    _ = h._release_record_lock(keys, args2)


def test_history_record_merges_and_migrates_index() raises:
    """The record merges fields and moves the id between status indexes.

    Single-threaded regression for the merge the lock now guards: the
    second record must keep the first one's created_at, stamp
    finished_at, and leave the id in exactly the new status index.
    """
    from nova.tasks.history import TaskHistory

    var h = TaskHistory.connect()
    var tid = "merge-record-case"
    _ = h._client.lrem("nova:tasks:history:ids", 0, tid)
    _ = h._client.lrem("nova:tasks:history:status:running", 0, tid)
    _ = h._client.lrem("nova:tasks:history:status:succeeded", 0, tid)

    var m1 = TaskMessage(tid, "q", "{}", 1, 3, "2026-01-01T00:00:00Z")
    _ = h.record(m1, "running", "w1")
    var m2 = TaskMessage(tid, "q", "{}", 1, 3, "2026-01-01T00:00:00Z")
    _ = h.record(m2, "succeeded", "w1")

    var in_running = len(h._client.lrange("nova:tasks:history:status:running", 0, -1))
    var in_succeeded = len(
        h._client.lrange("nova:tasks:history:status:succeeded", 0, -1)
    )
    assert_true(
        in_running == 0,
        "id still in the running index after succeeding",
    )
    assert_true(
        in_succeeded == 1,
        "id missing from (or duplicated in) the succeeded index",
    )
    var rec = h.get(tid)
    if rec is None:
        raise Error("record vanished")
    assert_true(
        rec.value().status == "succeeded", "record status merged"
    )
    assert_true(
        rec.value().finished_at != "", "finished_at stamped"
    )
    _ = h._client.lrem("nova:tasks:history:ids", 0, tid)
    _ = h._client.lrem("nova:tasks:history:status:succeeded", 0, tid)


def main() raises:
    var tests = List[String]()
    tests.append("test_bg_empty")
    tests.append("test_bg_add_one")
    tests.append("test_bg_add_multiple")
    tests.append("test_bg_empty_run_all_noop")
    tests.append("test_bg_move_transfer")
    tests.append("test_bg_failure_swallowed_and_later_tasks_run")
    tests.append("test_runner_create")
    tests.append("test_runner_submit")
    tests.append("test_runner_submit_with_args")
    tests.append("test_runner_submit_with_one_arg")
    tests.append("test_runner_shutdown")
    tests.append("test_runner_multiple_submissions")
    tests.append("test_history_record_lock_is_mutually_exclusive")
    tests.append("test_history_record_merges_and_migrates_index")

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
            if name == "test_bg_failure_swallowed_and_later_tasks_run":
                test_bg_failure_swallowed_and_later_tasks_run()
            if name == "test_runner_create":
                test_runner_create()
            if name == "test_runner_submit":
                test_runner_submit()
            if name == "test_runner_submit_with_args":
                test_runner_submit_with_args()
            if name == "test_runner_submit_with_one_arg":
                test_runner_submit_with_one_arg()
            if name == "test_runner_shutdown":
                test_runner_shutdown()
            if name == "test_runner_multiple_submissions":
                test_runner_multiple_submissions()
            if name == "test_history_record_lock_is_mutually_exclusive":
                test_history_record_lock_is_mutually_exclusive()
            if name == "test_history_record_merges_and_migrates_index":
                test_history_record_merges_and_migrates_index()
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
