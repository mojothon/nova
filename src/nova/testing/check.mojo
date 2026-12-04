"""Nova test assertion helpers.

The bundled Mojo 1.0.0 compiler (ed45d567) silently compiles ``assert``
and ``debug_assert`` into no-ops — ``assert False`` "passes" and exits 0,
so any test suite keyed off the exit code (tests/run_tests.sh) reports
green while assertions never run.  Use :func:`check` instead: it performs
a real runtime comparison and aborts (SIGABRT, exit 132) on failure so
test runners catch genuine regressions.
"""

from std.os import abort
from std.python import Python, PythonObject


def check(cond: Bool, msg: String = "check failed") raises:
    """Assert ``cond`` is true; abort the process on failure.

    Mirrors ``assert cond, msg`` semantics but is a real runtime check:
    on failure the message is printed and the process aborts (SIGABRT,
    exit 132), which ``tests/run_tests.sh`` treats as a failed test.

    Args:
        cond: The condition that must hold.
        msg: Human-readable failure message (printed before aborting).
    """
    if not cond:
        # Write the failure to stderr, not stdout: stdout is a full
        # buffer on pipe runners, and abort() below does not flush it —
        # mutation probes (tools/mutate.py) key off "FAIL" in the
        # captured output, and a buffered-away FAIL turned real kills
        # into phantom SURVIVED rows (measured 346 轮).  Python's
        # sys.stderr is *block-buffered* on pipes too, so even the
        # stderr route could lose the message on abort (measured 391
        # 轮: hash.mojo digit-guard mutants flapped between KILLED
        # and phantom SURVIVED depending on whether the 8 KiB buffer
        # happened to flush before the trap).  os.write(2, ...) is a
        # raw syscall: nothing between us and the probe's pipe.
        var osmod = Python.import_module("os")
        var fail_msg = ("\n*** NOVA TEST FAIL: " + msg + "\n"
            + "    (aborting — exit 132; fix before trusting this suite)\n\n")
        _ = osmod.write(2, PythonObject(fail_msg).encode())
        abort()
