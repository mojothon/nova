"""Tests for ``nova.tasks.TaskScheduler`` — cron / interval scheduling."""

from std.collections import List
from std.python import Python, PythonObject

from nova.tasks import TaskScheduler


# ── Helpers ───────────────────────────────────────────────────────────────


def _sleep_ms(ms: Float64) raises:
    var time = Python.import_module("time")
    _ = Python.evaluate(
        "lambda t, s: t.sleep(s / 1000.0)"
    )(time, PythonObject(ms))


def _py_len(x: PythonObject) raises -> Int:
    return Int(py=Python.evaluate("lambda x: len(x)")(x))


def _make_counter() raises -> PythonObject:
    """Return [counter_list, zero-arg python fn]; fn increments counter."""
    var counter = Python.list()
    var job_fn = Python.evaluate(
        "lambda c: (lambda: c.append(1))"
    )(counter)
    var pair = Python.list()
    _ = pair.append(counter)
    _ = pair.append(job_fn)
    return pair


def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


# ── Tests ─────────────────────────────────────────────────────────────────


def test_interval_runs_periodically() raises:
    """`add_every(120ms)` fires multiple times over ~1.2s."""
    var sched = TaskScheduler(max_workers=2, tick_ms=50)
    var pair = _make_counter()
    var counter = pair[PythonObject(0)]
    _ = sched.add_every(pair[PythonObject(1)], 120)
    sched.start()
    try:
        _sleep_ms(1300.0)
        var n = _py_len(counter)
        assert_true(n >= 5, "expected >= 5 firings, got " + String(n))
        assert_true(n <= 30, "expected <= 30 firings, got " + String(n))
    finally:
        sched.stop()


def test_remove_stops_job() raises:
    """A removed job stops firing."""
    var sched = TaskScheduler(max_workers=2, tick_ms=50)
    var pair = _make_counter()
    var counter = pair[PythonObject(0)]
    var jid = sched.add_every(pair[PythonObject(1)], 80)
    sched.start()
    try:
        _sleep_ms(500.0)
        sched.remove(jid)
        var count_at_remove = _py_len(counter)
        _sleep_ms(600.0)
        var count_later = _py_len(counter)
        assert_true(
            count_later == count_at_remove,
            "job should not fire after remove()",
        )
    finally:
        sched.stop()


def test_cron_next_time_computation() raises:
    """`cron` next-time: 5 fields, wildcards, steps."""
    var sched = TaskScheduler()
    var time_mod = Python.import_module("time")
    var now = Float64(py=Python.float(
        Python.evaluate("lambda t: t.time()")(time_mod),
    ))

    # "* * * * *" → next run within 60s
    var next_every = Float64(py=Python.float(
        Python.evaluate("lambda f, e, n: f(e, n)")(
            sched._next_cron_fn, PythonObject("* * * * *"), PythonObject(now),
        ),
    ))
    assert_true(next_every > Float64(now), "next should be in the future")
    assert_true(
        next_every <= Float64(now) + 60.0, "next should be within 60s"
    )

    # "*/5 * * * *" → minute is a multiple of 5
    var next5 = Float64(py=Python.float(
        Python.evaluate("lambda f, e, n: f(e, n)")(
            sched._next_cron_fn, PythonObject("*/5 * * * *"), PythonObject(now),
        ),
    ))
    var time_dt = Python.import_module("datetime")
    var dt = Python.evaluate("lambda m, t: m.datetime.fromtimestamp(t)")(
        time_dt, PythonObject(next5),
    )
    var minute = Int(py=Python.evaluate("lambda d: d.minute")(dt))
    assert_true(minute % 5 == 0, "*/5 next minute should be a multiple of 5")

    # invalid expression raises
    var raised = False
    try:
        var _ = Python.evaluate("lambda f, e, n: f(e, n)")(
            sched._next_cron_fn, PythonObject("bad expr"), PythonObject(now),
        )
    except:
        raised = True
    assert_true(raised, "invalid cron expression should raise")


def test_cron_job_fires_at_next_minute() raises:
    """A cron job scheduled for the next minute fires exactly once.

    NOTE: intentionally NOT wired into the runner below — the '* * *
    * *' schedule only fires at the next minute boundary, so this
    test can block for up to 60s. It is kept as a manual/checkable
    witness; if you wire it in, expect the suite to slow by up to a
    minute. It is the only unwired test function in this file (210
    轮 runner 审计确认,其余全部经 main 直调执行).
    """
    var sched = TaskScheduler(max_workers=2, tick_ms=100)
    var pair = _make_counter()
    var counter = pair[PythonObject(0)]
    # "* * * * *" → fires within the next 60s, once per minute
    _ = sched.add_cron(pair[PythonObject(1)], "* * * * *")
    sched.start()
    try:
        # Wait until just past a minute boundary (worst case ~61s).
        var time_mod = Python.import_module("time")
        var now = Float64(py=Python.float(
            Python.evaluate("lambda t: t.time()")(time_mod),
        ))
        var to_next_min = 60.0 - (now - Float64(Int(now) / 60 * 60)) + 2.0
        _sleep_ms(to_next_min * 1000.0)
        var n = _py_len(counter)
        assert_true(n >= 1, "cron job should have fired at least once")
    finally:
        sched.stop()


def test_job_exception_does_not_kill_loop() raises:
    """A throwing job does not stop the scheduler loop."""
    var sched = TaskScheduler(max_workers=2, tick_ms=50)
    var pair = _make_counter()
    var counter = pair[PythonObject(0)]
    var bad_fn = Python.evaluate(
        "lambda: (_ for _ in ()).throw(RuntimeError('job boom'))"
    )
    _ = sched.add_every(bad_fn, 80)
    _ = sched.add_every(pair[PythonObject(1)], 80)
    sched.start()
    try:
        _sleep_ms(700.0)
        var n = _py_len(counter)
        assert_true(n >= 2, "healthy job should keep firing, got " + String(n))
    finally:
        sched.stop()


def test_lifecycle_idempotent() raises:
    """Start/stop are idempotent; job_count tracks registrations."""
    var sched = TaskScheduler()
    sched.start()
    sched.start()
    assert_true(sched.is_running(), "should be running after start")
    var pair = _make_counter()
    _ = sched.add_every(pair[PythonObject(1)], 1000)
    assert_true(sched.job_count() == 1, "job_count should be 1")
    sched.stop()
    sched.stop()
    assert_true(not sched.is_running(), "should be stopped after stop")


def test_loop_never_swallows_errors_silently() raises:
    """The injected loop reports submit/cron failures on stderr.

    Both failure paths used to be bare ``except: pass``: a saturated or
    shutting-down executor lost jobs silently, and a bad cron expression
    just pushed the next run an hour out with no trace. The loop runs on
    a background thread, so stderr is the only observable channel — this
    test pins the generated source (same shape as the PARALLEL_MAX_WORKERS
    pin): a regression back to ``pass`` must fail here.
    """
    var sched = TaskScheduler()
    var src = sched._loop_src()
    # Pin the warnings themselves, not the absence of ``pass``: the loop
    # source carries the file's CRLF line endings, so line-shaped patterns
    # are brittle, and silencing a branch necessarily deletes its print.
    assert_true(
        src.find("submit failed for job") >= 0,
        "submit path lost its failure warning",
    )
    assert_true(
        src.find("bad cron for job") >= 0,
        "cron path lost its failure warning",
    )


def test_cron_dow_sunday_is_zero() raises:
    """`0` in the day-of-week field means Sunday (crontab semantics).

    The matcher compares against Python's ``weekday()`` (Monday = 0),
    so the documented "Sunday = 0" mapping needs a +1 % 7 rotation.
    A regression here silently shifts every dow-restricted schedule
    by one day.
    """
    var sched = TaskScheduler()
    var dt_mod = Python.import_module("datetime")
    # 2026-11-09 12:00 local is a Monday; "0 0 * * 0" is Sunday 00:00.
    var base = Python.evaluate(
        "lambda m: m.datetime(2026, 11, 9, 12, 0, 0).timestamp()"
    )(dt_mod)
    var nxt = Python.evaluate("lambda f, e, n: f(e, n)")(
        sched._next_cron_fn, PythonObject("0 0 * * 0"), base,
    )
    var wd = Int(py=Python.evaluate(
        "lambda m, t: m.datetime.fromtimestamp(t).weekday()"
    )(dt_mod, nxt))
    assert_true(wd == 6, "dow 0 must match Sunday, got weekday " + String(wd))

    var nxt_mon = Python.evaluate("lambda f, e, n: f(e, n)")(
        sched._next_cron_fn, PythonObject("0 0 * * 1"), base,
    )
    var wd_mon = Int(py=Python.evaluate(
        "lambda m, t: m.datetime.fromtimestamp(t).weekday()"
    )(dt_mod, nxt_mon))
    assert_true(
        wd_mon == 0,
        "dow 1 must match Monday, got weekday " + String(wd_mon),
    )


# ── Test runner ───────────────────────────────────────────────────────────


def test_job_bookkeeping_and_cron_validation() raises:
    """Ids advance, remove() tolerates absence, and cron syntax is graded.

    Two ``add_every`` calls must mint *different* ids — a stuck counter
    hands both jobs id 0 and a later ``remove`` kills the wrong one.
    Removing an absent id is a documented no-op, not a KeyError.  And a
    cron expression with the wrong field count is refused by name; a
    silent accept would schedule a job that never fires.
    """
    var sched = TaskScheduler(max_workers=2, tick_ms=50)
    var pair_a = _make_counter()
    var pair_b = _make_counter()

    var jid_a = sched.add_every(pair_a[PythonObject(1)], 5000)
    var jid_b = sched.add_every(pair_b[PythonObject(1)], 5000)
    assert_true(
        jid_b == jid_a + 1,
        "job ids advance, got " + String(jid_a) + " then " + String(jid_b),
    )
    assert_true(sched.job_count() == 2, "two jobs are registered")

    # Removing an absent id is a no-op.
    sched.remove(9999)
    assert_true(
        sched.job_count() == 2, "removing an absent id leaves jobs alone"
    )

    sched.remove(jid_a)
    assert_true(sched.job_count() == 1, "remove() drops exactly one job")
    sched.remove(jid_b)

    # A malformed cron expression is refused by name.
    var refused = ""
    try:
        _ = sched.add_cron(pair_a[PythonObject(1)], "*/5")
    except e:
        refused = String(e)
    assert_true(
        refused.find("5 fields") >= 0,
        "a 4-field cron expression is refused by name: " + refused,
    )


def main() raises:
    var tests = List[String]()
    tests.append("test_interval_runs_periodically")
    tests.append("test_remove_stops_job")
    tests.append("test_cron_next_time_computation")
    tests.append("test_job_exception_does_not_kill_loop")
    tests.append("test_lifecycle_idempotent")
    tests.append("test_loop_never_swallows_errors_silently")
    tests.append("test_cron_dow_sunday_is_zero")
    tests.append("test_job_bookkeeping_and_cron_validation")

    var passed: Int = 0
    var failed: Int = 0

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_interval_runs_periodically":
                test_interval_runs_periodically()
            if name == "test_remove_stops_job":
                test_remove_stops_job()
            if name == "test_cron_next_time_computation":
                test_cron_next_time_computation()
            if name == "test_job_exception_does_not_kill_loop":
                test_job_exception_does_not_kill_loop()
            if name == "test_lifecycle_idempotent":
                test_lifecycle_idempotent()
            if name == "test_loop_never_swallows_errors_silently":
                test_loop_never_swallows_errors_silently()
            if name == "test_cron_dow_sunday_is_zero":
                test_cron_dow_sunday_is_zero()
            if name == "test_job_bookkeeping_and_cron_validation":
                test_job_bookkeeping_and_cron_validation()
            passed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate(
                "lambda s: __import__('sys').stdout.write(s)"
            )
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
