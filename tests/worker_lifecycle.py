#!/usr/bin/env python3
"""Worker process lifecycle assertions for nova's multi-process master mode.

Asserts the two lifecycle guarantees that liveness-only tests never check:

  1. kill -9 a worker            -> the Master restarts it within ~1s and
                                    the new fleet still serves /health;
  2. SIGTERM to the Master       -> the Master drains the fleet: it stops,
                                    every worker is reaped (no orphans),
                                    and the port is released.

The Master logic lives in ``src/nova/worker.mojo`` and is only reachable
through the real binary (``src/main.mojo``, ``--workers N``), so this test
drives the compiled server like a black box via /proc + signals.

Usage:
    NOVA_BIN=/abs/path/nova python3 worker_lifecycle.py

Exit codes: 0 = pass, 1 = fail.  Master/worker stdout goes to
/tmp/nova_worker_lifecycle_master.log so a failure is debuggable.
"""

import os
import signal
import subprocess
import sys
import time
import urllib.request

BIN = os.environ.get("NOVA_BIN", "")
PORT = 8080
HEALTH = f"http://127.0.0.1:{PORT}/health"
MASTER_LOG = "/tmp/nova_worker_lifecycle_master.log"

# Bypass any HTTP(S)_PROXY so localhost probing is never hijacked.
_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def log(msg):
    print(msg, flush=True)


def fail(msg):
    log("FAIL: " + msg)
    log("---- master log tail ----")
    try:
        with open(MASTER_LOG, encoding="utf-8", errors="replace") as fh:
            log("".join(fh.readlines()[-25:]))
    except OSError:
        pass
    sys.exit(1)


def read_cmdline(pid):
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as fh:
            return fh.read().replace(b"\0", b" ").decode(errors="replace")
    except OSError:
        return ""


def worker_pids():
    """All live processes whose argv is exactly `<BIN> --worker`."""
    out = []
    for d in os.listdir("/proc"):
        if not d.isdigit():
            continue
        parts = read_cmdline(int(d)).split()
        if len(parts) >= 2 and parts[0] == BIN and parts[1] == "--worker":
            out.append(int(d))
    return sorted(out)


def health_ok():
    try:
        req = urllib.request.Request(HEALTH, method="GET")
        with _OPENER.open(req, timeout=2) as resp:
            return resp.status == 200
    except Exception:
        return False


def wait_for(pred, seconds, what):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(0.5)
    return False


def port_free():
    """True when nothing is *listening* on PORT.

    Health probes make the server the active closer, leaving TIME_WAIT
    sockets whose local addr is 127.0.0.1:8080.  A plain bind() would
    report those as "in use"; SO_REUSEADDR still fails against a real
    live listener, which is exactly what we want to detect.
    """
    import socket
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", PORT))
        return True
    except OSError:
        return False
    finally:
        s.close()


def kill_quiet(pid, sig=signal.SIGKILL):
    try:
        os.kill(pid, sig)
    except OSError:
        pass


def main():
    if not BIN or not os.access(BIN, os.X_OK):
        fail(f"NOVA_BIN not set or not executable: {BIN!r}")
    if not port_free():
        fail(f"port {PORT} is already in use — cannot run worker lifecycle")

    # Remove stale workers from an earlier aborted run.
    for stale in worker_pids():
        kill_quiet(stale, signal.SIGKILL)
    time.sleep(0.5)

    master_log = open(MASTER_LOG, "wb")
    proc = subprocess.Popen(
        [BIN, "--workers", "2"],
        stdout=master_log,
        stderr=subprocess.STDOUT,
        env=os.environ.copy(),
    )
    master = proc.pid
    log(f"[setup] master pid={master} (--workers 2)")

    try:
        # 1. Two workers come up and /health answers.
        if not wait_for(health_ok, 25, "health"):
            fail(f"master never became healthy; log: {MASTER_LOG}")
        fleet = worker_pids()
        if len(fleet) != 2:
            fail(f"expected 2 workers, found {len(fleet)}: {fleet}")
        for pid in fleet:
            # /proc cmdline ends with a NUL that read_cmdline() maps to a
            # trailing space — rstrip before the suffix check.
            if not read_cmdline(pid).rstrip().endswith("--worker"):
                fail(f"worker {pid} has unexpected cmdline: {read_cmdline(pid)!r}")
        log(f"[1/3] PASS two workers up: {fleet}")

        # 2. kill -9 one worker -> Master restarts the fleet.
        victim = fleet[0]

        def restarted():
            cur = worker_pids()
            return len(cur) == 2 and victim not in cur and health_ok()

        kill_quiet(victim, signal.SIGKILL)
        if not wait_for(restarted, 15, "restart"):
            fail(f"worker {victim} was not restarted after SIGKILL; fleet={worker_pids()}")
        if proc.poll() is not None:
            fail("Master exited when a worker was SIGKILLed")
        new_fleet = worker_pids()
        log(f"[2/3] PASS killed worker {victim} -> Master respawned: {new_fleet}")

        # 3. SIGTERM the Master -> graceful drain, no orphans, port freed.
        proc.send_signal(signal.SIGTERM)
        if not wait_for(lambda: proc.poll() is not None, 20, "master exit"):
            fail("Master did not exit after SIGTERM")
        log("[3/3] PASS Master exited after SIGTERM")

        if not wait_for(lambda: len(worker_pids()) == 0, 15, "worker drain"):
            fail(f"orphaned workers remain after Master exit: {worker_pids()}")

        with open(MASTER_LOG, encoding="utf-8", errors="replace") as fh:
            master_text = fh.read()
        for marker in ("[Master] Shutting down", "[Master] All workers terminated"):
            if marker not in master_text:
                fail(f"master log is missing the graceful marker {marker!r}")
        log("[4/4] PASS no orphan workers; log shows graceful drain")

        if not wait_for(port_free, 10, "port release"):
            fail(f"port {PORT} still bound after Master exit")
        log("PASS: worker lifecycle (kill->restart; SIGTERM->drain)")

    finally:
        # Hard cleanup regardless of outcome.
        if proc.poll() is None:
            kill_quiet(master, signal.SIGTERM)
            time.sleep(1.0)
            if proc.poll() is None:
                kill_quiet(master, signal.SIGKILL)
        for orphan in worker_pids():
            kill_quiet(orphan, signal.SIGKILL)
        master_log.close()


if __name__ == "__main__":
    main()
