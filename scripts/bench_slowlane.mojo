"""Nova slow-endpoint benchmark server: fast-path latency behind a slow route.

Serves two **raw** (pure-Mojo) routes so the comparison isolates the
reactor rather than the framework pipeline:

* ``/fast`` — answers immediately; always inline on the reactor.
* ``/slow`` — spins for ``SLOW_MS``; inline or parked on a worker
  pthread depending on the offload mode.

The mode is read from the ``--offload`` flag **or** the
``BENCH_OFFLOAD=1`` environment variable (multi-worker children are
re-spawned as ``<binary> --worker`` and only inherit the environment,
so a flag alone would not reach them).

Run ``scripts/bench_slowlane.sh`` to drive this with wrk; this file
only provides the server.  Process modes mirror ``src/main.mojo``
(single-process, ``--worker``, ``--workers N``) and ``reuse_port`` is
always on so the driver can stack processes on one port.

Usage::

    pixi run mojo run -I src scripts/bench_slowlane.mojo
    BENCH_OFFLOAD=1 pixi run mojo run -I src scripts/bench_slowlane.mojo
"""

from std.python import Python, PythonObject
from std.time import perf_counter_ns

from nova.app import Nova
from nova.http import Request, Response, text
from nova.worker import (
    is_worker_mode, parse_workers_arg, worker_count, cpu_count,
    spawn_workers, master_monitor, _read_arg_list,
)

comptime SLOW_MS: Int = 60
"""How long ``/slow`` occupies its thread — one slow query."""

comptime PORT: Int = 8099
"""Bench port (off the ranges used by the test suites)."""


def _offload_enabled() raises -> Bool:
    """``True`` when ``--offload`` was passed or ``BENCH_OFFLOAD=1``."""
    var argv = _read_arg_list()
    var check = Python.evaluate("lambda a: '--offload' in a")
    if Int(py=Python.int(check(argv))) == 1:
        return True
    var env = Python.evaluate(
        "lambda: __import__('os').environ.get('BENCH_OFFLOAD', '0')"
    )
    return String(env()) == "1"


def _spin_ms(ms: Int):
    """Busy-wait *ms* milliseconds — pure Mojo: no Python, no sleeping."""
    var deadline = perf_counter_ns() + ms * 1_000_000
    while perf_counter_ns() < deadline:
        pass


def slow(req: Request) raises -> Response:
    """Slow endpoint: occupies its thread for ``SLOW_MS``."""
    _spin_ms(SLOW_MS)
    return text("slow")


def fast(req: Request) raises -> Response:
    """Fast endpoint: answers immediately."""
    return text("ok")


def _build_app(offload: Bool) raises -> Nova:
    """Register both routes; only ``/slow`` is ever parked."""
    var app = Nova()
    app.raw_get("/slow", slow, offload=offload)
    app.raw_get("/fast", fast, offload=False)
    return app^


def main() raises:
    var offload = _offload_enabled()
    var mode = "offload" if offload else "inline"

    if is_worker_mode():
        var wapp = _build_app(offload)
        wapp.run(host="127.0.0.1", port=PORT, reuse_port=True)
        return

    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print("bench: [master] mode=" + mode + " workers=" + String(num))
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    print(
        "bench: single-process mode=" + mode + " port=" + String(PORT)
        + " (cores=" + String(cpu_count()) + ")"
    )
    var app = _build_app(offload)
    app.run(host="127.0.0.1", port=PORT, reuse_port=True)
