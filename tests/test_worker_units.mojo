# ── Worker helper units ─────────────────────────────────────────────
# Unit tests for the pure helpers in ``src/nova/worker.mojo``:
# argument/env parsing and worker-count normalization.
#
# NOTE: ``parse_workers_arg()`` reads ``/proc/self/cmdline`` first and falls
# back to the ``NOVA_WORKERS`` env var.  Under ``mojo run`` the argv never
# contains ``--workers``, so the suite below exercises the env fallback and
# the numeric helpers.  The process-level lifecycle (kill -9 -> restart,
# SIGTERM -> drain) is asserted end-to-end by ``worker_lifecycle.py``.
#
# Run: NOVA_WORKERS=3 pixi run mojo run -I src tests/test_worker_units.mojo

from std.python import Python

from nova.worker import cpu_count, is_worker_mode, parse_workers_arg, worker_count
from nova.testing.check import check


def main() raises:
    # cpu_count() must always be positive on a real host.
    var ncpu = cpu_count()
    check(ncpu >= 1, "cpu_count() must be >= 1 (got " + String(ncpu) + ")")

    # worker_count(n): 0/negative means "use every core"; positive is kept.
    check(worker_count(4) == 4, "worker_count(4) must stay 4")
    var auto = worker_count(0)
    check(auto >= 1, "worker_count(0) must fall back to cpu_count (got " + String(auto) + ")")
    check(worker_count(-1) == auto, "worker_count(-1) must behave like worker_count(0)")

    # The mojo-run process is never a worker itself.
    var worker_mode = is_worker_mode()
    check(not worker_mode, "is_worker_mode() must be False under mojo run")

    # NOVA_WORKERS env fallback is set by run_tests.sh (section 76).
    var os = Python.import_module("os")
    var env_raw = os.environ.get("NOVA_WORKERS", "0")
    var expected = Int(py=Python.int(env_raw))
    check(parse_workers_arg() == expected,
        "parse_workers_arg() must honour NOVA_WORKERS env")

    print("PASS: worker arg/env parsing helpers")
