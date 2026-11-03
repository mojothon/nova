#!/usr/bin/env python3
"""Reject bare ``assert`` / ``debug_assert`` in Mojo sources.

Mojo 1.0.0 compiles both to a no-op: ``assert False`` passes and exits 0, so
a test written with ``assert`` reports success while asserting nothing — a
false green. Nova's tests use ``nova.testing.check`` instead (prints the
message, then ``abort()`` ⇒ exit 132). See README「已知缺口」第 10 条.

This gate keeps the tree honest. It is deliberately narrow: an indented
``assert`` counts only when the line also looks like a call or a comparison,
so prose inside comments and docstrings (``assert the wire mapping directly
without a network.``) is not reported as code.

Triple-quoted strings are skipped wholesale. They hold the other language on
purpose in a few places — ``tests/test_async_orm_sqlite.mojo`` passes a Python
program to ``exec`` to fake a slow ``sqlite3.connect``, and Python's ``assert``
is a real assertion, not the Mojo no-op this gate is about. Flagging those
would push someone into "fixing" working Python.

Escape hatch: end the line with ``# allow-bare-assert`` for a case that is
genuinely not a test assertion. Say why next to it.

Usage::

    python3 scripts/check_no_bare_assert.py          # scan src/ and tests/
    python3 scripts/check_no_bare_assert.py --fix-hint  # also print the rewrite
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCAN_DIRS = ("src", "tests")

# An indented assert at the start of a statement.
_LEAD = re.compile(r"^\s*(assert|debug_assert)\b")
# Looks like code rather than prose: a call, a comparison, or a message arg.
_CODEY = re.compile(r"\(.*\)|==|!=|<=|>=|\bnot\b|, ")
_ESCAPE = "# allow-bare-assert"


def _is_bare(line: str) -> bool:
    if _ESCAPE in line:
        return False
    if not _LEAD.match(line):
        return False
    return bool(_CODEY.search(line))


def _code_lines(text: str):
    """Yield ``(lineno, line)`` for lines that are not inside a triple-quoted string.

    An odd number of quote triples on a line opens or closes a block; both the
    opening and the closing line are skipped, since the interesting part of
    such a line is the string (``PythonObject(\"\"\"`` opens, ``\"\"\"),`` closes).
    """
    inside = False
    for lineno, line in enumerate(text.splitlines(), 1):
        triples = line.count('"""') + line.count("'''")
        started_inside = inside
        if triples % 2 == 1:
            inside = not inside
        if started_inside or inside:
            continue
        yield lineno, line


def main(argv: list[str]) -> int:
    hits: list[tuple[Path, int, str]] = []
    scanned = 0
    for d in SCAN_DIRS:
        base = ROOT / d
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.mojo")):
            scanned += 1
            text = path.read_text(encoding="utf-8", errors="replace")
            for lineno, line in _code_lines(text):
                if _is_bare(line):
                    hits.append((path, lineno, line.rstrip()))

    if not hits:
        print(f"✅ no bare assert in {scanned} .mojo files ({', '.join(SCAN_DIRS)})")
        return 0

    print(f"❌ {len(hits)} bare assert(s) — Mojo 1.0.0 compiles them to no-ops:")
    for path, lineno, line in hits:
        rel = path.relative_to(ROOT)
        print(f"  {rel}:{lineno}: {line.strip()}")
    print()
    print("  Use nova.testing.check instead:")
    print("    from nova.testing import check")
    print('    check(cond, "what should have been true")')
    print("  A genuine non-test use may end the line with: " + _ESCAPE)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
