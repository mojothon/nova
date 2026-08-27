"""Cron / interval task scheduling for Nova.

``TaskScheduler`` adds periodic execution to the background-task
system: register a zero-argument Python callable with either a
fixed-interval schedule (``add_every``) or a cron expression
(``add_cron``), then ``start()`` a lightweight Python daemon thread
that checks due jobs on a tick and submits them to an internal
``ThreadPoolExecutor``.

Supported cron syntax (five fields)::

    * * * * *
    │ │ │ │ └── day of week   (0-6, Sunday = 0)
    │ │ │ └──── month         (1-12)
    │ │ └────── day of month  (1-31)
    │ └──────── hour          (0-23)
    └────────── minute        (0-59)

Each field accepts ``*``, ``*/n``, ``a,b``, ``a-b`` and ``a-b/n``.

Quick start::

    from nova.tasks import TaskScheduler

    var sched = TaskScheduler(max_workers=4)
    sched.add_every(poll_python_fn, interval_ms=5_000)   # every 5s
    sched.add_cron(cleanup_python_fn, "*/15 * * * *")    # every 15 min
    sched.start()

The scheduler is best-effort: a handler that raises is dropped for
that tick (exceptions do not stop the loop), and cron lookahead is
capped at five years.  Call ``stop()`` (or let the struct deinit) to
shut the thread down.
"""

from std.collections import List
from std.python import Python, PythonObject


# ── Python dict helpers ───────────────────────────────────────────────────


def _py_setitem(d: PythonObject, key: PythonObject, val: PythonObject) raises:
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(d, key, val)


def _py_get(d: PythonObject, key: PythonObject) raises -> PythonObject:
    return Python.evaluate("lambda d, k: d[k]")(d, key)


# ── Scheduler ─────────────────────────────────────────────────────────────


struct TaskScheduler(Movable):
    """Periodic task runner backed by a Python scheduling thread.

    See the module docstring for cron syntax and lifecycle notes.
    """

    var _jobs: PythonObject      # Python dict[int -> job dict]
    var _lock: PythonObject      # threading.Lock
    var _running: PythonObject   # threading.Event
    var _executor: PythonObject  # concurrent.futures.ThreadPoolExecutor
    var _thread: PythonObject    # scheduler loop thread (None until start)
    var _next_id: PythonObject   # Python int job-id counter
    var _loop_fn: PythonObject   # injected scheduler-loop callable
    var _next_cron_fn: PythonObject  # injected cron next-time callable
    var _tick: Float64           # scheduler loop period (seconds)

    def __init__(out self, max_workers: Int = 4, tick_ms: Int = 200) raises:
        """Create a scheduler.

        Args:
            max_workers: Size of the executor that runs due jobs.
            tick_ms: How often the scheduler loop checks for due jobs.
        """
        # Inject the Python scheduling helpers into a fresh namespace.
        # (Sources are local strings: Mojo has no module-level globals.)
        var ns = Python.evaluate("lambda: dict()")()
        var _exec = Python.evaluate("lambda c, n: exec(c, n)")

        var cron_field_src = """def _nova_cron_field(f, lo, hi):
    out = set()
    for part in f.split(','):
        if part == '*':
            a, b, step = lo, hi, 1
        elif part.startswith('*/'):
            step = int(part[2:])
            a, b = lo, hi
        elif '-' in part:
            seg = part.split('/')
            rng = seg[0].split('-')
            a, b = int(rng[0]), int(rng[1])
            step = int(seg[1]) if len(seg) > 1 else 1
        else:
            out.add(int(part))
            continue
        for v in range(a, b + 1, step):
            out.add(v)
    return out
"""
        _ = _exec(PythonObject(cron_field_src), ns)

        var next_cron_src = """def _nova_next_cron(expr, base):
    import datetime as _dt
    fields = expr.split()
    if len(fields) != 5:
        raise ValueError('cron: expected 5 fields (min hour dom mon dow)')
    mins = _nova_cron_field(fields[0], 0, 59)
    hours = _nova_cron_field(fields[1], 0, 23)
    doms = _nova_cron_field(fields[2], 1, 31)
    months = _nova_cron_field(fields[3], 1, 12)
    dows = _nova_cron_field(fields[4], 0, 6)
    t = base + 60
    limit = base + 60 * 60 * 24 * 365 * 5
    while t <= limit:
        dt = _dt.datetime.fromtimestamp(t)
        if (dt.minute in mins and dt.hour in hours and dt.month in months
                and dt.day in doms and dt.weekday() in dows):
            return t
        t += 60
    raise ValueError('cron: no matching time within 5 years')
"""
        _ = _exec(PythonObject(next_cron_src), ns)

        var sched_loop_src = """def _nova_sched_loop(jobs, lock, running, executor, tick):
    import time
    while running.is_set():
        now = time.time()
        with lock:
            due = [(jid, job) for jid, job in list(jobs.items())
                   if job['next'] <= now]
            for jid, job in due:
                if job['interval'] is not None:
                    job['next'] = now + job['interval']
                else:
                    try:
                        job['next'] = _nova_next_cron(job['cron'], now)
                    except Exception:
                        job['next'] = now + 3600
        for jid, job in due:
            try:
                executor.submit(job['fn'])
            except Exception:
                pass
        time.sleep(tick)
"""
        _ = _exec(PythonObject(sched_loop_src), ns)

        var _get = Python.evaluate("lambda d, k: d[k]")
        self._loop_fn = _get(ns, PythonObject("_nova_sched_loop"))
        self._next_cron_fn = _get(ns, PythonObject("_nova_next_cron"))

        var _threading = Python.import_module("threading")
        var _cf = Python.import_module("concurrent.futures")
        self._jobs = Python.evaluate("lambda: {}")()
        self._lock = _threading.Lock()
        self._running = _threading.Event()
        self._next_id = Python.evaluate("lambda: 0")()
        self._executor = _cf.ThreadPoolExecutor(max_workers=max_workers)
        self._thread = Python.evaluate("lambda: None")()
        self._tick = Float64(tick_ms) / 1000.0

    # ── Registration ──────────────────────────────────────────────────

    def add_every(mut self, job_fn: PythonObject, interval_ms: Int) raises -> Int:
        """Run *job_fn* every *interval_ms* milliseconds.

        *job_fn* is a zero-argument Python callable.  Returns the job
        id (usable with :meth:`remove`).
        """
        var time_mod = Python.import_module("time")
        var _now = Python.evaluate("lambda t: t.time()")
        var now = _now(time_mod)

        var job = Python.evaluate("lambda: {}")()
        _py_setitem(job, PythonObject("fn"), job_fn)
        var interval_s = PythonObject(Float64(interval_ms) / 1000.0)
        _py_setitem(job, PythonObject("interval"), interval_s)
        _py_setitem(job, PythonObject("cron"), Python.evaluate("lambda: None")())
        var next_t = Python.evaluate("lambda n, iv: n + iv")(now, interval_s)
        _py_setitem(job, PythonObject("next"), next_t)

        var jid = Int(py=self._next_id)
        self._next_id = Python.evaluate("lambda i: i + 1")(self._next_id)
        _py_setitem(self._jobs, PythonObject(jid), job)
        return jid

    def add_cron(mut self, job_fn: PythonObject, expr: String) raises -> Int:
        """Run *job_fn* on the cron schedule *expr* (5 fields).

        The first run happens at the next matching minute.  Returns the
        job id.
        """
        var time_mod = Python.import_module("time")
        var _now = Python.evaluate("lambda t: t.time()")
        var now = _now(time_mod)
        var next_t = Python.evaluate(
            "lambda f, e, n: f(e, n)"
        )(self._next_cron_fn, PythonObject(expr), now)

        var job = Python.evaluate("lambda: {}")()
        _py_setitem(job, PythonObject("fn"), job_fn)
        _py_setitem(job, PythonObject("interval"), Python.evaluate("lambda: None")())
        _py_setitem(job, PythonObject("cron"), PythonObject(expr))
        _py_setitem(job, PythonObject("next"), next_t)

        var jid = Int(py=self._next_id)
        self._next_id = Python.evaluate("lambda i: i + 1")(self._next_id)
        _py_setitem(self._jobs, PythonObject(jid), job)
        return jid

    def remove(mut self, job_id: Int) raises:
        """Remove a job by id (no-op if absent)."""
        var _pop = Python.evaluate("lambda d, k: d.pop(k, None)")
        _ = _pop(self._jobs, PythonObject(job_id))

    # ── Lifecycle ─────────────────────────────────────────────────────

    def start(mut self) raises:
        """Start the scheduler thread (idempotent)."""
        if self.is_running():
            return
        _ = self._running.set()
        var _spawn = Python.evaluate(
            "lambda f, j, l, r, e, t: "
            "__import__('threading').Thread("
            "target=f, args=(j, l, r, e, t), daemon=True)"
        )
        self._thread = _spawn(
            self._loop_fn,
            self._jobs,
            self._lock,
            self._running,
            self._executor,
            PythonObject(self._tick),
        )
        _ = self._thread.start()

    def stop(mut self) raises:
        """Stop the scheduler thread and join it (idempotent)."""
        if not self.is_running():
            return
        _ = self._running.clear()
        var is_none = Int(
            py=Python.evaluate("lambda o: int(o is None)")(self._thread),
        )
        if is_none == 0:
            var _join = Python.evaluate("lambda t: t.join(2.0)")
            _ = _join(self._thread)
            self._thread = Python.evaluate("lambda: None")()

    def is_running(self) raises -> Bool:
        """True while the scheduler thread is active."""
        var _is_set = Python.evaluate("lambda e: int(e.is_set())")
        return Int(py=_is_set(self._running)) == 1

    def job_count(self) raises -> Int:
        """Number of registered jobs."""
        var _len = Python.evaluate("lambda d: len(d)")
        return Int(py=_len(self._jobs))

    # ── Teardown ──────────────────────────────────────────────────────

    def __deinit__(deinit self):
        """Best-effort stop (no exceptions)."""
        try:
            var _is_set = Python.evaluate("lambda e: int(e.is_set())")
            if Int(py=_is_set(self._running)) == 1:
                _ = self._running.clear()
        except:
            pass
