"""Regression net for the CLI serve launcher — ``cli.runner``,
``cli.interpreter`` and ``cli.nova_cli``.

``Runner`` (the process manager behind ``nova serve``) had zero direct
test references: the dev-server snapshot helpers are tested through
``test_hot_reload.mojo``, but the launcher itself — readiness probing,
worker lifecycle, exit-code normalisation — was never asserted.
Covered here, all offline:

* ``link_flags`` — non-empty and shaped ``-Xlinker -L<prefix>/lib
  -Xlinker -lpython<major>.<minor>`` (the flag set that keeps every
  server link from dying on ``PyGILState_Ensure``);
* ``_probe_port`` — ``True`` against a real listener, ``False`` on a
  dead port (outbound connect only, nothing bound);
* ``_exit_code_or_minus_one`` — ``None`` → ``-1`` (still running),
  an int → itself, and ``0`` stays ``0`` (a worker that exited
  successfully during startup is a failure, not "running");
* ``Runner`` worker lifecycle — two fake workers started, PIDs
  recorded, ``stop_workers`` terminates them all and clears the list;
* ``_first_exit_code`` — a worker that exits (even with 0) is
  reported, a list of live workers reads ``-1``;
* ``_await_ready`` — returns ``True`` quickly when the port has a
  listener, ``False`` fast when a worker has already died (never
  waiting out the 10 s readiness timeout);
* ``parse_and_run`` — the ``--help`` path exits 0.  ``run_cli``'s
  unknown-command branch is not injectable: Mojo reads the C-level
  argv, which Python cannot rewrite.
"""

from std.python import Python, PythonObject

from nova.cli.interpreter import (
    link_flags,
    py_executable,
    py_prefix,
    py_version,
    py_version_part,
)
from nova.cli.commands import parse_and_run
from nova.cli.runner import (
    Runner,
    _exit_code_or_minus_one,
    _probe_port,
    _sleep_ms_yielding,
)
from nova.testing.check import check
from nova.utils.logging import LOG_LEVEL_ERROR


def _tmpdir(prefix: String) raises -> String:
    var tmp = Python.import_module("tempfile")
    return String(py=tmp.mkdtemp(prefix=prefix))


def _listen_socket() raises -> PythonObject:
    """Bind a loopback listener; ``[0]`` is the port, ``[1]`` the socket."""
    var s = Python.import_module("socket")
    var sock = s.socket(s.AF_INET, s.SOCK_STREAM)
    var bind = Python.evaluate(
        "lambda sock: sock.bind(('127.0.0.1', 0))"
    )
    _ = bind(sock)
    _ = sock.listen(1)
    var out = Python.list()
    _ = out.append(sock.getsockname()[1])
    _ = out.append(sock)
    return out


def case_link_flags_shape() raises:
    var flags = link_flags()
    check(flags.byte_length() > 0, "link flags are non-empty")
    check(
        flags.find("-Xlinker -L") >= 0,
        "flags carry the lib dir: " + flags,
    )
    check(flags.find("-lpython") >= 0, "flags name libpython")


def case_interpreter_accessors_and_unknown_zero() raises:
    """The accessors are facts, not guesses — and ``0`` means unknown.

    Every caller must treat ``py_version_part == 0`` as a failure, so
    the fallback has to be reachable: an out-of-range index (not an
    import failure) also lands in the ``except`` arm.  The link flags
    must be built from the interpreter we are actually running
    against, not from hardcoded digits.
    """
    var ver = py_version()
    check(ver.byte_length() > 0, "sys.version is reachable")
    check(ver.find("3.") >= 0, "it is a Python 3: " + ver)

    var exe = py_executable()
    check(exe.byte_length() > 0, "sys.executable is reachable")
    check(exe.find("/") == 0, "the executable path is absolute: " + exe)

    var prefix = py_prefix()
    check(prefix.byte_length() > 0, "sys.prefix is reachable")
    check(prefix.find("/") == 0, "the prefix path is absolute: " + prefix)

    check(py_version_part(0) == 3, "the major version is 3")
    check(py_version_part(1) >= 14, "the minor is at least 14")
    check(
        py_version_part(9) == 0,
        "an out-of-range index answers 0 (unknown), got "
        + String(py_version_part(9)),
    )

    var flags = link_flags()
    check(
        flags.find("-Xlinker -L" + prefix + "/lib ") >= 0,
        "the -L path uses the real prefix: " + flags,
    )
    var want = "-lpython" + String(py_version_part(0)) + "."
        + String(py_version_part(1))
    check(
        flags.find(want) >= 0,
        "the -lpython name matches the running interpreter, want "
        + want
        + ": "
        + flags,
    )


def case_probe_port_listener_and_dead() raises:
    var ls = _listen_socket()
    var port = Int(py=ls[0])
    check(_probe_port(port), "open listener probes True")
    _ = ls[1].close()
    # A dead port answers False (outbound connect refused).
    var dead = _listen_socket()
    var dead_port = Int(py=dead[0])
    _ = dead[1].close()
    check(not _probe_port(dead_port), "closed port probes False")


def case_exit_code_none_is_minus_one() raises:
    var rc = _exit_code_or_minus_one(Python.none())
    check(rc == -1, "None (still running) reads -1")
    var py_int = PythonObject(3)
    check(_exit_code_or_minus_one(py_int) == 3, "int passes through")
    var zero = PythonObject(0)
    check(_exit_code_or_minus_one(zero) == 0, "0 stays 0, not -1")


def case_worker_lifecycle() raises:
    var d = _tmpdir("nova-runner-")
    var os_mod = Python.import_module("os")
    var saved_cwd = String(py=os_mod.getcwd())
    _ = os_mod.chdir(d)
    # A worker binary that stays alive: the runner starts "./<binary>".
    var script = Python.import_module("builtins").open("sleeper", "w")
    _ = script.write("#!/bin/sh" + chr(10) + "sleep 60" + chr(10))
    _ = script.close()
    _ = os_mod.chmod("sleeper", 493)  # 0o755

    var runner = Runner(entry="unused.mojo", binary="sleeper", workers=2)
    var procs = Python.list()
    runner.start_workers(procs)
    var b = Python.import_module("builtins")
    check(Int(py=b.len(procs)) == 2, "two workers started")

    runner.stop_workers(procs)
    check(Int(py=b.len(procs)) == 0, "stop clears the list")
    _ = os_mod.chdir(saved_cwd)
    _ = os_mod.remove(os_mod.path.join(d, "sleeper"))
    _ = os_mod.rmdir(d)


def case_first_exit_code_reports_dead() raises:
    var d = _tmpdir("nova-runner-")
    var os_mod = Python.import_module("os")
    var sh = _join(d, "quickexit")
    var saved_cwd = String(py=os_mod.getcwd())
    _ = os_mod.chdir(d)
    var script = Python.import_module("builtins").open("quickexit", "w")
    _ = script.write("#!/bin/sh" + chr(10) + "exit 7" + chr(10))
    _ = script.close()
    _ = os_mod.chmod("quickexit", 493)

    var runner = Runner(entry="unused.mojo", binary="quickexit", workers=1)
    var procs = Python.list()
    runner.start_workers(procs)
    var subprocess = Python.import_module("subprocess")
    _ = subprocess.run(["sleep", "1"])
    var rc = runner._first_exit_code(procs)
    check(rc == 7, "exited worker reports its code, got " + String(rc))
    runner.stop_workers(procs)
    _ = os_mod.chdir(saved_cwd)
    _ = os_mod.remove(os_mod.path.join(d, "quickexit"))
    _ = os_mod.rmdir(d)


def case_await_ready_true_on_listener() raises:
    var ls = _listen_socket()
    var port = Int(py=ls[0])
    var runner = Runner(entry="unused.mojo", port=port)
    var procs = Python.list()  # no workers: only the probe can decide
    check(runner._await_ready(procs), "listener is ready immediately")
    _ = ls[1].close()


def case_await_ready_false_when_worker_dies() raises:
    var d = _tmpdir("nova-runner-")
    var os_mod = Python.import_module("os")
    var sh = _join(d, "quickexit")
    var saved_cwd = String(py=os_mod.getcwd())
    _ = os_mod.chdir(d)
    var script = Python.import_module("builtins").open("quickexit", "w")
    _ = script.write("#!/bin/sh" + chr(10) + "exit 1" + chr(10))
    _ = script.close()
    _ = os_mod.chmod("quickexit", 493)

    # A dead port plus a worker that dies instantly: _await_ready must
    # return False fast (worker-died signal) instead of polling the
    # full 10 s readiness timeout.
    var dead = _listen_socket()
    var dead_port = Int(py=dead[0])
    _ = dead[1].close()
    var runner = Runner(entry="unused.mojo", binary="quickexit", port=dead_port)
    var procs = Python.list()
    runner.start_workers(procs)
    var subprocess = Python.import_module("subprocess")
    _ = subprocess.run(["sleep", "1"])
    check(not runner._await_ready(procs), "dead worker fails readiness")
    runner.stop_workers(procs)
    _ = os_mod.chdir(saved_cwd)
    _ = os_mod.remove(os_mod.path.join(d, "quickexit"))
    _ = os_mod.rmdir(d)


def case_parse_and_run_help_is_zero() raises:
    # ``run_cli``'s unknown-command branch (return 1) needs real argv --
    # Mojo's ``std.sys.argv()`` reads the C-level main args and cannot be
    # injected from Python.  ``parse_and_run`` takes an explicit list, so
    # its --help path is testable directly.
    var rc = parse_and_run(["--help"])
    check(rc == 0, "--help exits 0, got " + String(rc))


def _join(dir_path: String, name: String) raises -> String:
    var os_mod = Python.import_module("os")
    return String(py=os_mod.path.join(dir_path, name))


def _write_quickexit(name: String, code: Int) raises:
    """Write ``#!/bin/sh`` exiting ``code`` INTO THE CURRENT DIRECTORY.

    The caller chdirs into the scratch dir first and keeps living there
    until the spawned processes are stopped — the runner resolves the
    binary against the process CWD.
    """
    var script = Python.import_module("builtins").open(name, "w")
    _ = script.write("#!/bin/sh" + chr(10) + "exit " + String(code) + chr(10))
    _ = script.close()
    _ = Python.import_module("os").chmod(name, 493)


def case_first_exit_code_reports_zero_exit() raises:
    """``exit 0`` is still an exit — the >= guard must report it.

    A ``>`` flip skips rc == 0 and answers -1 ("nothing died"),
    which would let the monitor treat a cleanly-exited worker as
    alive.
    """
    var d = _tmpdir("nova-runner-zero-")
    var os_mod = Python.import_module("os")
    var saved = String(py=os_mod.getcwd())
    _ = os_mod.chdir(d)
    _write_quickexit("quickexit0", 0)
    var runner = Runner(entry="unused.mojo", binary="quickexit0", workers=1)
    var procs = Python.list()
    runner.start_workers(procs)
    var subprocess = Python.import_module("subprocess")
    _ = subprocess.run(["sleep", "1"])
    var rc = runner._first_exit_code(procs)
    check(rc == 0, "a zero exit is still reported, got " + String(rc))
    runner.stop_workers(procs)
    _ = os_mod.remove("quickexit0")
    _ = os_mod.rmdir(d)
    _ = os_mod.chdir(saved)


def case_run_once_failure_returns_one() raises:
    """A failed startup returns 1 even when the worker exited 0.

    The failure path maps "no exit code" to 1 and then returns the
    code only when it is positive — a 0-exiting worker on a dead
    port must still produce rc 1 ("startup failed"), never 0
    ("success"). A ``>=`` flip on the final guard returns the
    worker's 0 as the process exit code.

    The entry is a REAL (trivial) mojo file so ``build()`` succeeds
    and the guard under test is reached; the runner's info logs are
    silenced — they say "Startup FAILED" verbatim, which is a
    legitimate message this path is SUPPOSED to emit, not a test
    failure.
    """
    var d = _tmpdir("nova-runner-once-")
    var os_mod = Python.import_module("os")
    var saved = String(py=os_mod.getcwd())
    _ = os_mod.chdir(d)
    var src_file = Python.import_module("builtins").open("app.mojo", "w")
    _ = src_file.write("def main():" + chr(10) + "    pass" + chr(10))
    _ = src_file.close()
    var dead = _listen_socket()
    var dead_port = Int(py=dead[0])
    _ = dead[1].close()
    var runner = Runner(entry="app.mojo", binary="app", port=dead_port)
    runner.logger.set_level(LOG_LEVEL_ERROR)
        # ``build()`` shells out to a bare ``mojo build``, which locates the
    # stdlib via MODULAR_HOME (set by pixi activation, absent for a
    # bare test binary). Derive it from the ``mojo`` on PATH so the
    # compile succeeds wherever the suite runs.
    var which = Python.import_module("shutil").which
    var mojo = which("mojo")
    var sys_mod = Python.import_module("sys")
    var saved_prefix = String(py=sys_mod.prefix)
    if mojo != PythonObject(None):
        var os_path = Python.import_module("os").path
        var env_dir = String(py=os_path.dirname(String(py=os_path.dirname(String(py=mojo)))))
        Python.import_module("os").environ["MODULAR_HOME"] = env_dir + "/share/max"
        # ``link_flags()`` derives the libpython dir from ``sys.prefix``.
        # In a bare test binary the embedded interpreter may have picked
        # up a foreign prefix (e.g. an activated conda env); point it at
        # the pixi env that owns the ``mojo`` on PATH, then restore.
        sys_mod.prefix = PythonObject(env_dir)
    var rc = runner.run_once()
    sys_mod.prefix = PythonObject(saved_prefix)
    check(rc == 1, "a failed startup exits 1, got " + String(rc))
    _ = os_mod.remove("app.mojo")
    if os_mod.path.exists("app"):
        _ = os_mod.remove("app")
    _ = os_mod.rmdir(d)
    _ = os_mod.chdir(saved)

def case_sleep_yields_gil() raises:
    """The reload poll must let the Python watchdog thread run.

    ``libc usleep`` holds the GIL; a Python thread cannot set the signal
    until the main loop wakes.  ``time.sleep`` releases it.  The flag is
    read *before* join so a GIL-holding sleep cannot pass by accident.
    """
    var threading = Python.import_module("threading")
    var time = Python.import_module("time")
    var box = Python.list()
    box.append(False)
    var make_thread = Python.evaluate(
        "lambda box, threading, time: threading.Thread("
        "target=lambda: (time.sleep(0.05), box.__setitem__(0, True)))"
    )
    var thread = make_thread(box, threading, time)
    thread.start()
    _sleep_ms_yielding(250)
    var ran_during_sleep = box[0].__bool__()
    thread.join()
    check(ran_during_sleep,
          "reload sleep must release the GIL so watchdog can signal")
    print("PASS: reload sleep yields the GIL")


def main() raises:
    print()
    print("=== cli runner/interpreter regression net ===")
    print()

    case_link_flags_shape()
    case_interpreter_accessors_and_unknown_zero()
    case_probe_port_listener_and_dead()
    case_exit_code_none_is_minus_one()
    case_worker_lifecycle()
    case_first_exit_code_reports_dead()
    case_first_exit_code_reports_zero_exit()
    case_run_once_failure_returns_one()
    case_await_ready_true_on_listener()
    case_await_ready_false_when_worker_dies()
    case_parse_and_run_help_is_zero()
    case_sleep_yields_gil()

    print()
    print("all cli runner cases passed")
