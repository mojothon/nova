#!/usr/bin/env python3
"""Systematic mutation testing for nova — one driver, many mutants.

Per-round manual mutations (two per round, verify red, restore) proved
the value of mutation testing; this tool systematises it.  For each
mutant it: backs up the source, applies a text substitution, builds
the test binary, runs it, and records KILLED (a test failed) or
SURVIVED (tests still pass — a potential test gap).  The source is
restored after every mutant, verified byte-identical at the end.

Usage:
    python3 tools/mutate.py --module src/nova/core/json_escape.mojo \
        --test tests/test_json_escape.mojo --json
    python3 tools/mutate.py --list

Mutants are declared per module in MUTANTS below.  Each entry is
(pattern, replacement, description); the pattern must match exactly
once in the pristine source, or the mutant is skipped as INVALID.
Builds reuse the shared compile command; a mutant that fails to
compile counts as INVALID-COMPILE (still not a test gap).
"""

import argparse
import json
import os
import signal
import resource
import subprocess
import sys
import shutil
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

BUILD_CMD = [
    "pixi", "run", "mojo", "build", "-I", "src",
]

# Mutants whose survival is expected and acceptable: they change an
# amortised-cost heuristic or a non-observable optimisation, not
# behaviour.  They still run (so the report shows them) but they do
# not fail the exit code.
# BENIGN_SURVIVORS and MUTANTS now live in tools/mutation/ (round 370
# split, audit: docs/plans/architecture-audit-369.md).
sys.path.insert(0, str(Path(__file__).resolve().parent))
from mutation.whitelist import BENIGN_SURVIVORS  # noqa: E402
from mutation.registry import MUTANTS  # noqa: E402


# Condition-line detection for the auto template: if/elif/while lines
# whose first comparison operator gets flipped (< <-> <=, > <-> >=).
# Deliberately narrow — assignments, arithmetic and string comparisons
# of identifiers stay untouched; the declaration list in MUTANTS
# remains the curated channel for surgical mutants.
_COND_OPS = [("<=", "<"), (">=", ">")]
_FLIP = {
    "<": "<=", "<=": "<", ">": ">=", ">=": ">",
    "==": "!=", "!=": "==",
}


def _is_condition(line: str) -> bool:
    t = line.strip()
    return t.startswith(("if ", "elif ", "while ")) and any(
        op in t for op in _FLIP
    )


def _string_mutants(src_rel: str, test_rel: str, mode: str = "cond"):
    """Generate one mutant per string literal on a condition line.

    A pilot tier (added 2026-11-26, round 278): a condition like
    ``if header == "*/*"`` or ``if ext.startswith(".mojo")`` carries
    business semantics in its literal — swapping the first character
    (``"*/*"`` → ``"X/*"``) changes exactly one comparison target, the
    same one-flip-one-observable discipline as the operator tier but
    on the value axis. Only lines the operator tier already visits
    (if/elif/while with a comparison) are scanned, so the mutant
    count stays an order of magnitude below a full-literal sweep and
    the condition-line infra (enroll snapshots, line-branch restore)
    is reused unchanged.

    ``mode="all"`` (round 279) lifts the condition-line restriction:
    every assignment/comparison line with a literal is visited, one
    mutant per line.  A whole-repo estimate put the unrestricted tier
    at ~7.5k mutants (~250 scanner-hours), so this mode is meant for
    per-key batches on the semantics-heavy modules, not a blanket run.

    Excluded: literals containing backslash escapes (the swap can
    break the string's own syntax), literals shorter than 2 chars
    (in "all" mode 4: the swap then carries no partial-similarity
    signal), and comment-only lines.
    """
    import re as _re

    text = (ROOT / src_rel).read_text()
    lines = text.split("\n")
    out = []
    min_len = 2 if mode == "cond" else 4
    for i, line in enumerate(lines):
        t = line.strip()
        if mode == "cond":
            if not _is_condition(line):
                continue
        else:
            if not t or t.startswith("#"):
                continue
            if not (t.startswith(("if ", "elif ", "while ", "return ", "var ", "out ", "raise "))
                    or (" == " in t or " != " in t or ".find(" in t or "startswith" in t)):
                continue
        made = 0
        for m in _re.finditer(r'"([^"\\]{%d,})"' % min_len, line):
            if made >= 1:
                break
            s = m.group(1)
            # A pair of short literals on one line ("if c == ord("{") or
            # ... ord("}")") lets the regex swallow the code between them;
            # a real string literal never contains parens.
            if "(" in s or ")" in s:
                continue
            mut = "X" + s[1:]
            rep = line[: m.start(1)] + mut + line[m.end(1):]
            desc = f"auto-str: line {i + 1} '{s}' -> '{mut}'"
            out.append((i, rep, desc))
            made += 1
    return out, test_rel


def auto_mutants(src_rel: str, test_rel: str):
    """Generate one mutant per comparison-bearing condition line.

    Known applicability limit (measured on ``core/datetime.mojo``:
    17 auto mutants -> 1 KILLED + 16 CRASHED): arithmetic-kernel
    modules have no spare condition branches — every one carries
    load, and flipping it sends garbage into buffer-building paths
    that crash instead of producing an assertable wrong value.  The
    auto template pays off on business-logic modules rich in guard
    conditions; for algorithmic cores prefer curated MUTANTS entries.
    Crashes are reported separately and never count as kills.

    ``==``/``!=`` flips (added 2026-11-23): equality guards carry real
    load in guard-heavy business modules, so they are flipped too.
    Known limit: a struct with a hand-written ``__eq__`` and no
    ``__ne__`` makes ``x == y``→``x != y`` fail to compile — the runner
    already reports that as INVALID-COMPILE (never a kill), so no
    special-casing is needed here.

    ``all-ops`` expansion (added 2026-11-25): lines with two or more
    comparisons now get one mutant per comparison, not just the first.
    The first comparison keeps the legacy desc (``auto: line N flip
    '...'``) so existing BENIGN_SURVIVORS entries keep matching; the
    extra comparisons append a ``#k`` ordinal tag so their descs are
    unique and never collide with whitelisted ones.
    """
    text = (ROOT / src_rel).read_text()
    lines = text.split("\n")
    out = []
    for i, line in enumerate(lines):
        if not _is_condition(line):
            continue
        # enumerate every comparison occurrence: position-by-position,
        # longest op that starts exactly there wins ("<= beats <")
        hits = []
        j = 0
        while j < len(line):
            matched = None
            for op in ["<=", ">=", "==", "!=", "<", ">"]:
                if line.startswith(op, j):
                    matched = op
                    break
            if matched:
                hits.append((j, matched))
                j += len(matched)
            else:
                j += 1
        if not hits:
            continue
        for rank, (k, op) in enumerate(hits):
            flipped = line[:k] + _FLIP[op] + line[k + len(op):]
            if rank == 0:
                desc = f"auto: line {i + 1} flip '{line.strip()}'"
            else:
                desc = (
                    f"auto: line {i + 1} flip '{line.strip()}' "
                    f"#cmp{rank + 1}@{op}"
                )
            out.append((i, flipped, desc))
    return out, test_rel


def build_and_run(src_rel: str, test_rel: str, timeout: int):
    src = ROOT / src_rel
    test = ROOT / test_rel
    exe = Path("/tmp/nova_mutant_bin")
    if exe.exists():
        exe.unlink()
    cmd = BUILD_CMD + [str(test), "-o", str(exe)] + [
        "-Xlinker", "-L.pixi/envs/default/lib",
        "-Xlinker", "-lpython3.14", "-Xlinker", "-lsqlite3",
    ]
    b = subprocess.run(cmd, cwd=ROOT, capture_output=True, timeout=600)
    if b.returncode != 0 or not exe.exists():
        return "INVALID-COMPILE", (b.stderr or b.stdout).decode(errors="replace")[-800:]
    run_env = dict(os.environ)
    run_env["LD_LIBRARY_PATH"] = str(ROOT / ".pixi/envs/default/lib")
    # 406 轮:mojo runtime resolves some extern libs (libflare_brotli.so)
    # through an absolute <CONDA_PREFIX>/lib path baked at build time.
    # An inherited CONDA_PREFIX from the caller's shell (e.g. a base
    # anaconda with no flare libs) then dlopens a missing file and the
    # whole suite dies before any assertion — a BASELINE-FAIL that looks
    # like the mutant's fault.  Pin the prefix to the pixi env the build
    # itself used.
    run_env["CONDA_PREFIX"] = str(ROOT / ".pixi/envs/default")
    # A bare env (only LD_LIBRARY_PATH) makes some tests die earlier than
    # any assertion — the mutant then looks like a segfault instead of a
    # caught regression.  Inherit the caller's environment.
    # start_new_session + process-group kill: a hung mutant (an
    # infinite parse loop) must not take the runner down — on timeout
    # the whole process group dies, not just the direct child.
    # RLIMIT_AS caps the child's address space so a leaky mutant (a
    # loop that appends without bound) dies of its own MemoryError
    # instead of tripping the system OOM killer, whose victim choice
    # can be the runner itself (observed 242 轮: the @-directives
    # append-loop mutant killed three runs before the cap).
    def _cap_memory():
        cap = 4 * 1024 * 1024 * 1024  # 4 GiB
        resource.setrlimit(resource.RLIMIT_AS, (cap, cap))

    p = subprocess.Popen(
        [str(exe)], cwd=ROOT, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, env=run_env, start_new_session=True,
        preexec_fn=_cap_memory,
    )
    try:
        ro, re_ = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(p.pid), 9)
        except ProcessLookupError:
            pass
        try:
            p.communicate(timeout=30)
        except Exception:
            pass
        return "KILLED", "runner timeout (process group killed)"
    r = subprocess.CompletedProcess(p.args, p.returncode, ro, re_)
    out = (r.stdout + r.stderr).decode(errors="replace")
    if "FAIL" in out:
        # A test assertion failed — the real signal of a killed mutant.
        return "KILLED", out[-500:]
    if "Unhandled exception caught during execution" in out:
        # Mojo tests also express failure by letting a raise escape the
        # case function: the process dies with this line instead of
        # printing FAIL.  The mutant made a should-succeed path raise,
        # so the suite caught it — a kill, not a crash.
        return "KILLED", out[-500:]
    if r.returncode != 0:
        # A raw segfault/abort (no FAIL, no controlled Mojo exception):
        # the mutant changed behaviour but no test pins the behaviour
        # down, so it does not count towards the score.
        return "CRASHED", out[-300:]
    return "SURVIVED", ""


def _disk_ok(path: str) -> bool:
    """True when the filesystem holding *path* has more than 512MB free.

    Mirrors the guard in enroll.py: the scan loop rewrites the source file
    once per mutant, and a write that fails midway (ENOSPC) truncates the
    module — exactly what mangled src/http/static.mojo once disk hit 100%.
    """
    try:
        st = os.statvfs(os.path.dirname(os.path.abspath(path)))
        free_mb = st.f_bavail * st.f_frsize // (1024 * 1024)
        return free_mb > 512
    except OSError:
        return True


def _write_preserving_newlines(path, out: str, crlf: bool) -> None:
    """Write *out* back to *path* in the file's original newline style."""
    if crlf:
        out = out.replace("\n", "\r\n")
    with open(path, "w", newline="") as f:
        f.write(out)


import ast
import re as _audit_re
_DESC_PAIR = _audit_re.compile(
    r"auto-str: line \d+ '(.+)' -> '(.+)'")
_DESC_AUTO = _audit_re.compile(
    r"auto: line (\d+) flip '(.+?)'( #cmp2@\S+)?$")

_PINNED_RE = _audit_re.compile(r"^(src/[A-Za-z0-9_/.]+\.mojo)#(.+)$")

def _split_pinned(entry):
    """Split a module-pinned whitelist entry into (src, bare_desc).

    Pinned entries ("src/nova/foo.mojo#auto-str: line 4 'x' -> 'y'")
    match only the named module, so two modules that share the same
    text pair can never collapse into each other (339 轮合并事故).
    Legacy entries (no module prefix) match globally as before.
    """
    m = _PINNED_RE.match(entry)
    if not m:
        return None
    return m.group(1), m.group(2)

def check_whitelist_integrity():
    """Detect whitelist merge accidents without mutating anything.

    Parses mutate.py's own source with ast and compares the number
    of BENIGN_SURVIVORS dict *literal elements* with the parsed
    dict's runtime size.  A cross-module replace that collapses two
    identical text-pair keys (339 轮事故形态) silently shrinks the
    dict — duplicate literals make the declared element count
    exceed the runtime size, turning that silent loss into a loud
    failure.
    """
    self_src = (ROOT / "tools/mutation/whitelist.py").read_text()
    tree = ast.parse(self_src)
    declared = None
    for node in ast.walk(tree):
        if (isinstance(node, ast.Assign)
                and isinstance(node.targets[0], ast.Name)
                and node.targets[0].id == "BENIGN_SURVIVORS"
                and isinstance(node.value, (ast.Set, ast.Dict, ast.List))):
            declared = len(node.value.elts if isinstance(node.value, (ast.Set, ast.List)) else node.value.keys)
    n_dict = len(BENIGN_SURVIVORS)
    print(f"  declared literals: {declared}")
    print(f"  runtime entries:   {n_dict}")
    if declared is None:
        print("FAIL: BENIGN_SURVIVORS dict declaration not found")
        return False
    ok = declared == n_dict
    if not ok:
        print("FAIL: declared literals != runtime entries "
              f"({declared - n_dict} duplicate-key merges detected)")
    return ok


def audit_whitelist():
    """Cross-check BENIGN_SURVIVORS against the live mutant set.

    Scans every bound module with the auto-str generator (source
    scan only — no compilation) and classifies each whitelist
    entry as HEALTHY (exact desc match), DRIFTED (same text pair,
    different line — source edits moved the literal) or STALE
    (the pair no longer exists anywhere — the mutant is gone or
    the entry never matched).  Also flags duplicates and entries
    whose mutant is still produced (so a whitelist edit is a
    coverage decision, not a bookkeeping fix).
    """
    live = {}             # desc -> set of src_rel
    pairs = {}            # (orig, mut) -> list of (src_rel, line)
    for mod, (test_rel, curated_rules) in MUTANTS.items():
        src_path = mod.split("#")[0]
        for _pat, _rep, desc in curated_rules:
            live.setdefault(desc, set()).add(src_path)
        try:
            rules, _ = _string_mutants(src_path, test_rel, mode="all")
            auto_rules, _ = auto_mutants(src_path, test_rel)
        except Exception:
            continue
        for _i, _rep, desc in rules + auto_rules:
            live.setdefault(desc, set()).add(src_path)
            m = _DESC_PAIR.match(desc)
            if m:
                pairs.setdefault((m.group(1), m.group(2)), []).\
                    append((src_path, m.group(0)))
    healthy, drifted, stale, dup = [], [], [], []
    seen = set()
    for entry in BENIGN_SURVIVORS:
        if entry in seen:
            dup.append(entry)
        seen.add(entry)
        pinned = _split_pinned(entry)
        if pinned is not None:
            pinned_src, bare = pinned
            if bare in live and pinned_src in live[bare]:
                healthy.append(entry)
            else:
                stale.append(entry)
            continue
        if entry in live:
            healthy.append(entry)
            continue
        m = _DESC_PAIR.match(entry)
        am = _DESC_AUTO.match(entry)
        if m and (m.group(1), m.group(2)) in pairs:
            drifted.append(entry)
        elif am:
            hit = any(live_desc.startswith(
                'auto: line ') and am.group(2) in live_desc
                for live_desc in live)
            (drifted if hit else stale).append(entry)
        else:
            stale.append(entry)
    residue = []
    for mod, (test_rel, rules) in MUTANTS.items():
        src_path = mod.split("#")[0]
        try:
            lines = (ROOT / src_path).read_text().split("\n")
            autos, _ = auto_mutants(src_path, test_rel)
        except Exception:
            continue
        for _i, rep, desc in autos:
            dm2 = _audit_re.match(r"auto: line (\d+) flip '", desc)
            if not dm2:
                continue
            n2 = int(dm2.group(1))
            cur = lines[n2 - 1].strip() if len(lines) >= n2 else ""
            if cur == rep.strip():
                residue.append(f"{src_path} line {n2}: {cur[:60]}")
        for pat, rep2, name in rules:
            if isinstance(pat, int):
                continue
            try:
                text = (ROOT / src_path).read_text()
            except Exception:
                continue
            if text.count(pat) == 0 and text.count(rep2) >= 1:
                residue.append(f"{src_path}: {name[:60]}")
    print(f"  residue (source IS a mutant): {len(residue)}")
    for e in residue:
        print(f"    {e}")
    if residue:
        print("FAIL: a source file is currently in a mutated state")

    print(f"whitelist entries: {len(BENIGN_SURVIVORS)}")
    print(f"  healthy (exact desc match): {len(healthy)}")
    print(f"  drifted (same pair, new line): {len(drifted)}")
    for e in drifted:
        print(f"    {e}")
    print(f"  stale (pair gone): {len(stale)}")
    for e in stale:
        print(f"    {e}")
    print(f"  duplicates: {len(dup)}")
    for e in dup:
        print(f"    {e}")
    return not (stale or dup or residue)


STATUS_FILE = ROOT / ".mutation_status.json"


def _load_status() -> dict:
    try:
        return json.loads(STATUS_FILE.read_text())
    except Exception:
        return {}


def _save_status(entry: dict) -> None:
    try:
        st = _load_status()
        st[entry["module"] + "#" + entry["mode"]] = {
            k: v for k, v in entry.items() if k != "module" and k != "mode"
        }
        STATUS_FILE.write_text(json.dumps(st, indent=1, sort_keys=True))
    except Exception as e:
        print(f"status persist failed: {e}", file=sys.stderr)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--module", required=False, help="module key or path")
    ap.add_argument("--test", help="override test file")
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--from", type=int, default=0, dest="from_idx",
                    help="resume: skip the first N mutants (scoring covers "
                         "the chunk only; merge across chunks by desc)")
    ap.add_argument("--json", action="store_true", help="machine output")
    ap.add_argument("--auto", action="store_true",
                    help="with --module: auto-generate condition-flip mutants")
    ap.add_argument("--auto-str", action="store_true",
                    help="with --module: auto-generate string-literal mutants (condition lines)")
    ap.add_argument("--auto-str-all", action="store_true",
                    help="with --module: string mutants on assignment/comparison lines too")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--audit-whitelist", action="store_true")
    ap.add_argument("--check-whitelist-integrity", action="store_true",
                    help="detect whitelist merge accidents (literal rows vs dict size)")
    args = ap.parse_args()

    if args.list:
        st = _load_status()
        auto_state = {}
        for k, v in st.items():
            m, mode = k.rsplit("#", 1)
            if mode == "auto":
                auto_state[m] = v
        for m, (t, rules) in MUTANTS.items():
            line = f"{m}  ({len(rules)} curated mutants, {t})"
            v = auto_state.get(m)
            if v is None:
                line += "  [auto: --]"
            elif v.get("total", 0) == 0:
                line += "  [auto: baseline-fail]"
            else:
                surv = (v.get("total", 0) - v.get("killed", 0)
                        - v.get("crashed", 0) - v.get("invalid", 0))
                tag = "CLEAN" if surv == 0 else f"DIRTY:{surv}SURV"
                line += f"  [auto: {tag} {v['date']}]"
        # noqa: E501 on purpose
            print(line)
        return

    if args.audit_whitelist:
        ok = audit_whitelist()
        sys.exit(0 if ok else 1)
    if args.check_whitelist_integrity:
        ok = check_whitelist_integrity()
        sys.exit(0 if ok else 1)

        return

    mod = args.module
    if not (ROOT / mod).exists():
        for k in MUTANTS:
            if k.endswith(mod):
                mod = k
                break
        else:
            sys.exit(f"unknown module {args.module}; use --list")
    # A key may carry a "#tag" to bind one source file to several test
    # files; the tag is not part of the path.
    src_path = mod.split("#")[0]
    if args.auto:
        test_rel = args.test or MUTANTS.get(mod, (None, []))[0]
        if not test_rel:
            sys.exit(f"--auto needs a test file for {mod}")
        rules, test_rel = auto_mutants(src_path, test_rel)
        print(f"auto: {len(rules)} condition-flip mutants", file=sys.stderr)
    elif args.auto_str or args.auto_str_all:
        test_rel = args.test or MUTANTS.get(mod, (None, []))[0]
        if not test_rel:
            sys.exit(f"--auto-str needs a test file for {mod}")
        rules, test_rel = _string_mutants(src_path, test_rel, mode="all" if args.auto_str_all else "cond")
        print(f"auto-str: {len(rules)} string-literal mutants", file=sys.stderr)
    else:
        test_rel, rules = MUTANTS[mod]
        if args.test:
            test_rel = args.test

    total_planned = len(rules)
    src = ROOT / src_path
    # Include the PID: two concurrent scans sharing the fixed backup path
    # cross-clobbered each other's restore and wrote one module's content
    # into another file (negotiation/openapi once came back holding the
    # graphql/types text, round 274). One scan at a time is still the
    # rule — this only makes an accidental overlap survivable.
    backup = Path(f"/tmp/nova_mutate_backup_{src.name}_{os.getpid()}")
    shutil.copy2(src, backup)

    # A probe killed by a timeout/ctrl-C dies past its finally block
    # if the kill lands between mutations — round 332 found an
    # UPDATE OFFSET flip living in the repo for days because of
    # exactly that. Restore on TERM/INT so only SIGKILL escapes.
    def _restore_on_signal(signum, _frame):
        shutil.copy2(backup, src)
        sys.exit(f"probe interrupted (signal {signum}); source restored")
    _prev_term = signal.signal(signal.SIGTERM, _restore_on_signal)
    _prev_int = signal.signal(signal.SIGINT, _restore_on_signal)

    # Baseline check: if the untouched suite already fails (a broken
    # environment, not a mutant), every KILLED verdict below would be
    # an artifact — "FAIL" would fire for the pre-existing failure.
    b_status, b_detail = build_and_run(mod, test_rel, args.timeout)
    if b_status != "SURVIVED":
        print(f"BASELINE-FAIL: the unmutated suite is not green ({b_status})",
              file=sys.stderr)
        print((b_detail or "")[-400:], file=sys.stderr)
        _save_status({"module": mod, "mode": "baseline-fail",
                      "total": len(rules), "killed": 0, "crashed": 0,
                      "date": time.strftime("%Y-%m-%d %H:%M")})
        if args.json:
            print(json.dumps({"module": mod, "mode": "baseline-fail",
                              "killed": 0, "total": len(rules),
                              "crashed": 0, "score": None,
                              "results": [{"desc": "baseline",
                                           "status": b_status,
                                           "detail": b_detail}]}, indent=1))
        sys.exit(2)

    results = []
    try:
        for chunk_idx, (pat, rep, desc) in enumerate(rules):
            if chunk_idx < args.from_idx:
                continue
            if not _disk_ok(str(src)):
                sys.exit("FATAL: disk below 512MB — refusing to mutate "
                         + str(src) + " (a failed write would truncate it)")
            # Preserve the file's newline style: read_text() normalizes
            # CRLF to LF, and writing that back once rewrote a whole CRLF
            # module as LF (mangling src/tasks/redis_client.mojo into a
            # whole-file diff). Detect the original style and restore it
            # on the way out; newline="" keeps the write byte-faithful.
            crlf = b"\r\n" in src.read_bytes()
            text = src.read_text()
            if crlf:
                text = text.replace("\r\n", "\n")
            if isinstance(pat, int):
                lines = text.split("\n")
                if pat >= len(lines):
                    results.append({"desc": desc, "status": "INVALID-PATTERN",
                                    "detail": f"line {pat + 1} out of range"})
                    continue
                lines[pat] = rep
                _write_preserving_newlines(src, "\n".join(lines), crlf)
            elif text.count(pat) != 1:
                results.append({"desc": desc, "status": "INVALID-PATTERN",
                                "detail": f"pattern matches {text.count(pat)} times"})
                continue
            else:
                _write_preserving_newlines(
                    src, text.replace(pat, rep, 1), crlf)
            t0 = time.time()
            try:
                status, detail = build_and_run(mod, test_rel, args.timeout)
            except subprocess.TimeoutExpired:
                status, detail = "KILLED", "runner timeout"
            dt = time.time() - t0
            results.append({"desc": desc, "status": status,
                            "seconds": round(dt, 1), "detail": detail})
            print(f"  ({len(results)}/{total_planned}) [{status}] {desc}",
                  file=sys.stderr, flush=True)
            shutil.copy2(backup, src)
    finally:
        shutil.copy2(backup, src)
        orig = backup.read_text()
        if src.read_text() != orig:
            sys.exit("FATAL: source not restored byte-identical")

    for r in results:
        # A "#tag" binds one source file to several test files; the tag is not
        # part of the whitelist key (whitelist entries are keyed by the bare
        # module path), so strip it before lookup — tagged scans otherwise
        # never match any whitelist entry (378 轮发现).
        bare_mod = mod.split("#")[0]
        if r["status"] in ("SURVIVED", "CRASHED", "INVALID-COMPILE") and (
                r["desc"] in BENIGN_SURVIVORS
                or f"{mod}#{r['desc']}" in BENIGN_SURVIVORS
                or f"{bare_mod}#{r['desc']}" in BENIGN_SURVIVORS):
            r["status"] = "BENIGN-SURVIVED"
    strict = [r for r in results if r["status"] not in ("BENIGN-SURVIVED",)]
    killed = sum(1 for r in strict if r["status"] == "KILLED")
    crashed = sum(1 for r in results if r["status"] == "CRASHED")
    total = len(strict)
    # 401 轮(403 轮重打:被后续提交覆盖):INVALID-COMPILE/INVALID-
    # PATTERN 条目既非 killed 也非 crashed,但占 total——旧 --list
    # 公式 surv = total - killed - crashed 把它们算成 SURV,产生
    # DIRTY 假象。status 记 invalid 数,--list 扣除。
    invalid = sum(1 for r in strict if r["status"].startswith("INVALID"))
    _save_status({"module": mod, "mode": "auto" if args.auto else "curated",
                  "total": total, "killed": killed, "crashed": crashed,
                  "invalid": invalid,
                  "date": time.strftime("%Y-%m-%d %H:%M")})
    if args.json:
        print(json.dumps({"module": mod, "mode": "auto" if args.auto else "curated",
                          "killed": killed, "total": total, "crashed": crashed,
                          "score": killed / total if total else None,
                          "results": results}, indent=1))
    else:
        print(f"== {mod} ==")  # noqa: E501
        for r in results:
            line = (f"  [{r['status']:>15}] {r['desc']}"
                    + (f"  ({r.get('seconds', '?')}s)" if "seconds" in r else ""))
            print(line)
            if r["status"] in ("CRASHED", "INVALID-COMPILE", "INVALID-PATTERN"):
                d = (r.get("detail") or "").replace("\n", " ").strip()
                print(f"        detail: {d[:140]}")
        print(f"score: {killed}/{total}")
    sys.exit(0 if all(r["status"] in ("KILLED", "BENIGN-SURVIVED")
                      for r in results) else 1)


if __name__ == "__main__":
    main()
    # line 180: 死码:startswith('sqlite:///') 第一分支已把所有 sqlite:/// 前缀 URL(含 :memory:)截走,本分支不可达 —— 观察等价(不可达分支)
    'auto: line 180 flip \'if url == "sqlite:///:memory:":\'',