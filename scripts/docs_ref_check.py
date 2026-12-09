#!/usr/bin/env python3
"""Check that every repo path referenced by a docs page still exists.

A docs page that points at a file the repo no longer has is exactly
the kind of rot nobody notices: the link reads fine, the reader hits
404 (or worse, reconstructs a stale command from it).  This check
extracts every ``docs/ tests/ scripts/ src/ deploy/ tools/ …`` path
reference from ``docs/**/*.md`` and requires it to resolve.

False positives are handled by **fixing the reference**, not by a
whitelist that grows forever:

* paths belonging to *external* repos are written with their real
  prefix (``nova_starter/scripts/dev.sh``, ``../flare/tests/…``,
  ``nova-demo/src/…``) and therefore never match the repo-rooted
  regex below — the earlier hand-run audit initially mis-cut those
  prefixes with a loose regex, which is why the prefix rule matters;
* tutorial pages instruct the reader to *create* files (``src/app/
  models.mojo`` inside ``docs/tutorial*.md``); those are teaching
  artefacts, exempted per-page by TUTORIAL_PAGES;
* ``docs/plans/`` are frozen historical archives — their references
  describe plans, not the current tree, so the whole directory is
  exempt.

Exit codes: 0 clean, 1 missing reference.
"""

import glob
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

REF_RE = re.compile(
    r"(?<![A-Za-z0-9_\-/.])"
    r"((?:docs|tests|scripts|src|deploy|tools|examples)/"
    r"[A-Za-z0-9_./-]+\.(?:mojo|py|sh|md|yml|yaml|toml|json))"
)

# Pages whose src/... references are files the reader is told to build.
TUTORIAL_PAGES = {"docs/tutorial.md", "docs/tutorial-bookmarks.md"}

# Frozen archives: their references are historical, not current-tree.
EXEMPT_DIRS = ()

# Deleted on purpose in 0058612; the release checklist now lives in
# CONTRIBUTING.md.  Comments/scripts may still point at the old path.
# CHANGELOG is history and keeps its original wording.
DELETED_REFS = ("docs/release.md",)


def main() -> int:
    missing = []
    checked = 0
    for f in sorted(glob.glob(os.path.join(ROOT, "docs", "**", "*.md"), recursive=True)):
        rel = os.path.relpath(f, ROOT).replace(os.sep, "/")
        if rel.startswith(EXEMPT_DIRS):
            continue
        text = open(f, errors="replace").read()
        for m in REF_RE.findall(text):
            p = m.rstrip(".,)")
            checked += 1
            if rel in TUTORIAL_PAGES:
                continue
            if os.path.exists(os.path.join(ROOT, p)):
                continue
            # Example workspaces (docs/examples/<name>/README.md) spell
            # paths relative to the example root, not the repo root.
            if "docs/examples/" in rel:
                base = os.path.dirname(f)
                if os.path.exists(os.path.join(base, p)):
                    continue
            missing.append((rel, p))

    tracked = subprocess.check_output(
        ["git", "ls-files"], cwd=ROOT, text=True).splitlines()
    for rel in tracked:
        if (rel in ("CHANGELOG.md", "scripts/docs_ref_check.py")
                or rel.startswith("docs/")):
            continue
        path = os.path.join(ROOT, rel)
        if not os.path.isfile(path):
            continue
        text = open(path, errors="replace").read()
        for stale in DELETED_REFS:
            if stale in text:
                missing.append((rel, stale))

    print(f"docs ref check: {checked} references scanned")
    if missing:
        for f, p in missing:
            print(f"MISSING: {p}  (referenced from {f})")
        return 1
    print("docs ref check: all references resolve")
    return 0


if __name__ == "__main__":
    sys.exit(main())
