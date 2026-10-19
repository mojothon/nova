"""Parent-death watchdog for the HTTP mocks under ``tests/``.

The Mojo test binaries start these mocks with ``subprocess.Popen``.  When a
test aborts — a failed assertion, a crash, or ``timeout -s KILL`` from
``tests/run_tests.sh`` — the child used to survive as an orphan.  It also
inherited the parent's stderr, which is the ``tee`` pipe in
``run_tests.sh``; while that write end stayed open ``tee`` never saw EOF and
the whole suite blocked forever.

``start_parent_watchdog()`` records the pid of the process that spawned the
mock and exits the mock as soon as ``os.getppid()`` changes.  Reparenting
happens no matter how the parent died (``SIGKILL``, ``SIGSEGV``, ``abort``),
so this covers the paths where ``atexit`` and ``try/finally`` cannot run.
"""

import os
import threading
import time


def _watch(parent_pid: int, poll: float) -> None:
    while True:
        time.sleep(poll)
        if os.getppid() != parent_pid:
            # Parent is gone: the mock has no reason to keep living.
            os._exit(0)


def start_parent_watchdog(poll: float = 0.5) -> None:
    """Exit this process when the process that spawned it dies.

    ``poll`` is the interval in seconds between checks; a dying parent is
    therefore noticed within roughly that many seconds.
    """
    parent = os.getppid()
    if parent <= 1:
        # Already reparented (e.g. started detached): nothing to watch.
        return
    threading.Thread(target=_watch, args=(parent, poll), daemon=True).start()
