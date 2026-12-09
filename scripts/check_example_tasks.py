#!/usr/bin/env python3
"""Guard the two ORM-based tutorial examples against the JIT link trap.

`mojo run` (JIT) cannot resolve `sqlite3_*` / `PyGILState_*` symbols for
these apps: `-Xlinker` flags are ignored by the JIT path, and setting
`LD_LIBRARY_PATH` alone does not help.  The reader-facing tasks must
therefore compile first, with both libraries linked:

    mojo build src/main.mojo -o todo-api \\
        -Xlinker -L$CONDA_PREFIX/lib \\
        -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./todo-api

`docs/examples/<tutorial>/pixi.toml` and the matching `docs/tutorial*.md`
snippets are the surfaces a reader copies.  `tutorial_smoke.sh` compiles
with `-I src`, so it never exercises the published-package link path and
cannot catch this drift — hence this static check.

Simple apps (e.g. getting-started's hello world) are deliberately out of
scope: they do not pull in the SQLite/Python symbols.
"""

from __future__ import annotations

import io
import re
import sys

TASK_LINE = re.compile(r'^\s*(run|build|test)\s*=\s*"([^"]+)"\s*$')
TUTORIALS = ("docs/examples/todo-tutorial/pixi.toml",
             "docs/examples/bookmarks-tutorial/pixi.toml",
             "docs/tutorial.md",
             "docs/tutorial-bookmarks.md")
REQUIRED = ("-Xlinker", "-L$CONDA_PREFIX/lib", "-lpython3.14", "-lsqlite3")


def check_line(path: str, lineno: int, name: str, cmd: str) -> list[str]:
    problems: list[str] = []
    if re.search(r'\bmojo\s+run\s', cmd):
        problems.append(
            f"{path}:{lineno}: task {name} uses bare `mojo run` — JIT "
            "cannot resolve sqlite3/PyGIL symbols; build then run instead"
        )
        return problems
    if re.search(r'\bmojo\s+build\s', cmd):
        missing = [flag for flag in REQUIRED if flag not in cmd]
        if missing:
            problems.append(
                f"{path}:{lineno}: task {name} builds without "
                f"{', '.join(missing)} (published package link failure)"
            )
    return problems


def main() -> int:
    problems: list[str] = []
    checked = 0
    for path in TUTORIALS:
        with io.open(path, encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                match = TASK_LINE.match(line)
                if not match:
                    continue
                checked += 1
                problems += check_line(path, lineno,
                                       match.group(1), match.group(2))

    if problems:
        print("ORM tutorial tasks would fail for a reader:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    print(f"example tasks ok: {checked} task line(s) in "
          f"{len(TUTORIALS)} tutorial surfaces")
    return 0


if __name__ == "__main__":
    sys.exit(main())
