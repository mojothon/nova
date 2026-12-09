#!/usr/bin/env python3
"""Guard the documented CLI preflight path.

Two failure modes found on 2026-12-09 when running the documented wrapper
against the published package:

1. ``_ = run_cli()`` throws away the dispatcher's exit code, so
   ``--doctor`` reports ``ok:false`` while the shell sees 0 — a deploy
   gate built on ``&&`` silently passes.  The canonical wrapper is
   ``src/main_cli.mojo``: ``from std.sys import exit; exit(run_cli())``.
2. A bare ``nova serve --doctor`` cannot work: the published package
   ships no ``nova`` executable, and running the compiled wrapper
   directly leaves ``mojo`` off PATH so the ``compiler`` check falsely
   fails.  Docs must route the preflight through ``pixi run``.

Only exact, reader-copyable forms are matched; prose mentioning these
strings in backticks is not a command a reader would paste.
"""

from __future__ import annotations

import glob
import io
import re
import sys

DOCS = sorted(glob.glob("docs/*.md") + ["README.md"])
DROPS_EXIT = re.compile(r'^\s*_\s*=\s*run_cli\(\)', re.M)
BARE_DOCTOR = re.compile(r'^\s*nova\s+(?:serve|run)\b[^\n]*--doctor', re.M)
PROPAGATES_EXIT = re.compile(r'^\s*exit\(\s*run_cli\(\)\s*\)', re.M)


def main() -> int:
    problems: list[str] = []
    propagated = False
    for path in DOCS:
        with io.open(path, encoding="utf-8") as fh:
            text = fh.read()
        if DROPS_EXIT.search(text):
            problems.append(
                f"{path}: wrapper uses `_ = run_cli()` — the doctor exit "
                "code is discarded; use `exit(run_cli())`"
            )
        if PROPAGATES_EXIT.search(text):
            propagated = True
        for match in BARE_DOCTOR.finditer(text):
            lineno = text.count("\n", 0, match.start()) + 1
            problems.append(
                f"{path}:{lineno}: bare `nova ... --doctor` — no `nova` "
                "executable is shipped; build the wrapper and run via `pixi run`"
            )

    if not propagated:
        problems.append(
            "no `exit(run_cli())` wrapper found in docs — the documented "
            "preflight cannot propagate a failing exit code"
        )

    if problems:
        print("documented CLI preflight is broken:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    print(f"CLI preflight docs ok: {len(DOCS)} file(s) scanned")
    return 0


if __name__ == "__main__":
    sys.exit(main())
