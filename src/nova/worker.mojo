"""
Multi-process worker management for Nova.

Implements a master/worker prefork model:
- Master spawns N child processes via ``subprocess.Popen``.
- Each worker binds the same port with ``SO_REUSEPORT``.
- Kernel distributes incoming connections across workers.
- Master monitors worker health and restarts crashed workers.
- Graceful shutdown: master sends SIGTERM to all workers on exit.

CLI arguments are read from ``/proc/self/cmdline`` since ``sys.argv``
is empty in compiled Mojo binaries.

Usage in ``main.mojo``::

    from nova.worker import is_worker_mode, parse_workers_arg
    from nova.worker import worker_count, spawn_workers, master_monitor, cpu_count

    if is_worker_mode():
        app.run(host, port, reuse_port=True)
    else:
        var num = worker_count(parse_workers_arg())
        var workers = spawn_workers(num)
        master_monitor(workers)
"""

from std.python import Python, PythonObject
from std.os import getenv
from std.collections import List

from flare.runtime._libc_time import libc_nanosleep_ms

from nova.core.fsio import read_file_split_nul


# ── Helpers ──────────────────────────────────────────────────


def _os() raises -> PythonObject:
    return Python.import_module("os")


def _subprocess() raises -> PythonObject:
    return Python.import_module("subprocess")


def _psutil() raises -> PythonObject:
    return Python.import_module("psutil")


def _signal() raises -> PythonObject:
    return Python.import_module("signal")


def _read_arg_list() raises -> List[String]:
    """Return command-line arguments.

    Reads ``/proc/self/cmdline`` (null-separated) — the only reliable
    way to get CLI args in a compiled Mojo binary.
    """
    return read_file_split_nul("/proc/self/cmdline")


def _inherit_env() raises -> PythonObject:
    """Return a copy of current process environment as Python dict."""
    var copy_env = Python.evaluate("lambda e: dict(e)")
    return copy_env(_os().environ)


# ── CLI helpers ──────────────────────────────────────────────


def is_worker_mode() raises -> Bool:
    """Return ``True`` when this process was spawned as a worker.

    Two orchestrators set the mark and both mean the same thing to the
    app: someone else already owns the port, so bind it with
    ``SO_REUSEPORT``. ``--worker`` is what :func:`spawn_workers` puts on
    the child's command line; ``NOVA_WORKER`` is the environment mark
    used by ``nova serve --workers``, whose children are plain ``./app``
    invocations with nothing distinctive in their argv.

    An app does not have to care: ``Nova.run`` asks this and turns the
    socket option on (see :mod:`nova.app`). Nothing before 4.1.2 ever
    called this function, which is exactly why ``--workers N`` needed
    every app to pass ``reuse_port=True`` by hand.
    """
    var argv = _read_arg_list()
    for a in argv:
        if a == "--worker":
            return True

    var mark = getenv("NOVA_WORKER", "")
    return mark != "" and mark != "0"


def parse_workers_arg() raises -> Int:
    """Parse ``--workers N`` from CLI args or ``NOVA_WORKERS`` env var.

    Returns 0 if neither is present.
    """
    var argv = _read_arg_list()
    for i in range(len(argv)):
        if argv[i] == "--workers" and i + 1 < len(argv):
            return Int(argv[i + 1])

    var env = getenv("NOVA_WORKERS", "0")
    return Int(env)


def _binary_path() raises -> String:
    """Return the path to this binary (argv[0] from /proc/self/cmdline).

    Falls back to ``NOVA_BINARY`` env var for mojo-run dev mode.
    """
    var argv = _read_arg_list()
    var str0 = String()
    if len(argv) > 0:
        str0 = argv[0]

    if str0 != "" and str0 != "mojo" and not str0.endswith(".mojo"):
        return str0

    var env_val = getenv("NOVA_BINARY", "")
    if env_val != "":
        return env_val

    return str0


def cpu_count() raises -> Int:
    """Return the number of logical CPU cores."""
    var count = _os().cpu_count()
    var is_none = Python.evaluate("lambda o: o is None")(count)
    if Int(py=Python.int(is_none)) == 1:
        try:
            var psutil = _psutil()
            return Int(py=Python.int(psutil.cpu_count(logical=True)))
        except:
            return 4
    return Int(py=Python.int(count))


def worker_count(num: Int) raises -> Int:
    """Normalise user-supplied worker count.

    - 0 or negative → ``cpu_count()``
    - positive → as-is (minimum 1)
    """
    var n = num
    if n <= 0:
        n = cpu_count()
    if n < 1:
        n = 1
    return n


# ── Process spawning ─────────────────────────────────────────


def spawn_workers(num_workers: Int) raises -> PythonObject:
    """Launch *num_workers* child processes.

    Each child runs ``<binary> --worker`` with the parent's environment
    inherited so that shared libraries (libflare_tls.so, etc.) and
    Python modules are discoverable.

    Returns a Python ``list[Popen]``.
    """
    var subprocess = _subprocess()
    var binary = _binary_path()
    var env = _inherit_env()
    # Mark the children: nothing else tells them the port is shared.
    env["NOVA_WORKER"] = PythonObject("1")

    var cmd = Python.list()
    _ = cmd.append(binary)
    _ = cmd.append("--worker")

    print("[Master] Spawning:", binary, "--worker")

    var workers = Python.list()
    for i in range(num_workers):
        var proc = subprocess.Popen(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=None,
            stderr=None,
        )
        _ = workers.append(proc)
        print("[Master] Worker", i + 1, "spawned — PID", proc.pid)

    return workers^


# ── Master monitor loop ──────────────────────────────────────


def master_monitor(workers: PythonObject) raises:
    """Monitor worker processes; restart on crash; graceful shutdown.

    Checks for terminated workers every 500 ms via ``poll()``.
    Restarts any worker that exited.  On KeyboardInterrupt or other
    signal, sends SIGTERM to all workers and waits for exit.

    Args:
        workers: Python ``list[Popen]`` from ``spawn_workers()``.
    """
    var subprocess = _subprocess()
    var env = _inherit_env()
    var get_len = Python.evaluate("lambda w: len(w)")
    var num_workers = Int(py=Python.int(get_len(workers)))

    print("[Master] Monitoring", num_workers, "workers... (Ctrl+C to stop)")

    # Route SIGTERM through the same graceful path as Ctrl+C.  Python's
    # default SIGTERM handler exits the master immediately, skipping the
    # `except` cleanup below and leaking every worker child — exactly what
    # happened when the test harness `kill`ed the master PID: four
    # `--worker` processes survived and kept :8080 occupied.  Installing
    # `default_int_handler` for SIGTERM turns it into a KeyboardInterrupt,
    # which the monitor loop already handles (SIGTERM → workers → 10s →
    # SIGKILL).
    var signal_mod = _signal()
    _ = signal_mod.signal(signal_mod.SIGTERM, signal_mod.default_int_handler)

    var cmd_template = PythonObject()
    if num_workers > 0:
        cmd_template = workers[0].args

    while True:
        try:
            for i in range(num_workers):
                var proc = workers[i]
                var retcode = proc.poll()
                var is_none = Python.evaluate("lambda o: o is None")
                if Int(py=Python.int(is_none(retcode))) == 1:
                    continue

                var exit_code = Int(py=Python.int(retcode))
                print(
                    "[Master] Worker PID", proc.pid,
                    "exited with code", exit_code, "- restarting..."
                )

                var new_proc = subprocess.Popen(
                    cmd_template,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=None,
                    stderr=None,
                )
                workers[i] = new_proc
                print("[Master] Restarted worker - new PID", new_proc.pid)

            _ = libc_nanosleep_ms(500)

        except e:
            print("\n[Master] Shutting down...")
            _shutdown_workers(workers)
            break


def _shutdown_workers(workers: PythonObject) raises:
    """Send SIGTERM to all workers and wait up to 10 seconds."""
    var get_len = Python.evaluate("lambda w: len(w)")
    var count = Int(py=Python.int(get_len(workers)))

    for i in range(count):
        try:
            _ = workers[i].terminate()
        except:
            pass

    print("[Master] Sent SIGTERM to all workers. Waiting for exit...")

    for _ in range(20):
        var all_dead = True
        for i in range(count):
            try:
                var retcode = workers[i].poll()
                var is_none = Python.evaluate("lambda o: o is None")
                if Int(py=Python.int(is_none(retcode))) == 1:
                    all_dead = False
            except:
                pass
        if all_dead:
            break
        _ = libc_nanosleep_ms(500)

    for i in range(count):
        try:
            var retcode = workers[i].poll()
            var is_none = Python.evaluate("lambda o: o is None")
            if Int(py=Python.int(is_none(retcode))) == 1:
                _ = workers[i].kill()
        except:
            pass

    print("[Master] All workers terminated.")
