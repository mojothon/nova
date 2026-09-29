#!/usr/bin/env python3
"""Pull ``# nova-smoke``-marked Mojo blocks out of the docs and make each
one a compilable file.

Why a marker instead of "extract everything":

``docs/examples/README.md`` records that the "compile every fenced block"
approach was **closed on purpose (2026-09-04)** — most doc blocks are
deliberately trimmed teaching fragments, so compiling them all would
either fail constantly or force the docs to carry scaffolding unrelated
to what they are showing. That reasoning still holds for the tutorial
pages, which are covered by the ``chN`` snapshots instead.

What it does *not* cover is the **API pages**: they have no snapshot
counterpart, so nothing ever compiled them. A page can therefore drift
away from the code and stay green forever — ``docs/cache.md`` was caught
in exactly that state (it still claimed the in-memory backend went
through a Python dict long after it had become pure Mojo). So a block
opts in by starting with ``# nova-smoke``, and in exchange it must be a
copy-pasteable, self-contained example — which is what a reader wants
anyway. Unmarked blocks are never touched, so no false alarms.

Two shapes of block are handled:

* **statement blocks** (most examples): imports stay at top level — Mojo
  has no top-level statements — and the rest goes into a generated
  ``def main``.
* **definition blocks** (a ``struct`` / ``fn`` with no top-level
  statements): emitted as-is, with a trivial ``main`` appended so there
  is an entry point.

Definition blocks are also **carried forward**: when compiling a marked
block, the marked definition blocks that appear *earlier on the same
page* are prepended. That is what lets ``orm.md``'s "engine.create_
table[User]()" compile without repeating the model definition inside
every example — the docs read top-to-bottom, so page order is the
dependency order. Blocks containing a ``main`` are never prepended,
otherwise the file would end up with two entry points.

Usage::

    python3 scripts/extract_doc_snippets.py <outdir>

Prints one path per written file, one per line.
"""

import pathlib
import re
import sys

MARKER = "# nova-smoke"
FENCE = "```"

BLOCK_RE = re.compile(
    r"^" + re.escape(FENCE) + r"(\w+)[^\n]*\n(.*?)^" + re.escape(FENCE) + r"\s*$",
    re.S | re.M,
)
IMPORT_RE = re.compile(r"\s*(from|import)\b")
MAIN_RE = re.compile(r"\s*(def|fn)\s+main\b")
# What a top-level line may start with for the block to count as pure
# definitions. Indented lines are struct/fn members and are ignored.
DEF_START_RE = re.compile(r"(#|struct|fn|def|trait|@|comptime|alias)\b")


def is_definition(block: str) -> bool:
    """True if the block only defines things (no top-level statements)."""
    for line in block.split("\n"):
        if line[:1] in (" ", "\t"):
            continue  # member of a struct/fn
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or IMPORT_RE.match(line):
            continue
        if not DEF_START_RE.match(stripped):
            return False
    return True


def wrap(block: str) -> str:
    """Wrap a statement block: imports on top, the rest inside ``main``."""
    imports, body = [], []
    for line in block.split("\n"):
        (imports if IMPORT_RE.match(line) else body).append(line)
    while body and not body[0].strip():
        body.pop(0)

    out = []
    if imports:
        out.extend(imports)
        out.append("")
    # ``def``, not ``fn``: ``fn`` was removed in Mojo 1.0.
    out.append("def main() raises:")
    out.extend("    " + line if line.strip() else "" for line in body)
    return "\n".join(out).rstrip() + "\n"


def render(block: str, prior_defs: list[str]) -> str:
    """One compilable file: carried-forward definitions plus this block."""
    parts = [d.rstrip() for d in prior_defs]
    if MAIN_RE.search(block):
        parts.append(block.rstrip())
    elif is_definition(block):
        parts.append(block.rstrip())
        parts.append("def main():\n    pass")
    else:
        parts.append(wrap(block).rstrip())
    return "\n\n".join(parts) + "\n"


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: extract_doc_snippets.py <outdir>", file=sys.stderr)
        return 2
    outdir = pathlib.Path(sys.argv[1])
    outdir.mkdir(parents=True, exist_ok=True)

    written = []
    # Top-level pages only: docs/examples/** has its own gate
    # (tutorial-smoke), and .pixi is vendored environment content.
    for page in sorted(pathlib.Path("docs").glob("*.md")):
        carried: list[str] = []
        for i, m in enumerate(BLOCK_RE.finditer(page.read_text()), 1):
            lang, body = m.group(1), m.group(2)
            if lang != "mojo":
                continue
            if not body.lstrip().startswith(MARKER):
                continue
            slug = page.stem.replace("-", "_")
            target = outdir / f"{slug}__{i}.mojo"
            target.write_text(render(body, carried))
            written.append(target)
            # Only definitions carry forward, and only if they are not
            # themselves a whole program (which would collide on main).
            if is_definition(body) and not MAIN_RE.search(body):
                carried.append(body)

    for path in written:
        print(path)
    print(f"# extracted {len(written)} marked block(s)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
