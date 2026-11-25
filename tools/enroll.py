"""Enroll a module's auto mutants into tools/mutate.py.

The refresh rounds (254-259) turned every hand-written 4-entry skeleton
key into a full ``#auto`` key.  This script is the formula that made the
later rounds one-shot; the three invariants it enforces are exactly the
ones the earlier rounds learned the hard way:

1. Entry shape: ``(ctx, mut, desc)`` where **mut = ctx.replace(orig_line,
   rep_line)** — when the context is multi-line the mutation is the whole
   replaced context, not the bare rep line (bare rep lines produced three
   INVALID-COMPILE mutants in round 256).
2. Context uniqueness: the single mutated line is usually not unique in
   the source; the context grows symmetrically (±k lines, k ≤ 6) until
   it matches exactly once.
3. No-op self-check: ``mut != ctx`` unless the rep is the original line —
   a silent no-op entry would register a mutant that changes nothing.

Safety: the new mutate.py is written atomically (tmp + rename) after an
``ast.parse`` check and a disk-space probe — round 255 lost the ledger
to a truncated write when the disk filled mid-write.

Usage::

    python3 tools/enroll.py src/nova/foo/bar.mojo tests/test_bar.mojo
    python3 tools/enroll.py src/nova/foo/bar.mojo tests/test_bar.mojo --dry-run
"""

import ast
import importlib.util
import io
import os
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MUTATE = os.path.join(ROOT, "tools", "mutate.py")
# Any existing "#auto" key line works as the insertion anchor; the new
# block is spliced right before it.
ANCHOR_HINT = '#auto": ('


def _load_mutator():
    spec = importlib.util.spec_from_file_location("m", MUTATE)
    m = importlib.util.module_from_spec(spec)
    try:
        spec.loader.exec_module(m)
    except SystemExit:
        pass
    return m


def _find_anchor(s: str) -> str:
    """The first '#auto' registry key line, as an exact insertion anchor."""
    for line in s.splitlines(keepends=True):
        stripped = line.strip()
        if stripped.startswith('"src/') and ANCHOR_HINT in line:
            return line
    raise SystemExit("no '#auto' key found in tools/mutate.py to anchor on")


def _disk_ok(path: str) -> bool:
    try:
        st = os.statvfs(os.path.dirname(path))
        free_mb = st.f_bavail * st.f_frsize // (1024 * 1024)
        return free_mb > 512
    except OSError:
        return True


def enroll(src: str, test: str, dry_run: bool = False, force: bool = False) -> int:
    m = _load_mutator()
    rules, suggested = m.auto_mutants(src, test)
    if suggested != test:
        print(f"note: auto_mutants suggests test {suggested!r}, using {test!r}")
    if not rules:
        raise SystemExit(f"no auto candidates in {src}")
    print(f"candidates: {len(rules)}")

    whole = io.open(src, newline="").read()
    NL = "\r\n" if "\r\n" in whole else "\n"
    lines = whole.splitlines(keepends=True)

    entries = []
    descs = set()
    for ln, rep, d in rules:
        if d in descs:
            raise SystemExit(f"duplicate desc (would collide in scan output): {d!r}")
        descs.add(d)
        orig_line = lines[ln]
        ctx = orig_line
        k = 0
        while whole.count(ctx) != 1 and k < 6:
            k += 1
            lo = max(0, ln - k)
            hi = min(len(lines), ln + k + 1)
            ctx = "".join(lines[lo:hi])
        if whole.count(ctx) != 1:
            raise SystemExit(f"no unique context for line {ln + 1}")
        rep_line = rep if rep.endswith("\n") else rep + "\n"
        mut = ctx.replace(orig_line, rep_line)
        if mut == ctx and orig_line != rep_line:
            raise SystemExit(f"no-op mutant at line {ln + 1}")
        entries.append((ctx, mut, d))

    if dry_run:
        for ctx, mut, d in entries:
            print("  ", d[:78])
        print(f"dry-run: {len(entries)} entries, nothing written")
        return len(entries)

    s = io.open(MUTATE, newline="").read()
    if "\r\n" in s:
        NL = "\r\n"
    key = f'    "{src}#auto": ("{test}", ['
    if key in s and not force:
        raise SystemExit(f"key already enrolled (use --force to re-enroll): {key.strip()}")
    anchor = _find_anchor(s)
    assert s.count(anchor) == 1

    inner = NL.join(
        "        ("
        + repr(o)
        + ","
        + NL
        + "         "
        + repr(mu)
        + ","
        + NL
        + "         "
        + repr(d)
        + "),"
        for o, mu, d in entries
    )
    block = key + NL + inner + NL + "    ])," + NL
    s = io.open(MUTATE, newline="").read()
    if not _disk_ok(MUTATE):
        raise SystemExit("low disk space (<512MB) — refusing to write (see round 255)")
    if force and key in s:
        # replace the existing key block: find its start and the matching
        # "    ])," line at the same nesting level
        start = s.index(key)
        end = s.index(NL + "    ])," + NL, start) + len(NL + "    ]),") 
        old_block = s[start:end + 1]
        s = s.replace(old_block, block.rstrip(NL) + NL, 1)
        s2 = s
    else:
        s2 = s.replace(anchor, block + anchor, 1)
    ast.parse(s2)
    assert s2.count(key) == 1

    tmp = MUTATE + ".enroll_tmp"
    with io.open(tmp, "w", newline="") as f:
        f.write(s2)
    os.replace(tmp, MUTATE)
    print(f"enrolled {src} -> {len(entries)} entries (bound to {test})")
    return len(entries)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print(__doc__)
        raise SystemExit(2)
    dry = "--dry-run" in sys.argv
    force = "--force" in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    enroll(args[0], args[1], dry, force)
