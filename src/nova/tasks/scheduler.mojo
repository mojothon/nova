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

from nova.core.clock import wall_clock_ms


# ── Python dict helpers ───────────────────────────────────────────────────


def _py_setitem(d: PythonObject, key: PythonObject, val: PythonObject) raises:
    _ = d.__setitem__(key, value=val)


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
    var _next_id: Int            # Mojo job-id counter (was a Python int)
    var _loop_fn: PythonObject   # injected scheduler-loop callable
    var _loop_source: String     # its source text (pinned by tests)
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
        var ns = Python.dict()
        var _exec = Python.import_module("builtins").exec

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
    # Field values use crontab semantics (Sunday = 0); Python's
    # weekday() is Monday = 0, so the match rotates by one below.
    dows = _nova_cron_field(fields[4], 0, 6)
    t = base + 60
    limit = base + 60 * 60 * 24 * 365 * 5
    while t <= limit:
        dt = _dt.datetime.fromtimestamp(t)
        if (dt.minute in mins and dt.hour in hours and dt.month in months
                and dt.day in doms and ((dt.weekday() + 1) % 7) in dows):
            return t
        t += 60
    raise ValueError('cron: no matching time within 5 years')
"""
        _ = _exec(PythonObject(next_cron_src), ns)

        var sched_loop_src = """def _nova_sched_loop(jobs, lock, running, executor, tick):
    import sys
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
                    except Exception as e:
                        # Never silent: a bad cron expression used to just
                        # quietly push the next run an hour out.
                        print('nova.scheduler: bad cron for job %r (%s), retrying in 3600s' % (jid, e), file=sys.stderr)
                        job['next'] = now + 3600
        for jid, job in due:
            try:
                executor.submit(job['fn'])
            except Exception as e:
                # Executor shutting down or saturated: the job is LOST this
                # tick. That must be visible, not swallowed.
                print('nova.scheduler: submit failed for job %r (%s)' % (jid, e), file=sys.stderr)
        time.sleep(tick)
"""
        _ = _exec(PythonObject(sched_loop_src), ns)

        self._loop_fn = ns.__getitem__(PythonObject("_nova_sched_loop"))
        self._loop_source = sched_loop_src
        self._next_cron_fn = ns.__getitem__(PythonObject("_nova_next_cron"))

        var _threading = Python.import_module("threading")
        var _cf = Python.import_module("concurrent.futures")
        self._jobs = Python.dict()
        self._lock = _threading.Lock()
        self._running = _threading.Event()
        self._next_id = 0
        self._executor = _cf.ThreadPoolExecutor(max_workers=max_workers)
        self._thread = PythonObject(None)
        self._tick = Float64(tick_ms) / 1000.0

    def _loop_src(self) raises -> String:
        """The injected loop source — tests pin it so a regression back to
        silent ``except: pass`` cannot land unnoticed."""
        return self._loop_source

    # ── Registration ──────────────────────────────────────────────────

    def add_every(mut self, job_fn: PythonObject, interval_ms: Int) raises -> Int:
        """Run *job_fn* every *interval_ms* milliseconds.

        *job_fn* is a zero-argument Python callable.  Returns the job
        id (usable with :meth:`remove`).
        """
        var now = Float64(wall_clock_ms()) / 1000.0

        var job = Python.dict()
        _py_setitem(job, PythonObject("fn"), job_fn)
        var interval_s = PythonObject(Float64(interval_ms) / 1000.0)
        _py_setitem(job, PythonObject("interval"), interval_s)
        _py_setitem(job, PythonObject("cron"), PythonObject(None))
        var next_t = PythonObject(now + Float64(interval_ms) / 1000.0)
        _py_setitem(job, PythonObject("next"), next_t)

        var jid = self._register(job_fn, job)
        return jid

    def _register(mut self, job_fn: PythonObject, job: PythonObject) raises -> Int:
        """Insert a job under the loop lock and mint its id.

        The scheduler thread iterates ``_jobs`` under ``_lock``; the
        registration paths used to write it bare, so a concurrent
        ``add_*`` could trip the dict-iteration RuntimeError on
        CPython 3.13+, and the unlocked ``_next_id`` read-modify-write
        could hand the same id to two threads (a later ``remove`` then
        killed the wrong job).
        """
        var jid: Int
        _ = self._lock.acquire()
        try:
            jid = self._next_id
            self._next_id = jid + 1
            _py_setitem(self._jobs, PythonObject(jid), job)
        except e:
            _ = self._lock.release()
            raise e
        _ = self._lock.release()
        return jid

    def add_cron(mut self, job_fn: PythonObject, expr: String) raises -> Int:
        """Run *job_fn* on the cron schedule *expr* (5 fields).

        The first run happens at the next matching minute.  Returns the
        job id.
        """
        var now = Float64(wall_clock_ms()) / 1000.0
        var next_t = self._next_cron_fn(PythonObject(expr), PythonObject(now))

        var job = Python.dict()
        _py_setitem(job, PythonObject("fn"), job_fn)
        _py_setitem(job, PythonObject("interval"), PythonObject(None))
        _py_setitem(job, PythonObject("cron"), PythonObject(expr))
        _py_setitem(job, PythonObject("next"), next_t)

        var jid = self._register(job_fn, job)
        return jid

    def remove(mut self, job_id: Int) raises:
        """Remove a job by id (no-op if absent)."""
        _ = self._lock.acquire()
        try:
            _ = self._jobs.pop(PythonObject(job_id), Python.none())
        except e:
            _ = self._lock.release()
            raise e
        _ = self._lock.release()

    # ── Lifecycle ─────────────────────────────────────────────────────

    def start(mut self) raises:
        """Start the scheduler thread (idempotent)."""
        if self.is_running():
            return
        _ = self._running.set()
        var threading = Python.import_module("threading")
        var b = Python.import_module("builtins")
        var args = Python.list()
        _ = args.append(self._jobs)
        _ = args.append(self._lock)
        _ = args.append(self._running)
        _ = args.append(self._executor)
        _ = args.append(PythonObject(self._tick))
        self._thread = threading.Thread(
            target=self._loop_fn, args=b.tuple(args), daemon=PythonObject(True)
        )
        _ = self._thread.start()

    def stop(mut self) raises:
        """Stop the scheduler thread and join it (idempotent)."""
        if not self.is_running():
            return
        _ = self._running.clear()
        var b = Python.import_module("builtins")
        var is_none = Int(
            py=Python.int(b.id(self._thread) == b.id(Python.none()))
        )
        if is_none == 0:
            _ = self._thread.join(PythonObject(2.0))
            self._thread = PythonObject(None)

    def is_running(self) raises -> Bool:
        """True while the scheduler thread is active."""
        return Int(py=Python.int(self._running.is_set())) == 1

    def job_count(self) raises -> Int:
        """Number of registered jobs."""
        return Int(py=Python.int(self._jobs.__len__()))

    # ── Teardown ──────────────────────────────────────────────────────

    def __deinit__(deinit self):
        """Best-effort stop (no exceptions)."""
        try:
            if Int(py=Python.int(self._running.is_set())) == 1:
                _ = self._running.clear()
        except:
            pass
