"""Regression check for the lifecycle of the HTTP mocks under ``tests/``.

The Mojo test binaries start these mocks with ``subprocess.Popen``.  Two
properties keep ``tests/run_tests.sh`` from wedging:

1. The mock must not inherit the test's stderr.  ``run_tests.sh`` pipes
   ``nova_run ... 2>&1 | tee``; a mock holding that write end keeps ``tee``
   from ever seeing EOF, so the suite blocks forever after a crashed test.
2. The mock must die when the process that spawned it dies — including
   ``SIGKILL``/``SIGSEGV``/``abort``, where ``atexit`` and ``try/finally``
   never run.  ``mock_watchdog.start_parent_watchdog()`` provides this.

This check asserts both directly: it spawns a mock through an intermediate
process, SIGKILLs the intermediate, and requires that the mock (a) had
``/dev/null`` on fd 2 and (b) is gone shortly after.

Run from the repository root::

    python3 tests/mock_watchdog_check.py
"""

import os
import signal
import subprocess
import sys
import time

MOCK = "tests/mcp_mock_server.py"

# Stands in for a Mojo test binary: starts the mock, reports its pid, sleeps.
_SPAWNER = (
    "import subprocess, sys, time\n"
    f"p = subprocess.Popen([sys.executable, {MOCK!r}, '0'],"
    " stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)\n"
    "print(p.pid, flush=True)\n"
    "print(p.stdout.readline().strip(), flush=True)\n"
    "time.sleep(60)\n"
)


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def main() -> int:
    spawner = subprocess.Popen(
        [sys.executable, "-c", _SPAWNER],
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        mock_pid = int(spawner.stdout.readline().strip())
        port = spawner.stdout.readline().strip()
    except (TypeError, ValueError):
        print("FAIL: mock never reported its pid/port")
        spawner.kill()
        return 1

    if not port.isdigit():
        print(f"FAIL: mock reported no listening port: {port!r}")
        spawner.kill()
        os.kill(mock_pid, signal.SIGKILL)
        return 1

    try:
        fd2 = os.readlink(f"/proc/{mock_pid}/fd/2")
    except OSError as exc:
        print(f"FAIL: cannot inspect the mock's stderr: {exc}")
        spawner.kill()
        os.kill(mock_pid, signal.SIGKILL)
        return 1
    if os.path.realpath(fd2) != os.path.realpath(os.devnull):
        print(
            "FAIL: mock inherited the parent's stderr "
            f"({fd2}) — a crashed test would wedge run_tests.sh's tee"
        )
        spawner.kill()
        os.kill(mock_pid, signal.SIGKILL)
        return 1

    time.sleep(0.3)
    os.kill(spawner.pid, signal.SIGKILL)
    spawner.wait()

    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        if not _alive(mock_pid):
            print(
                f"PASS: mock {mock_pid} exited with its parent and did not "
                "inherit stderr"
            )
            return 0
        time.sleep(0.2)

    print(
        f"FAIL: mock {mock_pid} outlived its parent — run_tests.sh would "
        "block on tee waiting for EOF"
    )
    os.kill(mock_pid, signal.SIGKILL)
    return 1


if __name__ == "__main__":
    sys.exit(main())
