#!/usr/bin/env python3
"""Guard the two ORM-based tutorial examples against the JIT link trap.

`mojo run` (JIT) cannot resolve `sqlite3_*` / `PyGILState_*` symbols for
these apps: `-Xlinker` flags are ignored by the JIT path, and setting
`LD_LIBRARY_PATH` alone does not help.  The reader-facing tasks must
therefore compile first, with both libraries linked:

    mojo build src/main.mojo -o todo-api \\
        -Xlinker -L$CONDA_PREFIX/lib \\
        -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./todo-api

`docs/examples/<tutorial>/pixi.toml`, the matching `docs/tutorial*.md`
snippets, the examples' READMEs, the `docs/deployment.md` demo, and the
`docs/benchmarks.md` source-reproduction commands are the surfaces a reader
copies.  Prose commands matter too:
`pixi run mojo run src/main.mojo` bypasses the linked task and fails the
same way, so it is rejected as well.  `tutorial_smoke.sh` compiles with
`-I src`, so it never exercises the published-package link path and cannot
catch this drift — hence this static check.

Simple apps (e.g. getting-started's hello world) are deliberately out of
scope: they do not pull in the SQLite/Python symbols.  One separate check
does apply to `docs/getting-started.md`: its install-verification step must
not run `main.mojo` before the page has actually written that file.
`CONTRIBUTING.md` build commands are checked for the link flags too, but its
bare JIT lines stay legal as debugging aids.
"""

from __future__ import annotations

import glob
import io
import os
import re
import sys

TASK_LINE = re.compile(r'^\s*(run|build|test)\s*=\s*"([^"]+)"\s*$')
PYTHON_PIN = re.compile(r'^\s*python\s*=\s*"(?:>=\s*)?(\d+)\.(\d+)')
LINK_PYTHON = re.compile(r'-lpython(\d+)\.(\d+)')
# Prose snippets are copied too: `pixi run mojo run src/main.mojo` bypasses
# the linked task and fails on sqlite3/PyGIL even though the manifest is right.
JIT_FILE = re.compile(r'\bmojo\s+run\b[^\n]*?\.mojo\b')
BUILD_FILE = re.compile(r'\bmojo\s+build\b[^\n]*?\.mojo\b')
# Prose build snippets must link the same two libs as the task lines.  A
# backslash-continued command is checked as one logical line.
PROSE_REQUIRED = ("-Xlinker", "-L", "-lpython3.14", "-lsqlite3")
# The fallback gate in deployment.md used to start `./nova`, a binary the
# published package does not ship.  The dev build produces `./nova-dev`.
STALE_NOVA_BIN = re.compile(r'(?m)^\s*\./nova\s+')
GETTING_STARTED = "docs/getting-started.md"
CONTRIBUTING = "CONTRIBUTING.md"
WORKER_LAUNCHER = "start_workers.sh"
NOVA_SERVICE = "deploy/nova.service"
LEGACY_SDK_README = "src/nova_sdk/README.md"
RUN_MAIN_MOJO = re.compile(r'\bpixi\s+run\s+mojo\s+run\s+main\.mojo\b')
ADD_NOVA = re.compile(r'\bpixi\s+add\s+nova\b')
TUTORIALS = ("docs/examples/todo-tutorial/pixi.toml",
             "docs/examples/todo-tutorial/README.md",
             "docs/examples/bookmarks-tutorial/pixi.toml",
             "docs/examples/bookmarks-tutorial/README.md",
             "docs/tutorial.md",
             "docs/tutorial-bookmarks.md",
             # The repo demo also pulls HTTP/3/SQLite symbols; its JIT line
             # fails with `Symbols not found: PyGILState_*`.
             "docs/deployment.md",
             # Same demo, compiled for the benchmark: the source path needs
             # the identical link flags even though it never runs the JIT.
             "docs/benchmarks.md",
             # Worker-mode page also runs the repo demo; its five JIT lines
             # hit the same PyGIL symbol failure.
             "docs/worker.md")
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


def logical_commands(path: str) -> list[tuple[int, str]]:
    """Join backslash-continued shell lines, keeping the first line number."""
    result: list[tuple[int, str]] = []
    buf = ""
    start = 0
    with io.open(path, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            stripped = line.rstrip("\n")
            if not buf:
                start = lineno
                buf = stripped
            else:
                buf += " " + stripped.strip()
            if buf.rstrip().endswith("\\"):
                buf = buf.rstrip()[:-1]
            else:
                result.append((start, buf))
                buf = ""
    if buf:
        result.append((start, buf))
    return result


def check_getting_started_order(path: str) -> list[str]:
    """The install check must not run a file the page has not written yet."""
    first_run: int | None = None
    first_def: int | None = None
    in_mojo_fence = False
    with io.open(path, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            if first_run is None and RUN_MAIN_MOJO.search(line):
                first_run = lineno
            if line.strip() == "```mojo":
                in_mojo_fence = True
            elif in_mojo_fence and line.strip() == "```":
                in_mojo_fence = False
            elif (in_mojo_fence and first_def is None
                  and re.match(r'\s*def\s+main\s*\(', line)):
                first_def = lineno

    if first_run is not None and first_def is not None and first_run < first_def:
        return [
            f"{path}:{first_run}: verifies install by running main.mojo "
            f"before the page writes it (first `def main()` at line {first_def})"
        ]
    return []


def check_getting_started_python_pin(path: str) -> list[str]:
    """The published build links libpython3.14, so the reader must pin it."""
    with io.open(path, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            if ADD_NOVA.search(line):
                if "python" in line and "3.14" in line:
                    return []
                return [
                    f"{path}:{lineno}: `pixi add nova` does not pin "
                    "python>=3.14,<3.15; builds link libpython3.14"
                ]
    return []


def check_dev_python_pin() -> list[str]:
    """Dev docs/manifest must not promise Python 3.10: builds link 3.14."""
    problems = []
    with io.open(CONTRIBUTING, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            if "Python 3.10" in line:
                problems.append(
                    f"{CONTRIBUTING}:{lineno}: docs promise Python 3.10; "
                    "published builds link libpython3.14"
                )
    with io.open("pixi.toml", encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            if line.startswith("python =") and "3.10" in line:
                problems.append(
                    f"pixi.toml:{lineno}: root env allows Python 3.10; "
                    "generated projects and build flags require 3.14"
                )
    return problems


def check_doc_struct_constructors() -> list[str]:
    """Structs with var fields need __init__ if a docs snippet constructs them."""
    problems = []
    pages = sorted(glob.glob("docs/**/*.md", recursive=True)) + ["README.md"]
    for path in pages:
        try:
            text = io.open(path, encoding="utf-8").read()
        except OSError:
            continue
        for block in re.finditer(r'```mojo\n(.*?)```', text, re.S):
            code = block.group(1)
            lines = code.splitlines()
            i = 0
            while i < len(lines):
                match = re.match(r'struct\s+(\w+)[^:]*:\s*$', lines[i])
                if not match:
                    i += 1
                    continue
                name = match.group(1)
                j = i + 1
                body = []
                while j < len(lines):
                    line = lines[j]
                    if line.strip() and not line.startswith((" ", "\t")):
                        break
                    body.append(line)
                    j += 1
                body_text = "\n".join(body)
                has_var = re.search(r'^\s+var\s+\w+', body_text, re.M)
                if has_var and "def __init__" not in body_text:
                    rest = "\n".join(lines[:i] + lines[j:])
                    inst = re.search(rf'\b{name}\s*\(\s*[^)\s]', rest)
                    if inst:
                        line = text[:block.start() + 1].count("\n") + i + 1
                        problems.append(
                            f"{path}:{line}: struct {name} has var fields "
                            "but no __init__, yet is instantiated"
                        )
                i = j
    return problems


def check_legacy_sdk_pointer() -> list[str]:
    """The unshipped src/nova_sdk copy must point at the packaged SDK."""
    with io.open(LEGACY_SDK_README, encoding="utf-8") as fh:
        head = "\n".join(fh.readlines()[:5])
    if "sdk/python" not in head or "nova_agent" not in head:
        return [
            f"{LEGACY_SDK_README}: top 5 lines must point to "
            "sdk/python/nova_agent (nova-agent package)"
        ]
    return []


def check_hardcoded_flare_path() -> list[str]:
    """Test runners must not pin the flare source tree to one developer's box."""
    problems = []
    stale = "/home/rontom/mojo_project/flare/src"
    for path in ("tests/run_tests.sh", "tests/run_tests_local.sh"):
        with io.open(path, encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                if stale in line and "NOVA_FLARE_SRC:-" not in line:
                    problems.append(
                        f"{path}:{lineno}: hardcoded flare path; use $NOVA_FLARE_SRC"
                    )
    return problems


def check_no_live_pass_count() -> list[str]:
    """Live contributor docs should not pin a suite result that goes stale."""
    problems = []
    with io.open(CONTRIBUTING, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            if re.search(r"\b\d+\s+passed\s*/\s*\d+\s+failed", line):
                problems.append(
                    f"{CONTRIBUTING}:{lineno}: live docs pin a pass count; "
                    "defer to CI results"
                )
    return problems


def check_script_usage_headers() -> list[str]:
    """A script's Usage block must name that script, not a sibling copy."""
    problems = []
    paths = sorted(
        glob.glob("scripts/*.sh")
        + glob.glob("tests/*.sh")
        + glob.glob("deploy/*.sh")
    )
    for path in paths:
        lines = io.open(path, encoding="utf-8").read().splitlines()[:12]
        match = re.search(r"#\s*Usage:\s*\n((?:#.*\n?)+)", "\n".join(lines) + "\n")
        if not match:
            continue
        base = os.path.basename(path)
        if base not in match.group(1):
            problems.append(f"{path}: Usage block does not mention {base}")
    return problems


def main() -> int:
    problems: list[str] = []
    checked = 0
    for path in TUTORIALS:
        pins: list[tuple[tuple[str, str], int]] = []
        links: set[tuple[str, str]] = set()
        with io.open(path, encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                pin = PYTHON_PIN.match(line)
                if pin:
                    pins.append(((pin.group(1), pin.group(2)), lineno))
                match = TASK_LINE.match(line)
                if not match:
                    if JIT_FILE.search(line):
                        problems.append(
                            f"{path}:{lineno}: prose runs a .mojo file with "
                            "bare `mojo run` — copy-paste JIT cannot resolve "
                            "sqlite3/PyGIL; use the linked build task"
                        )
                    # In benchmarks.md `./nova` is the locally built binary,
                    # not a shipped fallback; only the deployment doc lies.
                    if (path == "docs/deployment.md"
                            and STALE_NOVA_BIN.search(line)):
                        problems.append(
                            f"{path}:{lineno}: fallback starts `./nova`, which "
                            "is not shipped; use the built `./nova-dev`"
                        )
                    continue
                checked += 1
                cmd = match.group(2)
                links.update(LINK_PYTHON.findall(cmd))
                problems += check_line(path, lineno,
                                       match.group(1), cmd)

        # A task linking libpython3.14 cannot work in an env the manifest lets
        # resolve Python 3.10: the linker has no libpython3.14 to find.
        for link in sorted(links):
            if not any(pin == link for pin, _ in pins):
                where = ", ".join(f"line {lineno}" for _, lineno in pins) or "never"
                problems.append(
                    f"{path}: tasks link libpython{link[0]}.{link[1]}, but the "
                    f"python pin ({where}) does not require that minor"
                )

    # CONTRIBUTING's JIT lines are legitimate debug commands, so it is not in
    # TUTORIALS.  Its build commands and the launcher script's build hints
    # still need the same link flags as the demos.
    for path in TUTORIALS + (CONTRIBUTING, WORKER_LAUNCHER, NOVA_SERVICE):
        for lineno, cmd in logical_commands(path):
            if not BUILD_FILE.search(cmd):
                continue
            missing = [flag for flag in PROSE_REQUIRED if flag not in cmd]
            if missing:
                problems.append(
                    f"{path}:{lineno}: build command omits "
                    f"{', '.join(missing)} (published package link failure)"
                )

    problems += check_getting_started_order(GETTING_STARTED)
    problems += check_getting_started_python_pin(GETTING_STARTED)
    problems += check_dev_python_pin()
    problems += check_hardcoded_flare_path()
    problems += check_legacy_sdk_pointer()
    problems += check_no_live_pass_count()
    problems += check_script_usage_headers()
    problems += check_doc_struct_constructors()

    if problems:
        print("reader-facing docs and repo checks failed:", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        return 1
    print(f"example tasks and reader checks ok: {checked} task line(s) in "
          f"{len(TUTORIALS)} reader surfaces")
    return 0


if __name__ == "__main__":
    sys.exit(main())
