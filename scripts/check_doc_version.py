#!/usr/bin/env python3
"""Fail when a documented `nova = ">=X[,<Y]"` constraint excludes VERSION.

`check_version_sync.sh` compares exact version *strings* (README badge,
Dockerfile label, version.mojo, ...).  It cannot see dependency
*constraints* written in docs' pixi.toml snippets — and those drifted:
both `docs/tutorial.md` and `docs/tutorial-bookmarks.md` still said
`nova = ">=1.0.0,<1.1"` when VERSION was already 5.0.2.  A reader who
copied the snippet got a resolver error on the very first `pixi install`,
which no gate caught because the string "5.0.2" never appeared there.

So this gate reads VERSION, finds every `nova = ">=..."` constraint in
the docs (and README), and checks VERSION actually satisfies it:

    nova = ">=5.0.2,<6"   -> 5.0.2 in [5.0.2, 6)   ok
    nova = ">=1.0.0,<1.1" -> 5.0.2 not in range     FAIL
    nova = ">=5.0"        -> 5.0.2 in [5.0, +inf)   ok (no upper bound)

Run with `--selftest` to assert the range logic itself on fixtures.
"""

from __future__ import annotations

import glob
import io
import re
import sys

# `nova = ">=5.0.2,<6"` / `nova = ">=5.0"` — the constraint forms a pixi
# manifest may use.  Mirrors pixi's own spec (>= lower, optional ,< upper).
CONSTRAINT = re.compile(
    r'\bnova\s*=\s*">=\s*([0-9][0-9.]*)\s*(?:,\s*<\s*([0-9][0-9.]*))?\s*"'
)


def parse_version(text: str) -> tuple[int, ...]:
    """'5.0.2' -> (5, 0, 2).  Non-numeric tails are an error, not a guess."""
    parts = []
    for piece in text.strip().split("."):
        if not piece.isdigit():
            raise ValueError(f"not a numeric version: {text!r}")
        parts.append(int(piece))
    if not parts:
        raise ValueError(f"empty version: {text!r}")
    return tuple(parts)


def constraint_allows(version: tuple[int, ...], lower: tuple[int, ...],
                      upper: tuple[int, ...] | None) -> bool:
    """True when `version` satisfies `>= lower[, < upper]`."""
    if version < lower:
        return False
    if upper is not None and not version < upper:
        return False
    return True


def scan(files: list[str], version: tuple[int, ...]) -> list[str]:
    """Return one human-readable problem line per offending constraint."""
    problems: list[str] = []
    for path in files:
        with io.open(path, encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                for match in CONSTRAINT.finditer(line):
                    try:
                        lower = parse_version(match.group(1))
                        upper = (parse_version(match.group(2))
                                 if match.group(2) else None)
                    except ValueError as exc:
                        problems.append(
                            f"{path}:{lineno}: unparseable nova constraint "
                            f"({exc}): {line.strip()}"
                        )
                        continue
                    if not constraint_allows(version, lower, upper):
                        span = f">={'.'.join(map(str, lower))}"
                        if upper is not None:
                            span += f",<{'.'.join(map(str, upper))}"
                        problems.append(
                            f"{path}:{lineno}: nova = \"{span}\" excludes "
                            f"VERSION {'.'.join(map(str, version))}"
                        )
    return problems


def selftest() -> int:
    """Pin the range logic on fixtures — the gate must not be silently wrong."""
    easy = parse_version("5.0.2")
    cases = [
        # (lower, upper, should_allow)
        ("5.0.2", "6", True),      # the shape we ship
        ("1.0.0", "1.1", False),   # the drift this gate exists to catch
        ("5.0", None, True),       # no upper bound
        ("5.0.3", None, False),    # lower beyond VERSION
        ("5.0.2", "5.0.2", False), # upper == VERSION excludes it
        ("5.0", "5.1", True),
    ]
    failed = 0
    for lower_s, upper_s, want in cases:
        lower = parse_version(lower_s)
        upper = parse_version(upper_s) if upper_s else None
        got = constraint_allows(easy, lower, upper)
        status = "ok  " if got == want else "FAIL"
        if got != want:
            failed += 1
        print(f"  {status} >={lower_s}"
              f"{',' + '<' + upper_s if upper_s else ''}"
              f" allows 5.0.2 -> {got} (want {want})")
    if failed:
        print(f"selftest: {failed} assertion(s) failed", file=sys.stderr)
        return 1
    print(f"selftest: {len(cases)} assertion(s) passed")
    return 0


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()

    with io.open("VERSION", encoding="utf-8") as fh:
        version = parse_version(fh.read())

    files = sorted(glob.glob("docs/*.md"))
    if glob.glob("README.md"):
        files.append("README.md")

    problems = scan(files, version)
    if problems:
        print("documented nova constraints exclude the current VERSION "
              f"{'.'.join(map(str, version))}:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        print("fix the pixi.toml snippet so a reader's `pixi install` "
              "resolves this release", file=sys.stderr)
        return 1

    print(f"documented nova constraints all include VERSION "
          f"{'.'.join(map(str, version))} ({len(files)} file(s) scanned)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
