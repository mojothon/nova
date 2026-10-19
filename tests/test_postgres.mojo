"""Tests for the PostgreSQL driver's Python-side helpers.

``PostgresDriver``'s connection path needs a live PostgreSQL server, so an
end-to-end suite over it runs only where one exists — and today none does,
which is why the driver has no regression net at all. What *can* be pinned
down without a server is the helper that decides whether ``last_row_id``
has a fallback to read: ``hasattr_cursor``.

That helper is worth a test precisely because of how it is written. It was
``Python.evaluate("lambda obj, attr: hasattr(obj, attr)")`` — a source
string compiled on every call — and is now a call on the ``builtins``
module. The rewrite is invisible to a compiler and to a reader; only a test
that asks "does it still answer the same way" can tell the two apart.
"""

from std.python import Python

from nova.orm.postgres import hasattr_cursor
from nova.testing.check import check


def test_hasattr_cursor_finds_a_real_attribute() raises:
    var seq = Python.list()
    check(
        hasattr_cursor(seq, "append"),
        "hasattr_cursor reports an attribute the object does have",
    )
    print("[PASS] hasattr_cursor_finds_a_real_attribute")


def test_hasattr_cursor_misses_an_absent_attribute() raises:
    var seq = Python.list()
    check(
        not hasattr_cursor(seq, "lastrowid"),
        "hasattr_cursor reports no lastrowid on a plain list",
    )
    print("[PASS] hasattr_cursor_misses_an_absent_attribute")


# ── Runner ───────────────────────────────────────────────────────────


def main() raises:
    test_hasattr_cursor_finds_a_real_attribute()
    test_hasattr_cursor_misses_an_absent_attribute()
    print("\n=== Postgres driver helpers: ALL TESTS PASSED ===")
