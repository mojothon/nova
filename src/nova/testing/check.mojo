"""Nova test assertion helpers.

The bundled Mojo 1.0.0 compiler (ed45d567) silently compiles ``assert``
and ``debug_assert`` into no-ops — ``assert False`` "passes" and exits 0,
so any test suite keyed off the exit code (tests/run_tests.sh) reports
green while assertions never run.  Use :func:`check` instead: it performs
a real runtime comparison and aborts (SIGABRT, exit 132) on failure so
test runners catch genuine regressions.
"""

from std.os import abort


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
        print()
        print("*** NOVA TEST FAIL: " + msg)
        print("    (aborting — exit 132; fix before trusting this suite)")
        print()
        abort()
