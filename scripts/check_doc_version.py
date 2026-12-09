#!/usr/bin/env python3
"""Fail when a documented dependency constraint cannot install this release.

`check_version_sync.sh` compares exact version *strings* (README badge,
Dockerfile label, version.mojo, ...).  It cannot see dependency
*constraints* written in docs' pixi.toml snippets — and those drifted:
both `docs/tutorial.md` and `docs/tutorial-bookmarks.md` still said
`nova = ">=1.0.0,<1.1"` when VERSION was already 5.0.2.  A reader who
copied the snippet got a resolver error on the very first `pixi install`,
which no gate caught because the string "5.0.2" never appeared there.
The same drift then survived in the downloadable example projects under
`docs/examples/*/pixi.toml`, which a non-recursive `docs/*.md` glob
never opened.  Scanning therefore also covers manifests outside docs that
are installed verbatim: the `nova create` template, CI's downstream-verify
manifest, and this repo's own `pixi.toml` (see `CONSTRAINT_SURFACES`).

Three checks, all static (no network, no solver):

1. ``nova`` range — every ``nova = ">=X[,<Y]"`` must contain VERSION:

       nova = ">=5.0.2,<6"   -> 5.0.2 in [5.0.2, 6)   ok
       nova = ">=1.0.0,<1.1" -> 5.0.2 not in range     FAIL
       nova = ">=5.0"        -> 5.0.2 in [5.0, +inf)   ok (no upper bound)

2. ``mojo`` range — the two forms a reader copies must sit inside the
   published run-pin in ``src/recipe.yaml`` (tighter is fine, looser is
   not: a looser range promises compilers that reject ``nova.mojoc``).

3. channel presence — a manifest declaring nova must list the channel
   nova is actually uploaded to (``prefix.dev/mojo-force``).  Without it
   the pin is unresolvable no matter how correct the range is.

Run with ``--selftest`` to assert the range logic itself on fixtures.
"""

from __future__ import annotations

import glob
import io
import os
import re
import sys

# `nova = ">=5.0.2,<6"` / `nova = ">=5.0"` — the constraint forms a pixi
# manifest may use.  Mirrors pixi's own spec (>= lower, optional ,< upper).
CONSTRAINT = re.compile(
    r'\bnova\s*=\s*">=\s*([0-9][0-9.]*)\s*(?:,\s*<\s*([0-9][0-9.]*))?\s*"'
)

# Mojo's floor is set by the *published* package (src/recipe.yaml run deps),
# not by this repo's dev pin.  Only the two forms a reader actually copies
# are checked: a manifest line `mojo = ">=1.2.0,<2"` and the command
# `pixi add nova "mojo>=1.2.0,<2"`.  Prose (e.g. migration notes quoting
# the 0.5-era `mojo>=1.0.0`, or a remark about community bindings needing
# `mojo>=1.1`) is deliberately NOT matched — flagging it would be a false
# positive against text that is not an install instruction.
MOJO_TOML = re.compile(
    r'\bmojo\s*=\s*">=\s*([0-9][0-9.]*)\s*(?:,\s*<\s*([0-9][0-9.]*))?\s*"'
)
MOJO_CMD = re.compile(
    r'pixi\s+add\s+nova\s+"mojo\s*>=\s*([0-9][0-9.]*)\s*(?:,\s*<\s*([0-9][0-9.]*))?\s*"'
)
# The authoritative published constraint, e.g. `    - mojo >= 1.2.0,<2`.
MOJO_RECIPE = re.compile(
    r'^\s*-\s*mojo\s*>=\s*([0-9][0-9.]*)\s*,\s*<\s*([0-9][0-9.]*)', re.M
)

# Where nova itself is uploaded (scripts/publish.sh: `rattler-build upload
# prefix -c mojo-force`).  A manifest that declares nova but omits this
# channel cannot resolve it at all — the bookmarks tutorial shipped that
# way on 2026-12-08, listing only modular-community.  Interval arithmetic
# can't see it, so check it statically here (no network, no flakiness).
PUBLISH_CHANNEL = "prefix.dev/mojo-force"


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


def is_subset(dlo: tuple[int, ...], dhi: tuple[int, ...] | None,
              rlo: tuple[int, ...], rhi: tuple[int, ...] | None) -> bool:
    """True when the documented range lies inside the package's run-pin.

    Docs may be *tighter* than the package (pinning a minor, say), but must
    never be *looser*: a looser range promises versions the shipped
    ``nova.mojoc`` rejects at load time ("precompiled file is incompatible
    with the current version of the Mojo compiler").
    """
    if dlo < rlo:
        return False
    if dhi is None:
        return False          # unbounded top can always exceed rhi
    if rhi is not None and not dhi <= rhi:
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


def scan_mojo(files: list[str], recipe_lower: tuple[int, ...],
              recipe_upper: tuple[int, ...] | None) -> list[str]:
    """Flag documented mojo ranges that exceed the package's run-pin."""
    problems: list[str] = []
    for path in files:
        with io.open(path, encoding="utf-8") as fh:
            for lineno, line in enumerate(fh, 1):
                for pattern in (MOJO_TOML, MOJO_CMD):
                    for match in pattern.finditer(line):
                        try:
                            lower = parse_version(match.group(1))
                            upper = (parse_version(match.group(2))
                                     if match.group(2) else None)
                        except ValueError as exc:
                            problems.append(
                                f"{path}:{lineno}: unparseable mojo "
                                f"constraint ({exc}): {line.strip()}"
                            )
                            continue
                        if not is_subset(lower, upper,
                                         recipe_lower, recipe_upper):
                            doc = f">={match.group(1)}"
                            if match.group(2):
                                doc += f",<{match.group(2)}"
                            pin = ">=" + ".".join(map(str, recipe_lower))
                            if recipe_upper is not None:
                                pin += ",<" + ".".join(map(str, recipe_upper))
                            problems.append(
                                f"{path}:{lineno}: mojo \"{doc}\" is wider "
                                f"than the package run-pin \"{pin}\" "
                                f"(src/recipe.yaml)"
                            )
    return problems


def scan_channels(files: list[str]) -> list[str]:
    """Flag manifests that pin nova without listing where nova is published."""
    problems: list[str] = []
    for path in files:
        with io.open(path, encoding="utf-8") as fh:
            text = fh.read()
        if not CONSTRAINT.search(text):
            continue
        if PUBLISH_CHANNEL not in text:
            problems.append(
                f"{path}: declares nova but never lists \"{PUBLISH_CHANNEL}\" "
                f"in its channels — `pixi install` cannot resolve nova"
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
    # Subset logic: docs may tighten the package range, never widen it.
    rlo, rhi = parse_version("1.2.0"), parse_version("2")
    subset_cases = [
        # (doc lower, doc upper, should_be_subset)
        ("1.2.0", "2", True),    # identical to the run-pin
        ("1.2.0", "1.3", True),  # tighter minor — installable
        ("1.0.0", "2", False),   # lower than the package supports
        ("1.2.0", None, False),  # no upper bound — can drift past <2
        ("1.2.0", "3", False),   # upper beyond the package's
        ("1.3.0", "2", True),
    ]
    for dlo_s, dhi_s, want in subset_cases:
        got = is_subset(parse_version(dlo_s),
                        parse_version(dhi_s) if dhi_s else None, rlo, rhi)
        status = "ok  " if got == want else "FAIL"
        if got != want:
            failed += 1
        print(f"  {status} doc >= {dlo_s}"
              f"{',<' + dhi_s if dhi_s else ''}"
              f" within >={rlo}..{rhi} -> {got} (want {want})")

    total = len(cases) + len(subset_cases)
    if failed:
        print(f"selftest: {failed} assertion(s) failed", file=sys.stderr)
        return 1
    print(f"selftest: {total} assertion(s) passed")
    return 0


def collect_files() -> list[str]:
    """Every published doc surface a reader may copy a constraint from.

    Recursive on purpose: the tutorials ship downloadable example projects
    as real files under ``docs/examples/*/pixi.toml`` (mkdocs copies the
    tree into the site).  Those carried the same stale ``>=1.0.0,<1.1``
    after the inline snippets were fixed — a non-recursive glob over
    ``docs/*.md`` never looked at them.

    Hidden directories are skipped: ``docs/examples/*/.pixi`` holds local
    solver state (gigabytes, ten thousand files) that ``.gitignore``
    already excludes and mkdocs never publishes.
    """
    out: set[str] = set()
    for pattern in ("docs/**/*.md", "docs/**/*.toml", "README.md"):
        for path in glob.glob(pattern, recursive=True):
            if any(part.startswith(".") for part in path.split("/")):
                continue
            out.add(path)
    return sorted(out)


# Constraints that are not under `docs/` but are still installed verbatim by a
# reader or by CI.  They drifted while only docs were scanned: the scaffold
# template generated an uninstallable project, and the downstream-verify
# manifest once pinned mojo without an upper bound, breaking its smoke compile.
CONSTRAINT_SURFACES = (
    "src/nova/cli/scaffold.mojo",
    ".github/workflows/ci.yml",
    "pixi.toml",
)
# Deliberately excluded: deploy/bench-repro/pixi.toml pins nova 0.13.1 to
# reproduce a historical benchmark.  It is a frozen reproduction recipe, not an
# install instruction, so checking it against today's release would be wrong.


def collect_constraint_surfaces() -> list[str]:
    """Docs plus generated/CI manifests whose pins must match this release."""
    files = collect_files()
    for path in CONSTRAINT_SURFACES:
        if not os.path.isfile(path):
            raise SystemExit(
                f"check_doc_version: missing constraint surface {path}"
            )
        files.append(path)
    return sorted(set(files))


def main() -> int:
    if "--selftest" in sys.argv[1:]:
        return selftest()

    with io.open("VERSION", encoding="utf-8") as fh:
        version = parse_version(fh.read())

    files = collect_constraint_surfaces()

    problems = scan(files, version)

    # The package's own mojo run-pin is the authority for what a reader may
    # install; a documented range wider than it names versions the shipped
    # nova.mojoc cannot load.
    with io.open("src/recipe.yaml", encoding="utf-8") as fh:
        match = MOJO_RECIPE.search(fh.read())
    if match is None:
        print("check_doc_version: no `- mojo >=X,<Y` run-pin found in "
              "src/recipe.yaml — cannot validate documented mojo ranges",
              file=sys.stderr)
        return 1
    recipe_lower = parse_version(match.group(1))
    recipe_upper = parse_version(match.group(2))
    problems += scan_mojo(files, recipe_lower, recipe_upper)
    problems += scan_channels(files)

    if problems:
        print("documented dependency constraints disagree with the release "
              f"(VERSION {'.'.join(map(str, version))}):", file=sys.stderr)
        for problem in problems:
            print(f"  {problem}", file=sys.stderr)
        print("fix the snippet so a reader's `pixi install` resolves a "
              "version this package actually supports", file=sys.stderr)
        return 1

    mojo_pin = ">=" + ".".join(map(str, recipe_lower))
    if recipe_upper is not None:
        mojo_pin += ",<" + ".".join(map(str, recipe_upper))
    print(f"documented constraints ok: nova includes VERSION "
          f"{'.'.join(map(str, version))}, mojo within {mojo_pin} "
          f"({len(files)} file(s) scanned)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
