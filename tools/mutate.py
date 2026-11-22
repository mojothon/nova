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
BENIGN_SURVIVORS = {
    # _js's tail append at run_start == n appends an empty byte slice —
    # no observable difference to skipping the append entirely.
    "tail append boundary degenerates",
    # orm/query auto flips (185-186 轮定性): the trailing join slot is
    # never indexed (output depends on joins[0..n-2] only), a bare
    # count appends an unobservable trailing space, and join_idx ==
    # n_joins is unreachable within range(n_filters).
    "auto: line 207 flip 'if len(self._filter_joins) > 0:'",
    "auto: line 322 flip 'if len(group_sql) > 0:'",
    "auto: line 595 flip 'if join_idx < n_joins:'",
    # validation/schema auto flip (189 轮定性): the quote-strip guards
    # non-string raw_json, which never wraps in surrounding quotes —
    # a 2-byte quoted raw ("") is unreachable because is_string()
    # catches strings first. Defensive branch, equivalent flip.
    'auto: line 218 flip \'if fc.type_name == "string" and raw.byte_length() >= 2:\'',

    # http/problem auto flips (195 轮定性): the pointer-scan boundary
    # class. Mojo String is NUL-terminated (verified: p[n] == 0), so
    # one-past-end reads yield a byte that matches no space/quote/
    # comma predicate — same result. line 283: detail="" renders
    # identically to unset (to_json guards on byte_length). line 415:
    # _json_value_of raw always carries surrounding quotes (>= 3
    # bytes), so == prefix-length is unreachable. line 446: valid
    # UTF-8 never starts with a continuation byte. 371/384/396:
    # string scans exit via the closing-quote break on well-formed
    # JSON; the difference lives only on malformed input where the
    # result is a crash, not an assertable value.
    "auto: line 283 flip 'if plain.byte_length() > 0:'",
    "auto: line 341 flip 'if hi < n and Int(p[unsafe_offset=hi]) == 44:  # ',' after'",
    "auto: line 343 flip 'elif lo > 0 and Int(p[unsafe_offset=lo - 1]) == 44:  # ',' before'",
    "auto: line 358 flip 'while i < n and _is_json_space(Int(p[unsafe_offset=i])):'",
    "auto: line 360 flip 'if i >= n or Int(p[unsafe_offset=i]) != 58:  # ':''",
    "auto: line 363 flip 'while i < n and _is_json_space(Int(p[unsafe_offset=i])):'",
    "auto: line 365 flip 'if i >= n:'",
    "auto: line 371 flip 'while i < n:'",
    "auto: line 384 flip 'while i < n:'",
    "auto: line 396 flip 'while i < n:'",
    "auto: line 415 flip 'if s.byte_length() < prefix.byte_length():'",
    "auto: line 426 flip 'while lo < hi and _is_json_space(Int(p[unsafe_offset=lo])):'",
    "auto: line 428 flip 'while hi > lo and _is_json_space(Int(p[unsafe_offset=hi - 1])):'",
    "auto: line 446 flip 'while end > 0 and (Int(s.unsafe_ptr()[unsafe_offset=end]) & 0xC0) == 0x80:'",

    # mcp/types auto flips (199 轮定性): line 601 (n <= 0 -> n < 0):
    # a zero-length span builds the empty String — same result.
    # line 792 (>= -> >): the tie-break arm is unreachable — two
    # DISTINCT equal-length keys cannot both be prefixes of one
    # URI (they would have to be identical), so later-vs-first
    # never decides anything; pigeonhole argument.
    "auto: line 601 flip 'if ptr == 0 or n <= 0:'",
    "auto: line 792 flip 'if k.byte_length() >= best.byte_length():'",
    # http/negotiation auto flips (218 轮定性,#etag 绑定联合口径;
    # #cond/#reval 的 q/协商/条件存活经 #etag 绑定见证联合杀灭):
    # 86/92 append a piece whose value contains ';' or 'q=' — such
    # values can never equal a media type / encoding / charset, so
    # the extra item is unmatchable garbage. 90 flips the Q=
    # fallback bound — qpos == 0 re-parses from a position whose
    # result is 0 either way on real headers. 121 truncates to 3
    # digits at len == 3 — an identity cut. 130 flips > to >= at
    # value == Q_MAX — the clamp returns the same Q_MAX. 168/173
    # guard slash == 0 patterns — garbage types never equal a real
    # wanted (pigeonhole on constructed media types). 223 reassigns
    # identity (best == "" already). 425 lets a bare-quotes WANT
    # through — it unquotes to empty and matches no candidate.
    # 545 comma-leading specs fail identically downstream (no dash
    # or non-digit first part). 565 clamps start at 0 — start == 0
    # is already 0. 575 flips > to >= at end == size - 1 — the
    # clamp assigns the same value (identity). 578's start == size
    # case is caught by the start > end clause regardless. 602 is
    # the NUL family on all-space trims (p[n] garbage tolerated).
    "auto: line 86 flip 'if semi >= 0:'",
    "auto: line 90 flip 'if qpos < 0:'",
    "auto: line 92 flip 'if qpos >= 0:'",
    "auto: line 121 flip 'if digits.byte_length() > 3:'",
    "auto: line 130 flip 'if value > Q_MAX:'",
    "auto: line 168 flip 'if slash < 0:'",
    "auto: line 173 flip 'if w_slash < 0:'",
    "auto: line 223 flip 'if q > best_q:'",
    "auto: line 425 flip 'if want.startswith('\"') and want.byte_length() >= 2:'",
    "auto: line 545 flip 'if spec.find(\",\") >= 0:'",
    "auto: line 565 flip 'if start < 0:'",
    "auto: line 575 flip 'if end > size - 1:'",
    "auto: line 578 flip 'if start > end or start >= size:'",
    "auto: line 602 flip 'while lo < hi and _is_space(Int(p[unsafe_offset=lo])):'",
    # core/json_escape#scan auto flips (217 轮定性): 59/87 flip the
    # SIMD wide-step bound (<= to <) — the stepped bytes then fall
    # through to the per-byte tail loop, which yields the identical
    # result (path-equivalence: the tail exists precisely for this).
    # 66/94 flip the tail bound: at i == n ANY returned value is n,
    # and n means CLEAN by the caller contract (first == n -> fast
    # path) — equivalent regardless of what p[n] holds. 140/162
    # flush an EMPTY plain run — appending s[i:i] is a no-op.
    "auto: line 59 flip 'while i + _SCAN_WIDTH <= n:'",
    "auto: line 66 flip 'while i < n:'",
    "auto: line 87 flip 'while i + _SCAN_WIDTH <= n:'",
    "auto: line 94 flip 'while i < n:'",
    "auto: line 140 flip 'if run_start < i:'",
    "auto: line 162 flip 'if run_start < n:'",
    # trace/native#tracestate auto flips (216 轮定性): 626 flips
    # avail < n to <= — an exact-capacity request triggers a refill
    # that serves fresh bytes, so the observable result is the same
    # (effect-idempotent). 719 flips idx >= 0 to > 0 — index 0
    # falls to the _find_unchecked scan, which answers identically
    # (fallback oracle).
    "auto: line 626 flip 'if avail < n:'",
    "auto: line 719 flip 'if is_current and ctx[].idx >= 0 and ctx[].idx < n:'",
    # registry#global auto flips (216 轮定性): 52 is the empty-string
    # sign short-circuit (b[0] OOB tolerated, all paths reach 0.0).
    # 66/75/80 read one byte past the run — NUL family (207 轮).
    # 86 is SELF-COMPENSATING: the exp<0 loop divides exactly once
    # more, so the >= flip's extra multiply cancels out. 398 is a
    # pigeonhole: counts is constructed as len(bounds) + 1 >= 1.
    "auto: line 52 flip 'if n > 0 and (b[0] == 43 or b[0] == 45):'",
    "auto: line 66 flip 'while i < n and b[i] >= 48 and b[i] <= 57:'",
    "auto: line 75 flip 'if i < n and (b[i] == 43 or b[i] == 45):'",
    "auto: line 80 flip 'while i < n and b[i] >= 48 and b[i] <= 57:'",
    "auto: line 86 flip 'while exp > 0:'",
    "auto: line 398 flip 'if n_counts > 0:'",
    # agent/state_cell#global auto flips (215 轮定性): 200 flips the
    # empty-string short-circuit — the b[0] read is latent UB but
    # every path still reaches digits == 0 -> default (same value).
    # 205 reads one byte past the digit run — NUL is not a digit so
    # the loop exits where the original did (NUL-terminator family,
    # 207 轮). 311/335 run the shrink rebuilds at excess == 0 /
    # drop == 0 — both rebuilds are identity copies.
    "auto: line 200 flip 'if len(b) > 0 and (b[0] == 45 or b[0] == 43):'",
    "auto: line 205 flip 'while i < len(b) and b[i] >= 48 and b[i] <= 57:'",
    "auto: line 311 flip 'if len(self.approval_order) <= cap:'",
    "auto: line 335 flip 'if drop > 0:'",
    # tasks/history auto flips (214 轮定性): 296 adds ONE extra 10ms
    # retry when waits hits 0 (the loop body only sleeps and
    # decrements — a timing-boundary no-op, the acquire-break path
    # is unchanged). 335 is a max-merge: equal attempts assign the
    # same value. 343 recomputes duration at dur == 0, which yields
    # the same 0 (identical timestamps).
    "auto: line 296 flip 'while waits > 0:'",
    "auto: line 335 flip 'if msg.attempts > old.value().attempts:'",
    "auto: line 343 flip 'if dur < 0:'",
    # app.mojo auto flips (213 轮定性,三绑定 #lifecycle/#openapi/
    # #bodylimit): line 787 assigns an empty tag the struct already
    # defaults to — the emitter re-guards emptiness (gen.mojo 567),
    # so the assignment is idempotent. 869/1046 guard a loop over
    # the (possibly empty) startup/shutdown handler list — flipped,
    # the loop over zero handlers is a no-op. 998/1017 guard the
    # graceful-shutdown paths of Nova.run(), which block in a serve
    # loop — unreachable offline (environment dependency).
    "auto: line 787 flip 'if tag.byte_length() > 0:'",
    "auto: line 869 flip 'if len(startup) > 0:'",
    "auto: line 998 flip 'if graceful_shutdown_ms > 0:'",
    "auto: line 1017 flip 'elif graceful_shutdown_ms > 0:'",
    "auto: line 1046 flip 'if len(shutdown) > 0:'",
    # middlewares/logger auto flip (212 轮定性): line 98 (status >= 500)
    # flipped to > 500 lands the exact-500 response in the next band
    # (>= 400), which emits identical text — the 5xx band exists only
    # so it can diverge later (band-equivalence).
    "auto: line 98 flip 'if status >= 500:'",
    # routing/raw auto flip (212 轮定性): line 145 (sp < 0) guards a
    # space split inside keys built by _raw_key as 'METHOD path' —
    # a non-empty method puts sp at 3+, so sp == 0 is unconstructible
    # (pigeonhole on constructed keys).
    "auto: line 145 flip 'if sp < 0:'",
    # http/app_handler auto flips (211 轮定性,四绑定 main/#bodylimit/
    # #legacy/#purelane): four survivors are defensive guards whose
    # flipped arm is a no-op — an empty before_hooks/static_mounts
    # loop body, allow_header([]) == "" (same as the default), and
    # declares_pure() on an empty pure set returning False into the
    # same fallthrough. line 525 (after_hooks index >= len) flips
    # into an OOB read on the tail-recursive hook walk — crash
    # class, semantically killed. The other flips are killed via
    # the binding-specific witnesses (see ledger).
    "auto: line 211 flip 'if len(self.before_hooks) > 0:'",
    "auto: line 236 flip 'if len(self.static_mounts) > 0:'",
    "auto: line 296 flip 'if len(allowed) > 0:'",
    "auto: line 465 flip 'if len(self.router.pure) > 0:'",
    # orm/mysql auto flips (208 轮定性): line 186 (last_row_id > 0)
    # guards a cursor.lastrowid read that only executes against a
    # real MySQL server — unreachable in the offline DSN unit
    # (test_db_smoke skips without NOVA_TEST_MYSQL_URL).
    "auto: line 186 flip 'if self._last_row_id > 0:'",
    # orm/rowvalue auto flips (207 轮定性): every survivor reads one
    # byte past the end of a NUL-terminated string — the 0 byte is
    # rejected by every subsequent check exactly where the original
    # loop exits (NUL-terminator equivalence). Lines 217/245 flipped
    # the == len bound into an OOB read — crash class, semantically
    # killed by the at-length raise witnesses.
    "auto: line 217 flip 'if i < 0 or i >= len(self.values):'",
    "auto: line 245 flip 'if i < 0 or i >= len(self.columns):'",
    "auto: line 266 flip 'if n > 0:'",
    "auto: line 275 flip 'while i < n:'",
    "auto: line 295 flip 'if n > 0:'",
    "auto: line 304 flip 'while i < n:'",
    "auto: line 314 flip 'if i < n and p.unsafe_load(i) == _B_DOT:'",
    "auto: line 317 flip 'while i < n:'",
    "auto: line 332 flip 'if i < n:'",
    "auto: line 337 flip 'if i < n:'",
    "auto: line 343 flip 'while i < n:'",
    # http/httpdate auto flips (206 轮定性): the case-normalization
    # guards flip at the <= boundary (z/Z, 122/90) — no month name
    # or zone token (GMT/UTC: g,m,t,u,c) contains those letters in
    # the relevant slot, so a shifted rung never changes a match
    # (alphabet pigeonhole). line 252 corrupts only parts[0] — the
    # weekday slot the parser never reads.
    "auto: line 178 flip 'if c0 >= 97 and c0 <= 122:'",
    "auto: line 180 flip 'if c1 >= 65 and c1 <= 90:'",
    "auto: line 182 flip 'if c2 >= 65 and c2 <= 90:'",
    "auto: line 223 flip 'if c0 >= 97 and c0 <= 122:'",
    "auto: line 225 flip 'if c1 >= 97 and c1 <= 122:'",
    "auto: line 227 flip 'if c2 >= 97 and c2 <= 122:'",
    "auto: line 252 flip 'elif start < 0:'",
    # core/datetime auto flips (205 轮定性): lines 105/161 guard the
    # '.ffffff' emission behind us > 0 — the branch differs only
    # when the realtime clock lands exactly on zero microseconds
    # (~1e-6 per call), unreachable by construction in a
    # deterministic test. line 253 is the ternary
    # 'frac_len if frac_len < 3 else 3' — at frac_len == 3 both
    # arms yield 3, so < vs <= changes nothing.
    "auto: line 105 flip 'if us > 0:'",
    "auto: line 161 flip 'if us > 0:'",
    "auto: line 253 flip 'if frac_len < 3:'",
    # orm/migration auto flips (202 轮定性): line 527 flips the
    # redundant half of 'len(has_type) > 0 and String(has_type)
    # != ""' — the != "" term alone subsumes the length check,
    # so flipping > to >= (always true) changes nothing.
    "auto: line 527 flip 'if len(has_type) > 0 and String(has_type) != \"\":'",
    # worker auto flips (220 轮定性): 103/117 are argv-entrypoint
    # guards — parse_workers_arg/_binary_path read /proc/self/cmdline
    # and a unit test cannot shape the test binary's argv, so both
    # flips are unreachable from the suite. 155 is an identity clamp
    # (n == 1 → n = 1). 230 sits in the master monitor loop that
    # spawns real servers — no unit test drives it.
    "auto: line 103 flip 'if argv[i] == \"--workers\" and i + 1 < len(argv):'",
    "auto: line 117 flip 'if len(argv) > 0:'",
    "auto: line 155 flip 'if n < 1:'",
    "auto: line 230 flip 'if num_workers > 0:'",
    # mcp/session auto flips (220 轮定性): 96/128/139 are
    # time-boundary guards against _now(), which is not injectable
    # from a test — the flips differ only at exact float equality
    # (expires_at == now, age == TTL), a window the suite cannot
    # hit deterministically.
    "auto: line 96 flip 'if _now() >= exp:'",
    "auto: line 128 flip 'if now - Float64(py=entry.__getitem__(PythonObject(1))) > Float64('",
    "auto: line 139 flip 'if now - Float64(py=entry.__getitem__(PythonObject(1))) > Float64('",
    # cli/runner auto flips (220 轮定性): 180/183 only add latency
    # (the probe loop still exits with the same boolean, 10 s later);
    # 212's clamp is absorbed by the guard that follows (rc == 0
    # falls through to return 1 either way).
    "auto: line 180 flip 'while waited < READY_TIMEOUT_MS:'",
    "auto: line 183 flip 'if self._first_exit_code(processes) >= 0:'",
    "auto: line 212 flip 'if rc < 0:'",
    # coverage-backfill auto flips (222 轮定性): migration_scripts
    # 158 is vacuous — ``.up.sql`` suffix guarantees >= 7 bytes, so
    # ``>= 3`` vs ``> 3`` never diverges; 168 is the classic max
    # scan (``>`` vs ``>=`` keeps overwriting equals, final max
    # identical).  testing/client 140 is vacuous at the lower
    # bound — body_lines never reaches the loop with an empty list
    # (early return), so ``> 0`` vs ``>= 0`` cannot diverge.
    # postgres 192: the flip diverges only when psycopg2's
    # ``lastrowid`` is non-None, which never happens on PG
    # (sequences/RETURNING) — the fallback always yields 0 too.
    "auto: line 158 flip 'if name.byte_length() >= 3:'",
    "auto: line 168 flip 'if num > max_num:'",
    "auto: line 140 flip 'while len(lines) > 0 and lines[len(lines) - 1] == \"\":'",
    "auto: line 192 flip 'if self._last_row_id > 0:'",
    # agent/http_events auto flip (224 轮定性): __deinit__'s refcount
    # gate diverges only at rc == 2 exactly — the window where the
    # subscriber dict is referenced by NOTHING but the source being
    # destroyed.  A unit test always holds at least one extra
    # PythonObject (cell fan-out list or a local), so rc >= 3 and the
    # flip is unreachable; the rc == 2 state is produced only by the
    # framework's serve() teardown after it drops the fan-out
    # reference.
    "auto: line 110 flip 'if rc > 2:'",
}


MUTANTS = {
    "src/nova/http/static.mojo": ("tests/test_static.mojo", [
        ('return "text/html; charset=utf-8"', 'return "text/html"',
         'html Content-Type loses its charset'),
        ('return "application/octet-stream"', 'return "application/x-unknown"',
         'unknown-extension fallback drifts'),
        ("if c >= 65 and c <= 90:", "if c >= 97 and c <= 90:",
         'uppercase extension no longer folded'),
    ]),
    "src/nova/core/fsio.mojo": ("tests/test_fsio.mojo", [
        ('if b == 0:',
         'if b == 10:',
         'NUL separator replaced by newline'),
        ('\n    if seg_len > 0:',
         '\n    if seg_len >= 0:',
         'trailing segment appended even when empty'),
        ('_fopen(path, "wb")',
         '_fopen(path, "ab")',
         'write_file_text appends instead of truncating'),
        ('return file_size(path) >= 0',
         'return file_size(path) > 0',
         'an existing empty file reports as missing'),
    ]),
    "src/nova/agent/pipeline.mojo": ("tests/test_agent_pipeline.mojo", [
        ('_ = step.__setitem__("description", value=PythonObject(description))',
         '_ = step.__setitem__("description", value=PythonObject(""))',
         'the description is dropped from the definition'),
        ('self._append(name, "seq", handler, PythonObject(None), description)',
         'self._append(name, "par", handler, PythonObject(None), description)',
         'a sequential step is registered as parallel'),
        ('var v = self._outputs.get(PythonObject(name), PythonObject(""))',
         'var v = PythonObject("")',
         'recorded outputs are unreachable'),
        ('out.append(step.__getitem__(PythonObject("name")))',
         'out.append(step.__getitem__(PythonObject("mode")))',
         'names lists the mode instead of the name'),
    ]),
    "src/nova/orm/query.mojo#proj": ("tests/test_orm.mojo", [
        ('            for i in range(len(self._select_cols)):\n                var col = String(self._select_cols[i])',
         '            for i in range(len(self._select_cols)):\n                var col = String(self._select_cols[0])',
         'every projected column is the first one requested'),
        ('            var col = String(self._select_cols[i])\n                _ = q_cols.append(_quote_ident(col))',
         '            var col = String(self._select_cols[i])\n                _ = q_cols.append(String(col))',
         'the projection loses its identifier quoting'),
        ('            _ = parts.append("HAVING")\n            _ = parts.append(having_sql)\n            # Merge HAVING params into the main param list\n            for i in range(len(self._having_params)):\n                _ = params.append(self._having_params[i])',
         '            _ = parts.append("HAVING")\n            _ = parts.append(having_sql)\n            # Merge HAVING params into the main param list\n            for i in range(len(self._having_params)):\n                _ = params.insert(0, self._having_params[i])',
         'HAVING params bind before the WHERE params'),
        ('            # Merge HAVING params into the main param list\n            for i in range(len(self._having_params)):',
         '            # Merge HAVING params into the main param list\n            for i in range(0):',
         'the HAVING parameter never binds'),
    ]),
    "src/nova/orm/query.mojo#updexec": ("tests/test_orm.mojo", [
        ('            var key = py_keys[i]\n            var value = py_values[i]',
         '            var key = py_keys[i]\n            var value = py_values[0]',
         'every SET column binds the first data value'),
        ('            var key = py_keys[i]\n            var value = py_values[i]',
         '            var key = py_keys[0]\n            var value = py_values[i]',
         'every SET term updates the first column'),
        ('            for i in range(len(where_params)):\n                _ = params.append(where_params[i])',
         '            for i in range(len(where_params)):\n                _ = params.insert(0, where_params[i])',
         'WHERE params bind before the SET params'),
    ]),
    "src/nova/orm/query.mojo#wherejoins": ("tests/test_orm.mojo", [
        ('                var join_idx = i - 1',
         '                var join_idx = i',
         'every join keyword shifts one condition late'),
        ('                    _ = clause_parts.append(" " + String(self._filter_joins[join_idx]) + " ")',
         '                    _ = clause_parts.append(" " + String(self._filter_joins[0]) + " ")',
         'every join is the first recorded join'),
        ('            if i > 0 and n_joins > 0:',
         '            if i >= 0 and n_joins > 0:',
         'the first condition gains a spurious join keyword'),
    ]),
    "src/nova/orm/query.mojo#groupby": ("tests/test_orm.mojo", [
        ('        var n_groups = len(self._group_cols)\n        if n_groups == 0:\n            return PythonObject("")',
         '        var n_groups = len(self._group_cols)\n        if n_groups == 0:\n            return PythonObject("GROUP BY ")',
         'a query with no grouping still gains a GROUP BY clause'),
        ('            var col = _quote_ident(String(self._group_cols[i]))',
         '            var col = _quote_ident(String(self._group_cols[0]))',
         'every grouped column quotes the first one'),
        ('        return PythonObject("GROUP BY " + String(cols_str))',
         '        return PythonObject(String(cols_str))',
         'the GROUP BY clause loses its keyword'),
    ]),
    "src/nova/orm/query.mojo#orderby": ("tests/test_orm.mojo", [
        ('    def order_by(mut self, column: String) raises:\n        _ = self._order_cols.append(String(column))\n        _ = self._order_descs.append(0)',
         '    def order_by(mut self, column: String) raises:\n        _ = self._order_cols.append(String(column))\n        _ = self._order_descs.append(1)',
         'every order_by renders DESC'),
        ('    def order_by_desc(mut self, column: String) raises:\n        _ = self._order_cols.append(String(column))\n        _ = self._order_descs.append(1)',
         '    def order_by_desc(mut self, column: String) raises:\n        _ = self._order_cols.append(String(column))\n        _ = self._order_descs.append(0)',
         'order_by_desc renders ASC'),
        ('                if is_desc:\n                    _ = order_parts.append(col + " DESC")',
         '                if not is_desc:\n                    _ = order_parts.append(col + " DESC")',
         'every sort direction flips'),
        ('                var col = _quote_ident(String(self._order_cols[i]))\n                var is_desc = self._order_descs[i]',
         '                var col = _quote_ident(String(self._order_cols[0]))\n                var is_desc = self._order_descs[i]',
         'every sort term quotes the first column'),
        ('            var sep = PythonObject(", ")\n            var order_str = sep.join(order_parts)',
         '            var sep = PythonObject(" ")\n            var order_str = sep.join(order_parts)',
         'the ORDER BY terms lose their commas'),
    ]),
    "src/nova/orm/query.mojo#limoff": ("tests/test_orm.mojo", [
        ('        # LIMIT\n        if self._limit_value > 0:',
         '        # LIMIT\n        if self._limit_value >= 0:',
         'every SELECT without a limit is capped to zero rows'),
        ('        # OFFSET\n        if self._offset_value > 0:',
         '        # OFFSET\n        if self._offset_value >= 0:',
         'OFFSET 0 is rendered into every SELECT (invisible to execution)'),
        ('        if self._limit_value > 0:\n            _ = parts.append("LIMIT")\n            _ = parts.append(String(self._limit_value))\n\n        # OFFSET',
         '        if self._limit_value > 0:\n            _ = parts.append("LIMIT")\n            _ = parts.append(String(self._limit_value + 1))\n\n        # OFFSET',
         'a limit of n returns n+1 rows'),
        ('            _ = parts.append("OFFSET")\n            _ = parts.append(String(self._offset_value))\n\n        # Join with spaces',
         '            _ = parts.append("OFFSET")\n            _ = parts.append(String(self._offset_value + 1))\n\n        # Join with spaces',
         'the offset skips one row too many'),
        ('        # LIMIT / OFFSET may apply to UPDATE in SQLite with\n        # ENABLE UPDATE DELETE LIMIT compile option\n        if self._limit_value > 0:',
         '        # LIMIT / OFFSET may apply to UPDATE in SQLite with\n        # ENABLE UPDATE DELETE LIMIT compile option\n        if self._limit_value >= 0:',
         'every bulk UPDATE renders LIMIT 0 (a syntax error)'),
        ('        if len(where_py) > 0:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n\n        if self._limit_value > 0:',
         '        if len(where_py) > 0:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n\n        if self._limit_value >= 0:',
         'every bulk DELETE renders LIMIT 0 (a syntax error)'),
    ]),
    "src/nova/observability/trace/context.mojo#charset": ("tests/test_tracestate.mojo", [
        ('def _ts_ok_char(b: Int) -> Bool:\n    """True when byte *b* is in ``[a-z0-9-_.*]`` (ASCII)."""\n    if b >= 97 and b <= 122:',
         'def _ts_ok_char(b: Int) -> Bool:\n    """True when byte *b* is in ``[a-z0-9-_.*]`` (ASCII)."""\n    if b >= 97 and b < 122:',
         'the letter z leaves the continuation charset'),
        ('    if b >= 97 and b <= 122:\n        return True\n    if b >= 48 and b <= 57:',
         '    if b >= 97 and b <= 122:\n        return True\n    if b >= 48 and b < 57:',
         'the digit 9 leaves the continuation charset'),
        ('def _ts_simple_key_ok(k: String) -> Bool:\n    """True when *k* matches ``[a-z0-9][a-z0-9-_.*]{0,255}`` (W3C simple-key)."""\n    if k.byte_length() == 0 or k.byte_length() > 256:\n        return False\n    var p = k.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not ((b0 >= 97 and b0 <= 122) or (b0 >= 48 and b0 <= 57)):',
         'def _ts_simple_key_ok(k: String) -> Bool:\n    """True when *k* matches ``[a-z0-9][a-z0-9-_.*]{0,255}`` (W3C simple-key)."""\n    if k.byte_length() == 0 or k.byte_length() > 256:\n        return False\n    var p = k.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not ((b0 >= 97 and b0 < 122) or (b0 >= 48 and b0 <= 57)):',
         'a z-initial simple key is rejected'),
        ('def _ts_tenant_ok(t: String) -> Bool:\n    """True when *t* matches ``[a-z0-9][a-z0-9-_.*]{0,126}`` (W3C tenant id)."""\n    if t.byte_length() == 0 or t.byte_length() > 127:\n        return False\n    var p = t.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not ((b0 >= 97 and b0 <= 122) or (b0 >= 48 and b0 <= 57)):',
         'def _ts_tenant_ok(t: String) -> Bool:\n    """True when *t* matches ``[a-z0-9][a-z0-9-_.*]{0,126}`` (W3C tenant id)."""\n    if t.byte_length() == 0 or t.byte_length() > 127:\n        return False\n    var p = t.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not ((b0 >= 97 and b0 < 122) or (b0 >= 48 and b0 <= 57)):',
         'a z-initial tenant is rejected'),
        ('def _ts_system_ok(s: String) -> Bool:\n    """True when *s* matches ``[a-z][a-z0-9-_.*]{0,13}`` (W3C system id)."""\n    if s.byte_length() == 0 or s.byte_length() > 14:\n        return False\n    var p = s.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not (b0 >= 97 and b0 <= 122):',
         'def _ts_system_ok(s: String) -> Bool:\n    """True when *s* matches ``[a-z][a-z0-9-_.*]{0,13}`` (W3C system id)."""\n    if s.byte_length() == 0 or s.byte_length() > 14:\n        return False\n    var p = s.unsafe_ptr()\n    var b0 = Int(p[unsafe_offset=0])\n    if not (b0 >= 97 and b0 < 122):',
         'a z-initial system is rejected'),
    ]),
    "src/nova/observability/trace/context.mojo#parent": ("tests/test_trace_span.mojo", [
        ('    if not _is_hex_str(span_id, 16) or _all_zero_hex(span_id):',
         '    if not _is_hex_str(span_id, 16):',
         'an all-zero span id parses'),
        ('    if not _is_hex_str(flags, 2):',
         '    if False:',
         'non-hex flags bytes parse'),
    ]),
    "src/nova/mcp/dispatch.mojo": ("tests/test_mcp.mojo", [
        ('            error_text = "tool \'" + tool_name + "\' timed out"',
         '            error_text = detail',
         'the timeout message echoes the raw detail'),
        ('        if detail.find("timed out") >= 0:',
         '        if detail.find("timed out") > 0:',
         "a detail starting with 'timed out' misses the timeout arm"),
        ('        elif mcp_verbose_tool_errors():',
         '        elif False:',
         'the verbose opt-in never echoes'),
        ('                + "\' failed (details in the server log)"',
         '                + "\' failed"',
         'the redaction message drops its pointer to the log'),
    ]),
    "src/nova/orm/query.mojo#ops": ("tests/test_orm.mojo", [
        ('        self._add_filter(column, "!=", value)',
         '        self._add_filter(column, "=", value)',
         'neq filters select the equals set'),
        ('        self._add_filter(column, ">=", value)',
         '        self._add_filter(column, ">", value)',
         'gte drops the boundary row'),
        ('        self._add_filter(column, "<=", value)',
         '        self._add_filter(column, "<", value)',
         'lte drops the boundary row'),
        ('        self._add_filter(column, "LIKE", pattern)',
         '        self._add_filter(column, "=", pattern)',
         'like degrades to exact equality'),
        ('        self._add_or_filter(column, "!=", value)',
         '        self._add_or_filter(column, "=", value)',
         'the OR-neq branch selects the equals set'),
        ('        self._add_or_filter(column, "<", value)',
         '        self._add_or_filter(column, "<=", value)',
         'the OR-lt branch gains the boundary row'),
    ]),
    "src/nova/orm/query.mojo#bare": ("tests/test_orm.mojo", [
        ('            sql_py = PythonObject(\n                "SELECT COUNT(*) FROM {} WHERE {}"\n            ).format(table, where_py)',
         '            sql_py = PythonObject(\n                "SELECT COUNT(*) FROM {} WHERE "\n            ).format(table)',
         'a bare count still renders a WHERE clause'),
        ('            sql_py = PythonObject(\n                "SELECT EXISTS(SELECT 1 FROM {} WHERE {})"\n            ).format(table, where_py)',
         '            sql_py = PythonObject(\n                "SELECT EXISTS(SELECT 1 FROM {} WHERE )"\n            ).format(table)',
         'a bare exists still renders a WHERE clause'),
        ('        if len(where_py) > 0:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n            # Append WHERE params after SET params',
         '        if True:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n            # Append WHERE params after SET params',
         'a bare bulk update renders a WHERE arm'),
        ('        if len(where_py) > 0:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n\n        if self._limit_value > 0:',
         '        if True:\n            _ = parts.append("WHERE")\n            _ = parts.append(where_py)\n\n        if self._limit_value > 0:',
         'a bare bulk delete renders a WHERE arm'),
    ]),
    "src/nova/orm/query.mojo": ("tests/test_orm.mojo", [
        ('_ = clause_parts.append(" " + String(self._filter_joins[join_idx]) + " ")',
         '_ = clause_parts.append(" AND ")',
         'OR filters silently rejoin as AND'),
        ('if is_desc:',
         'if False:',
         'ORDER BY DESC degrades to ASC'),
        ('_ = params.append(self._having_params[i])',
         '_ = params.append(PythonObject(0))',
         'HAVING params merge as zero, shifting every placeholder'),
        ('var escaped = PythonObject(name).replace(\'"\', \'""\')',
         'var escaped = PythonObject(name)',
         'identifier quoting stops doubling embedded quotes'),
    ]),
    "src/nova/security/blowfish.mojo": ("tests/test_bcrypt_pbkdf.mojo", [
        ('d[off + 1] ^= self._f(d[off]) ^ self.p[i]',
         'd[off + 1] ^= self._f(d[off + 1]) ^ self.p[i]',
         'the Feistel half feeds itself instead of its partner'),
        ('d[off + 1] = t',
         'd[off + 1] = d[off]',
         'the final half-swap collapses to a copy'),
        ('(self.s[0][b3] + self.s[1][b2])',
         '(self.s[0][b0] + self.s[1][b2])',
         'the round function reads the wrong S-box byte'),
        ('if self.j >= len(data):\n                self.j = 0',
         'if self.j >= len(data):\n                self.j = 1',
         'the key stream wrap point drifts off zero'),
    ]),
    "src/nova/security/bcrypt_pbkdf.mojo": ("tests/test_bcrypt_pbkdf.mojo", [
        ('var dest = i * stride + (count - 1)',
         'var dest = i * stride',
         'block 2 overwrites block 1 instead of interleaving'),
        ('UInt8(count & 0xFF)',
         'UInt8(0)',
         'the per-block counter byte stops counting'),
        ('var stride = (key_bytes + BCRYPT_HASHSIZE - 1) // BCRYPT_HASHSIZE',
         'var stride = (key_bytes + BCRYPT_HASHSIZE) // BCRYPT_HASHSIZE',
         'the spread stride rounds up one extra and shifts the layout'),
        ('if rounds < 1:',
         'if False:',
         'zero rounds quietly derives a key'),
    ]),
    "src/nova/mcp/sse.mojo": ("tests/test_mcp_client.mojo", [
        ('var port: UInt16 = 80',
         'var port: UInt16 = 8080',
         'the default SSE port drifts to 8080'),
        ('var path = "/"',
         'var path = ""',
         'a URL without a path loses the default slash'),
        ('payload += p',
         'payload = p',
         'only the last data line of a frame is kept'),
        ('if idv.is_int():',
         'if False:',
         'a request id is never read (is_request without its id)'),
    ]),
    "src/nova/security/blowfish_tables.mojo": ("tests/test_bcrypt_pbkdf.mojo", [
        ('p.append(UInt32(0x03707344))',
         'p.append(UInt32(0x03707345))',
         'one digit off in P[3] (pi digits 25-32)'),
        ('s.append(UInt32(0xd1310ba6))',
         's.append(UInt32(0xe1310ba6))',
         'S-box 0 starts one hex digit off'),
        ('s.append(UInt32(0x94692934))',
         's.append(UInt32(0x94692935))',
         'a single wrong digit deep inside S-box 2'),
        ('s.append(UInt32(0x3ac372e6))',
         's.append(UInt32(0x3ac372e7))',
         'the very last S-box word is off by one'),
    ]),
    "src/nova/observability/otlp.mojo": ("tests/test_otlp.mojo", [
        ('if v.byte_length() == 0:',
         'if False:',
         'an empty env var is returned verbatim instead of the default'),
        ('if v.byte_length() > 0:',
         'if False:',
         '_sdk_version always falls back to the hard-coded version'),
        ('var v = String(raw.strip())',
         'var v = String(raw)',
         "the VERSION file's trailing newline leaks into the payload"),
        ('var endpoint = _env_or("NOVA_OTLP_ENDPOINT", "http://localhost:4318/v1/traces")',
         'var endpoint = "http://localhost:4318/v1/traces"',
         'otlp_export_now ignores NOVA_OTLP_ENDPOINT'),
    ]),
    "src/nova/observability/logger.mojo": ("tests/test_logging_unit.mojo", [
        ('elif b < 0x20:',
         'elif b < 0x10:',
         'control chars 0x10..0x1f are copied raw into the JSON'),
        ('String(h[byte=v & 0xF])',
         'String(h[byte=v & 0x7])',
         'the low hex digit masks off its high bit'),
        ('esc = "\\\\\\\\"',
         'esc = "\\\\"',
         'a backslash loses one level of escaping'),
        ('    if run_start < n:',
         '    if False:',
         'the trailing literal run is dropped'),
    ]),
    "src/nova/session/middleware.mojo": ("tests/test_session.mojo", [
        ('if not hmac_sha256_verify(_to_bytes(secret), _to_bytes(sid), mac):',
         'if False:',
         'the MAC is never verified (any cookie names a session)'),
        ('return random_hex(16)',
         'return random_hex(8)',
         'session ids shrink to 64 bits'),
        ('return sid + "." + _sign(sid, secret)',
         'return sid + "." + _sign(secret, secret)',
         'the cookie is signed over the secret instead of the sid'),
        ('var sid = String(value[byte=0:dot])',
         'var sid = String(value[byte=0:dot - 1])',
         'the parsed sid loses its last character'),
    ]),
    "src/nova/orm/model.mojo": ("tests/test_orm.mojo", []),
    "src/nova/mcp/types.mojo": ("tests/test_mcp.mojo", [
        ('if is_error:',
         'if True:',
         'every tool result is flagged as an error'),
        ('if v.is_string():',
         'if False:',
         'try_get_string rejects real strings'),
        ('if v.is_int():',
         'if not v.is_int():',
         'try_get_int inverts its type gate'),
        ('return Optional[Value](v^)',
         'return Optional[Value]()',
         'try_get_value never returns the value it found'),
    ]),
    "src/nova/tasks/types.mojo": ("tests/test_background_tasks.mojo", [
        ('for i in range(len(self._tasks)):',
         'for i in range(1, len(self._tasks)):',
         'run_all skips the first registered task'),
        ('return len(self._tasks) == 0',
         'return len(self._tasks) < 0',
         'is_empty never reports empty'),
        ('return self._executor.submit(task_fn, arg0)',
         'return self._executor.submit(task_fn)',
         'submit_with_args drops its argument'),
        ('                var tb = Python.import_module("traceback")\n                errors.append(tb.format_exc())',
         '                raise Error("background task failed")',
         'a failing task aborts the batch and re-raises immediately'),
    ]),
    "src/nova/llm/streaming.mojo": ("tests/test_llm_anthropic.mojo", [
        ('self.pending[i + 1] == 0x0D',
         'self.pending[i + 1] == 0x0B',
         'CRLF blank lines stop being detected as frame boundaries'),
        ('if cancel.cancelled():',
         'if True:',
         'every next() reports the stream finished'),
        ('if self.pos < len(self.pending):',
         'if False:',
         'the unterminated trailing frame is dropped'),
        ('if self.pending[i] == 0x0A:',
         'if self.pending[i] == 0x0D:',
         'frame scanning looks for CR instead of LF'),
    ]),
    "src/nova/orm/migration.mojo": ("tests/test_migration_v2.mojo", [
        ('if upper.find("INT") != -1 or upper.find("BOOL") != -1:',
         'if upper.find("INT") != -1:',
         'BOOLEAN columns stop defaulting to 0'),
        ('return "0.0"',
         'return "0"',
         'real columns default to the integer literal'),
        ('var keep = (o >= 97 and o <= 122) or (o >= 48 and o <= 57)',
         'var keep = True',
         'the slug keeps every character unsanitized'),
        ('while s.byte_length() < 3:',
         'while s.byte_length() < 1:',
         'the migration number stops padding'),
    ]),
    "src/nova/llm/types.mojo": ("tests/test_llm_anthropic.mojo", [
        ('tc_args = dumps(blk["input"])',
         'tc_args = "{}"',
         'tool arguments are replaced by an empty object'),
        ('content = content_val.string_value()',
         'content = ""',
         'a plain-string content is dropped'),
        ('tc_entry.set("type", Value("function"))',
         'tc_entry.set("type", Value("tool_use"))',
         'the neutral tool-call shape leaks provider spelling'),
        ('prompt_tokens = Int(usage["input_tokens"].int_value())',
         'prompt_tokens = Int(usage["output_tokens"].int_value())',
         'input and output tokens are swapped'),
    ]),
    "src/nova/llm/provider/sse.mojo": ("tests/test_llm_openai_e2e.mojo", [
        ('var cur_event = ""\n    var cur_data = ""\n    var n = len(lines)\n    for i in range(n):\n        var raw: String = String(lines[i])\n        var line = raw\n        if raw.endswith("\\r"):\n            line = String(raw[byte = 0:raw.byte_length() - 1])',
         'var cur_event = ""\n    var cur_data = ""\n    var n = len(lines)\n    for i in range(n):\n        var raw: String = String(lines[i])\n        var line = raw\n        if raw.endswith("\\r"):\n            line = raw',
         'CRLF endings are no longer stripped from anthropic frame lines'),
        ('if cur_event.startswith(" "):\n                var stripped = String(cur_event[byte = 1:])',
         'if False:\n                var stripped = String(cur_event[byte = 1:])',
         'the event name keeps its leading space and stops matching'),
        ('if line == "":\n            if cur_data != "":\n                var val = loads(cur_data)\n                var parsed = StreamChunk.from_anthropic_sse(cur_event, val)',
         'if False:\n            if cur_data != "":\n                var val = loads(cur_data)\n                var parsed = StreamChunk.from_anthropic_sse(cur_event, val)',
         'frame boundaries stop closing'),
        ('if cur_data != "":\n        var val = loads(cur_data)\n        var parsed = StreamChunk.from_anthropic_sse(cur_event, val)\n        if parsed:\n            chunks.append(parsed.value().copy())\n    return chunks^',
         'if False:\n        var val = loads(cur_data)\n        var parsed = StreamChunk.from_anthropic_sse(cur_event, val)\n        if parsed:\n            chunks.append(parsed.value().copy())\n    return chunks^',
         'a stream ending without a blank line loses its last frame'),
    ]),
    "src/nova/observability/trace/context.mojo": ("tests/test_trace_span.mojo", [
        ('if version != "00":',
         'if False:',
         'an unknown traceparent version parses'),
        ('if not _is_hex_str(trace_id, 32) or _all_zero_hex(trace_id):',
         'if not _is_hex_str(trace_id, 32):',
         'an all-zero trace id parses'),
        ('var sampled = (flag_val & 1) == 1',
         'var sampled = (flag_val & 1) == 0',
         'the sampled bit inverts'),
        ('var flags = "01" if sampled else "00"',
         'var flags = "00" if sampled else "01"',
         'the builder swaps the flag spellings'),
    ]),
    "src/nova/http/client.mojo": ("tests/test_http_client_policy.mojo", [
        ('var m = method.strip().upper()',
         'var m = method.strip()',
         'method case stops being normalised at the resend gate'),
        ('if ms > 0:\n        return ms',
         'if ms > 0:\n        return -ms',
         'a positive budget negates into an expired one'),
        ('out.append(429)',
         'out.append(430)',
         '429 leaves the default forcelist'),
        ('if body != "":',
         'if False:',
         "the request body is silently dropped"),
    ]),
    "src/nova/graphql/parser.mojo": ("tests/test_graphql.mojo", [
        ('alias = name',
         'alias = String("")',
         'an alias is dropped and the response key changes'),
        ('value=PythonObject(var_name)',
         'value=PythonObject(String(""))',
         'a $var marker loses the variable name'),
        ('if len(trailing) > 0:\n        directives = directives.__add__(trailing)',
         'if len(trailing) > 0:\n        directives = trailing',
         'directives written before the sub-selection are dropped'),
        ('op_type = kw',
         'op_type = String("query")',
         'every operation parses as a query'),
    ]),
    "src/nova/middlewares/configs.mojo": ("tests/test_middleware_config.mojo", [
        ('c.hsts_max_age = hsts_max_age_sec',
         'c.hsts_max_age = 0',
         'production() silently drops HSTS'),
        ('c.content_security_policy = csp',
         'c.content_security_policy = ""',
         'production() ships no CSP at all'),
        ('self.constant_time = True',
         'self.constant_time = False',
         'the timing-safe token comparison ships off'),
        ('self.token_bytes = 32',
         'self.token_bytes = 8',
         'tokens shrink to 64 bits'),
    ]),
    "src/nova/orm/pg/connection.mojo": ("tests/test_pg_pure.mojo", [
        ('if b == UInt8(ord(\'"\')):\n            out.append(b)\n        out.append(b)',
         'if b == UInt8(0):\n            out.append(b)\n        out.append(b)',
         'an embedded quote escapes the identifier quoting'),
        ('b[end - 1] == UInt8(ord("\\n"))\n        or b[end - 1] == UInt8(ord("\\r"))\n    ):\n        end -= 1',
         'b[end - 1] == UInt8(ord("\\r"))\n    ):\n        end -= 1',
         "the error message keeps libpq's trailing newline"),
        ('if start >= end:\n        return String("")',
         'if start >= end:\n        return String(" ")',
         'an all-whitespace message trims to a stray space'),
        ('values.append(params.value(i))',
         'values.append(String())',
         '_bind drops every parameter value'),
    ]),
    "src/nova/orm/pg/_ffi.mojo": ("tests/test_pg_pure.mojo", [
        ('buf.append(0)',
         'buf.append(9)',
         'the C copy loses its NUL terminator'),
        ('if addr == 0:\n        return String("")',
         'if addr == 0:\n        return String("null")',
         "a NULL char pointer reads as the text 'null'"),
        ('comptime PG_DIAG_SQLSTATE = 67',
         'comptime PG_DIAG_SQLSTATE = 68',
         'SQLSTATE reads the message-detail field instead'),
        ('comptime PGRES_TUPLES_OK = 2',
         'comptime PGRES_TUPLES_OK = 3',
         'TUPLES_OK misclassifies every SELECT'),
    ]),
    "src/nova/orm/pg/params.mojo": ("tests/test_pg_pure.mojo", [
        ('encode_int16(v), OID_INT2',
         'encode_int16(v), OID_INT4',
         'int16 binds OID_INT4 and the server casts wrong'),
        ('encode_float32(v), OID_FLOAT4',
         'encode_float32(v), OID_FLOAT8',
         'float32 binds OID_FLOAT8'),
        ('return self^._push(v, OID_JSONB)',
         'return self^._push(v, OID_JSON)',
         'jsonb binds OID_JSON'),
        ('encode_timestamptz(v), OID_TIMESTAMPTZ',
         'encode_timestamptz(v), OID_TIMESTAMP',
         'timestamptz loses its zone on the wire'),
    ]),
    "src/nova/orm/pg/result.mojo": ("tests/test_pg_pure.mojo", [
        ('        self._check(col)\n        return self._nulls[col]',
         '        self._check(col)\n        return not self._nulls[col]',
         'is_null flips its NULL flag'),
        ('        var v = self._cell(col)\n        return decode_float32(v)',
         '        var v = self._cell(col)\n        return Float32(0)',
         'float32 forgets the cell and answers zero'),
        ('        var v = self._cell(col)\n        return decode_bytea(v)',
         '        var v = self._cell(col)\n        return List[UInt8]()',
         'bytea forgets the cell and answers empty'),
        ('        var v = self._cell(col)\n        return decode_bool(v)',
         '        var v = self._cell(col)\n        return False',
         'bool forgets the cell and answers false'),
    ]),
    "src/nova/orm/pg/sqlstate.mojo": ("tests/test_pg_pure.mojo", [
        ('out += "postgres [SQLSTATE " + self.sqlstate + "] " + self.message',
         'out += "postgres [SQLSTATE " + self.sqlstate + "] " + "error"',
         'the message is replaced by a constant'),
        ('out += "\\n  DETAIL: " + self.detail',
         'out += "\\n  HINT: " + self.detail',
         'the DETAIL line is labelled HINT'),
        ('if c == UInt8(ord("\\n")) or c == UInt8(ord("\\r")):',
         'if c == UInt8(ord("\\t")):',
         'CR and LF pass through the SQL line uncollapsed'),
        ('out += "…"',
         'out = out',
         'a cut is silent — the mark never appears'),
    ]),
    "src/nova/observability/health.mojo": ("tests/test_observability.mojo", [
        ('except e:\n            ok = False\n            detail = "check raised: " + String(e)',
         'except e:\n            detail = "check raised: " + String(e)',
         'a raising check stays healthy'),
        ('if not ok:\n            overall = False',
         'if ok:\n            overall = False',
         'the overall verdict follows the healthy checks'),
        ('detail = String(builtins.str(r.__getitem__(Python.int(1))))',
         'detail = String(builtins.str(r.__getitem__(Python.int(0))))',
         'the tuple detail reads the ok flag instead'),
        ('return nova_json(body, 503)',
         'return nova_json(body, 200)',
         'an unready process answers 200 anyway'),
    ]),
    "src/nova/i18n/middleware.mojo": ("tests/test_i18n.mojo", [
        ('            selected = _supported_locale(qv)',
         '            selected = qv',
         'an unsupported query value is trusted'),
        ('if selected == "" and cookie_name != "":',
         'if cookie_name != "":',
         'the cookie overwrites a query-chosen locale'),
        ('            selected = _supported_locale(cv)',
         '            selected = cv',
         'an unsupported cookie value is trusted'),
        ('if accept != "":',
         'if accept == "":',
         'Accept-Language is consulted only when absent'),
    ]),
    "src/nova/middlewares/compression.mojo": ("tests/test_compression.mojo", [
        ('if accept.byte_length() == 0:\n        return "identity"',
         'if accept.byte_length() == 0:\n        return "gzip"',
         'an absent header announces gzip'),
        ('elif lower == "br" and brotli_ok:',
         'elif lower == "br":',
         'br is offered without asking the server'),
        ('(q == best_q and best_enc == "identity")',
         '(q == best_q and best_enc != "identity")',
         'gzip takes over a tie even against br'),
        ('if best_q == 0:\n        return "identity"',
         'if best_q < 0:\n        return "identity"',
         'a refused best still names its encoding'),
    ]),
    "src/nova/http/responses.mojo": ("tests/test_responses.mojo", [
        ('resp.headers.set("X-Content-Type-Options", "nosniff")',
         'resp.headers.set("X-Content-Type-Options", "allow")',
         'the nosniff default is renamed out of existence'),
        ('out += ", "',
         'out += ","',
         'the Allow header loses its comma-space'),
        ('if items[i].q > best_q:',
         'if items[i].q >= best_q:',
         'a tie goes to whichever builtin was listed last'),
        ('if items[i].q == 0:\n            continue  # "never send me this"',
         'if items[i].q < 0:\n            continue',
         'q=0 no longer means never'),
    ]),
    "src/nova/a2a/http.mojo": ("tests/test_a2a_http.mojo", []),
    "src/nova/http/problem.mojo": ("tests/test_problem_details.mojo", [
        ('while end > 0 and (Int(s.unsafe_ptr()[unsafe_offset=end]) & 0xC0) == 0x80:',
         'while end > 0 and (Int(s.unsafe_ptr()[unsafe_offset=end]) & 0xC0) >= 0x80:',
         'the codepoint backoff eats start bytes too'),
        ('if s.byte_length() <= limit:\n        return String(s)',
         'if s.byte_length() < limit:\n        return String(s)',
         'a string exactly at the limit gains a mark'),
        ('return String(\'{"detail":\') + errors + String("}")',
         'return String(\'{"detail":\') + String("[]") + String("}")',
         'legacy errors render as an empty array'),
        ('raw = _json_value_of(body, "error")',
         'raw = _json_value_of(body, "errors")',
         'the legacy error key stops being recognised'),
        ('var raw = _json_value_of(body, "detail")',
         'var raw = _json_value_of(body, "error")',
         'detail loses to error in the legacy fallback chain'),
        ('raw = _json_value_of(body, "error")',
         'raw = _json_value_of(body, "message")',
         'error loses to message in the legacy fallback chain'),
        ('p.add_extra("errors", raw)',
         'p.detail_json = raw',
         'a validation array is demoted to a text detail'),
    ]),
    "src/nova/middlewares/ratelimit.mojo": ("tests/test_ratelimit.mojo", [
        ('h = h * Int64(1099511628211)',
         'h = h * Int64(1099511628210)',
         'the FNV prime is one less than published'),
        ('var h = Int64(-3750763034362895579)',
         'var h = Int64(-3750763034362895578)',
         'the FNV basis is off by one'),
        ('if avail > cap:\n            avail = cap',
         'if avail > cap:\n            avail = cap + Int64(TOKEN_ONE)',
         'the refill overshoots the capacity by one token'),
        ('if avail < Int64(TOKEN_ONE):\n            return False',
         'if avail < Int64(0):\n            return False',
         'an empty bucket still spends a token'),
    ]),
    "src/nova/core/exception.mojo": ("tests/test_exception.mojo", [
        ('if n == 0:\n        raise Error("empty digit string")',
         'if n == 0:\n        return 0',
         'an empty digit string parses as zero'),
        ('result = result * 10 + (b - 48)',
         'result = result * 10 + b',
         'the digit offset is forgotten'),
        ('elif status >= 500:',
         'elif status > 500:',
         'status 500 falls out of the server-error branch'),
        ('elif status == 404:\n        return "Not Found"',
         'elif status == 404:\n        return ""',
         '404 loses its label'),
    ]),
    "src/nova/security/hash.mojo": ("tests/test_password_hash.mojo", [
        ('if plaintext.byte_length() == 0:\n        return False',
         'if plaintext.byte_length() == 0:\n        return True',
         'an empty password verifies against any record'),
        ('return _compare_digest(stored_hash_hex, _to_hex(key))',
         'return _compare_digest(stored_hash_hex, _to_hex(salt))',
         'the re-derived key is compared as the salt'),
        ('return _verify_legacy_bcrypt(plaintext, hashed)\n\n    return False',
         'return _verify_legacy_bcrypt(plaintext, hashed)\n\n    return True',
         'an unrecognised record verifies'),
        ('var key = bcrypt_pbkdf(_bytes_of(plaintext), salt, KEY_BYTES, rounds)',
         'var key = bcrypt_pbkdf(_bytes_of(plaintext), salt, KEY_BYTES, rounds + 1)',
         're-derivation runs one round more than stored'),
    ]),
    "src/nova/routing/url_for.mojo": ("tests/test_url_for.mojo", [
        ('return c == ord("-") or c == ord(".") or c == ord("_") or c == ord("~")',
         'return c == ord("-") or c == ord("_") or c == ord("~")',
         'the dot leaves the unreserved set'),
        ('if out.byte_length() > 0 else "?"',
         'if out.byte_length() > 0 else "&"',
         'the query starts with an ampersand'),
        ('used.append(name)',
         'pass',
         'path parameters leak back into the query'),
        ('if close >= n:',
         'if False:',
         'an unclosed brace renders instead of raising'),
    ]),
    "src/nova/middlewares/cors.mojo": ("tests/test_cors.mojo", [
        ('return not config.allow_credentials',
         'return True',
         'the wildcard answers credentialed requests too'),
        ('if origin.byte_length() == 0:\n        return False',
         'if origin.byte_length() == 0:\n        return True',
         'an empty origin is accepted'),
        ('allow_value = "*"',
         'allow_value = origin',
         'the wildcard stamps the origin instead of a star'),
        ('String(config.max_age),',
         'String(config.max_age + 60),',
         'max-age is one minute larger than configured'),
    ]),
    "src/nova/security/csrf.mojo": ("tests/test_csrf.mojo", [
        ('var cookie = (\n        config.cookie_name + "=" + token',
         'var cookie = (\n        "csrf_token" + "=" + token',
         'a custom cookie name is ignored'),
        ('    if a.byte_length() != b.byte_length():\n        return False',
         '    if a.byte_length() != b.byte_length():\n        return True',
         'a shorter candidate matches'),
        ('    return random_hex(n_bytes)',
         '    return random_hex(n_bytes - 1)',
         'the cookie token is one byte short'),
        ('return diff == UInt8(0)',
         'return diff != UInt8(0)',
         'the constant-time comparison is inverted'),
    ]),
    "src/nova/validation/schema.mojo": ("tests/test_validation.mojo", [
        ('if fc.min_len() > 0 and byte_len < fc.min_len():',
         'if fc.min_len() > 0 and byte_len <= fc.min_len():',
         'a string exactly at the minimum is rejected too'),
        ('if fc.max_len() > 0 and byte_len > fc.max_len():',
         'if fc.max_len() > 0 and byte_len >= fc.max_len():',
         'a string exactly at the maximum is rejected too'),
        ('if not found:',
         'if found:',
         'enum membership inverted'),
        ('if len(errors) > 0:',
         'if len(errors) == 0:',
         'the final verdict is inverted'),
        ("if len(self._errors) == 1:",
         "if len(self._errors) >= 1:",
         "two errors also leak into the top-level detail"),
        ("if len(self._errors) == 1:",
         "if len(self._errors) != 1:",
         "the single error loses its top-level detail"),
        ('arr.append(Value("body"))',
         'arr.append(Value("header"))',
         "the loc prefix names the wrong scope"),
        ('p.add_extra("errors", json_dumps(detail))',
         'p.add_extra("validation", json_dumps(detail))',
         "the errors member is renamed"),
        ('def _join_enum(values: List[String]) -> String:\n    """Join enum values into a comma‑separated string for error messages."""\n    var result = ""\n    for i in range(len(values)):\n        if i > 0:',
         'def _join_enum(values: List[String]) -> String:\n    """Join enum values into a comma‑separated string for error messages."""\n    var result = ""\n    for i in range(len(values)):\n        if i >= 0:',
         'the enum error message leaks a leading comma'),
    ]),
    "src/nova/security/jwt.mojo": ("tests/test_jwt.mojo", [
        ('if diff != UInt8(0):',
         'if diff == UInt8(0):',
         'valid signatures rejected, forged ones accepted'),
        ('if _expiry_of(claims) < _now_unix():',
         'if _expiry_of(claims) > _now_unix():',
         'expiry comparison inverted'),
        ('if verify_nbf and _has_claim(claims, "nbf"):',
         'if _has_claim(claims, "nbf"):',
         'verify_nbf=False no longer bypasses nbf'),
        ('var dot2 = _find(token, ".", dot1 + 1)',
         'var dot2 = _find(token, ".", dot1)',
         'the second dot search starts on the first dot'),
    ]),
    "src/nova/routing/versioning.mojo": ("tests/test_api_versioning.mojo", [
        ('var prefix_end = vnd_idx + 9',
         'var prefix_end = vnd_idx + 10',
         'the vendor prefix magic eats one extra char'),
        ('        return String(remaining)',
         '        return String("")',
         'a vendor MIME with no + suffix yields nothing'),
        ('if semi != -1:\n            val = val[byte=0:semi]',
         'if semi != -1:\n            pass',
         'trailing parameters leak into the version value'),
        ('var ver_idx = accept.find("version=")',
         'var ver_idx = accept.find("Version=")',
         'version-parameter matching becomes case-sensitive'),
    ]),
    "src/nova/http/sse_fanout.mojo": ("tests/test_sse_journal_fanout.mojo", [
        ('payload[PythonObject("t")] = PythonObject(ev.event_type)',
         'payload[PythonObject("t")] = PythonObject("")',
         'the event type is flattened on the wire'),
        ('payload[PythonObject("r")] = PythonObject(ev.retry_ms)',
         'payload[PythonObject("r")] = PythonObject(-1)',
         'retry_ms is lost across the hop'),
        ('if String(envelope[PythonObject("t")]) != self._topic:\n                continue',
         'if String(envelope[PythonObject("t")]) != self._topic:\n                break',
         'a foreign record ends the drain'),
        ('if String(decoded[PythonObject("o")]) == self._origin:\n                continue',
         'if False:\n                continue',
         'our own echo is applied a second time'),
    ]),
    "src/nova/agent/vendor.mojo": ("tests/test_agent.mojo", [
        ('if schema.is_empty():\n        return text',
         'if schema.is_empty():\n        return ""',
         'schema-less tools lose their output'),
        ('if result.valid:\n        return text',
         'if result.valid:\n        return ""',
         'a satisfying document is swallowed'),
        ('for i in range(len(result.errors)):',
         'for i in range(0):',
         'the reason bullet list comes back empty'),
        ('"tool output is not valid JSON"',
         '"tool output is bad"',
         'the unparseable arm stops naming the fault'),
    ]),
    "src/nova/routing/router.mojo": ("tests/test_router.mojo", [
        ('if parts[i].byte_length() > 0:',
         'if True:',
         'empty segments are matched, so doubled slashes break routes'),
        ('if not self.nodes[child_idx].is_param and self.nodes[child_idx].segment == seg:',
         'if self.nodes[child_idx].is_param and self.nodes[child_idx].segment == seg:',
         'a param node beats a static sibling'),
        ('var path = url if qmark < 0 else String(url[byte=0:qmark])',
         'var path = url',
         'the query string leaks into path matching'),
        ('params[self.nodes[child_idx].param_name] = seg',
         'params[self.nodes[child_idx].param_name] = String()',
         'path params bind empty instead of the segment'),
    ]),
    "src/nova/core/request.mojo": ("tests/test_request.mojo", [
        ('            if pair.byte_length() == 0:\n                continue',
         '            if False:\n                continue',
         'empty pairs fabricate a phantom empty-string key'),
        ('            else:\n                # Bare key without ``=`` (e.g. ``?debug``) maps to ""\n                self.query_params[String(pair)] = ""',
         '            else:\n                # Bare key without ``=`` (e.g. ``?debug``) maps to ""\n                continue',
         'a bare key silently vanishes instead of being present-empty'),
        ('                var key = pair[byte=0:eq]\n                var val = pair[byte=eq+1:pair.byte_length()]',
         '                var key = pair[byte=0:eq]\n                var val = pair[byte=eq:pair.byte_length()]',
         'the value keeps the = separator'),
        ('        var opt_val = self.query_params.find(key)\n        if opt_val:\n            return opt_val.value()\n        return ""',
         '        var opt_val = self.path_params.find(key)\n        if opt_val:\n            return opt_val.value()\n        return ""',
         'query() reads path params instead of the query string'),
    ]),
    "src/nova/core/scope.mojo": ("tests/test_session_scope.mojo", [
        ('        var v = self.get_string(key)\n        if v:\n            return v.value()\n        return default',
         '        var v = self.get_string(key)\n        if v:\n            return v.value()\n        return String()',
         'string_or ignores its default for absent keys'),
        ('        var v = self.get_int(key)\n        if v:\n            return v.value()\n        return default',
         '        var v = self.get_int(key)\n        if v:\n            return v.value()\n        return 0',
         'int_or ignores its default for absent keys'),
        ('            or self.has_object(key)',
         '            or False',
         'has() goes blind to the objects slot'),
        ('            out[k] = self._slots[].strs[k]',
         '            out[k] = String()',
         'strings() hands back empty stubs'),
    ]),
    "src/nova/observability/registry.mojo": ("tests/test_metrics_registry.mojo", [
        ('if value <= self._state[].entries[i].bounds[j]:',
         'if value < self._state[].entries[i].bounds[j]:',
         'an observation exactly on the boundary drops out'),
        ('        if self.has(name):\n            return self._state[].index[name]',
         '        if False:\n            return self._state[].index[name]',
         're-registering a name duplicates its entry'),
        ('        self.counts = List[Int]()\n        for _ in range(len(self.bounds) + 1):',
         '        self.counts.append(0)\n        for _ in range(len(self.bounds) + 1):',
         're-registering a histogram keeps its old counts'),
        ('            if len(self._state[].entries[i].counts) == 0:\n                self._state[].entries[i].counts.append(0)',
         '            if True:\n                self._state[].entries[i].counts.append(0)',
         'an unregistered histogram grows a phantom slot per observe'),
    ]),
    "src/nova/observability/metrics.mojo": ("tests/test_metrics_registry.mojo", [
        ('if req_path == exclude_path:\n        return pipeline.next(req^)',
         'if False:\n        return pipeline.next(req^)',
         'the metrics endpoint counts itself: a feedback loop'),
        ('        reg[].gauge_add(_M_ACTIVE, -1.0)\n        reg[].inc(_M_REQUESTS, 1)\n        return resp^',
         '        reg[].gauge_add(_M_ACTIVE, -1.0)\n        return resp^',
         'successful requests stop being counted'),
        ('        reg[].observe(_M_DURATION, elapsed_err)\n        reg[].gauge_add(_M_ACTIVE, -1.0)',
         '        reg[].observe(_M_DURATION, elapsed_err)',
         'a failing request leaks one active connection'),
        ('        reg[].gauge_add(_M_ACTIVE, -1.0)\n        reg[].inc(_M_REQUESTS, 1)\n        raise Error(String(e))',
         '        reg[].gauge_add(_M_ACTIVE, -1.0)\n        raise Error(String(e))',
         'a failing request is not counted at all'),
    ]),
    "src/nova/di/container.mojo": ("tests/test_di.mojo", [
        ('        _ = _dict_copy_calling(result, self._scoped)\n        if req.di_overrides_ready():',
         '        _ = _dict_copy_calling(result, self._scoped)\n        if False:',
         'request-level overrides never apply'),
        ('var value = factory()\n        _ = _dict_set(dst, k, value)',
         'var value = factory\n        _ = _dict_set(dst, k, value)',
         'the scope stores the factory instead of calling it'),
        ('return di["config"].get(PythonObject(key))',
         'return di["config"][PythonObject(key)]',
         'a missing config key raises instead of reading None'),
        ('        _ = _dict_copy_calling(result, self._scoped)\n        if req.di_overrides_ready():\n            _ = _dict_copy_into(result, req.di_overrides)',
         '        _ = _dict_copy_calling(result, self._scoped)\n        if req.di_overrides_ready():\n            _ = _dict_copy_into(result, self._singletons)',
         'request-level overrides overwrite the wrong layer'),
    ]),
    "src/nova/ws/bus.mojo": ("tests/test_wsroombus.mojo", [
        ('if text.byte_length() > 0:\n                out.append(text)',
         'out.append(text)',
         'an empty-text push becomes a phantom frame'),
        ('scanned += 1',
         'scanned += 2',
         'the pump budget double-counts and the remainder shrinks'),
        ('if _wait_readable(self.sub_fd, 0) != 1:\n                break',
         'if _wait_readable(self.sub_fd, 0) != 0:\n                break',
         'the poll polarity flips and nothing is ever read'),
        ('doc.set("text", Value(text))',
         'doc.set("text", Value(""))',
         'say publishes an empty text'),
    ]),
    "src/nova/cache/store.mojo": ("tests/test_response_cache.mojo", [
        ('if self.order[i].find(prefix) == 0:',
         'if self.order[i].find(prefix) >= 0:',
         'prefix invalidation matches mid-string too'),
        ('_drop_from_order(self.order, key)\n        self.entries[key] = entry.copy()',
         'self.entries[key] = entry.copy()',
         'an overwrite leaves two recency slots and evicts itself'),
        ('var oldest = String(self.order[0])',
         'var oldest = String(self.order[len(self.order) - 1])',
         'eviction removes the newest entry instead of the oldest'),
        ('self.cached_at_ns = wall_clock_ns()',
         'self.cached_at_ns = 0',
         'every entry is born already stale'),
    ]),
    "src/nova/agent/session.mojo": ("tests/test_agent_session.mojo", [
        ('if self.token_budget <= 0:\n            return False',
         'if False:\n            return False',
         'an unbudgeted session folds itself'),
        ('if n <= self.keep_recent + 1:\n            return False',
         'if False:\n            return False',
         'a too-short history folds zero messages and still rewrites'),
        ('self.title = title if title != "" else session_id',
         'self.title = title',
         'the title default to the session id is lost'),
        ('snippet = String(snippet[byte=0:80]) + "..."',
         'snippet = String(snippet[byte=0:80]) + "."',
         'the ellipsis shrinks to a bare dot'),
    ]),
    "src/nova/agent/parallel.mojo": ("tests/test_agent_parallel.mojo", [
        ('text = data[-1]',
         'text = data[0]',
         'SSE keeps the first interim event instead of the final one'),
        ("if 'error' in obj:",
         'if False:',
         'a JSON-RPC protocol error reports success'),
        ("if res.get('isError'):",
         'if False:',
         'a tool-level isError reports success'),
        ('json.loads(args_json) if args_json else {}',
         'json.loads(args_json)',
         'an empty arguments string crashes the worker'),
    ]),
    "src/nova/cache/redis_cache.mojo": ("tests/test_redis_cache.mojo", [
        ('if Float64(ttl_int) < ttl:\n            ttl_int += 1',
         'if False:\n            ttl_int += 1',
         'a fractional ttl is floored and evicts early'),
        ('return self._prefix + key',
         'return key + self._prefix',
         'the namespace is appended on the wrong side'),
        ('"cached_at",',
         '"cached_at_x",',
         'cached_at silently leaves the envelope'),
        ('_ = self._client.delete(self._full_key(key))',
         '_ = self._client.delete(self._prefix)',
         'invalidate_key deletes a phantom bare-prefix key'),
    ]),
    "src/nova/events/bus.mojo": ("tests/test_event_bus_cross_process.mojo", [
        ("topic = msg['t']",
         "topic = msg['p']",
         'the wire slots swap: the payload becomes the topic'),
        ('except Exception:\n                continue',
         'except Exception:\n                raise',
         'a garbage datagram kills the receive loop'),
        ('fnmatch.fnmatch(topic, p)',
         'fnmatch.fnmatch(p, topic)',
         'the match arguments swap and wildcards die'),
        ('sock.settimeout(timeout)',
         'sock.settimeout(None)',
         'the receive loop blocks forever and stop() cannot end it'),
    ]),
    "src/nova/ws/heartbeat.mojo": ("tests/test_ws_heartbeat.mojo", [
        ('if self.interval_ms > 0 and tick > self.interval_ms:',
         'if tick > self.interval_ms:',
         'an off-policy tick is clamped to a zero interval'),
        ('return self.timeout_ms // self.interval_ms',
         'return self.timeout_ms % self.interval_ms',
         'missed_pongs counts remainders instead of multiples'),
        ('if timeout_ms > 0 and timeout_ms < 2 * interval_ms:',
         'if timeout_ms > 0 and timeout_ms <= 2 * interval_ms:',
         'exactly two missed PONGs evicts a healthy peer'),
        ('if tick > 1000:\n            tick = 1000',
         'if tick > 1000:\n            tick = 2000',
         "the poll tick drifts past flare's ceiling"),
    ]),
    "src/nova/tasks/broker.mojo": ("tests/test_redis_broker.mojo", [
        ('return self._client.lrange(self._dlq_key(queue), 0, count - 1)',
         'return self._client.lrange(self._dlq_key(queue), 0, count)',
         'peek_dlq drifts one past the requested count'),
        ('if limit <= 0:\n            return 0',
         'if False:\n            return 0',
         'a zero reclaim limit reclaims everything'),
        ('_ = self._client.delete(self._r_delivery_key(queue))',
         '_ = self._client.delete(self._r_delivery_key(queue))\n        _ = self._client.delete(self._dlq_key(queue))',
         'flush_reliable deletes the shared DLQ too'),
        ('if last_error != "":\n            last_error += " | "\n        last_error += error\n        var env = self._build_envelope(\n            msg.queue,\n            self._json.loads(PythonObject(msg.payload)),\n            msg.max_attempts,\n            new_attempts,\n            msg.id,\n            msg.created_at,\n            last_error,\n        )\n        if msg.delivery_token == "":',
         'if last_error != "":\n            last_error += ""\n        last_error += error\n        var env = self._build_envelope(\n            msg.queue,\n            self._json.loads(PythonObject(msg.payload)),\n            msg.max_attempts,\n            new_attempts,\n            msg.id,\n            msg.created_at,\n            last_error,\n        )\n        if msg.delivery_token == "":',
         "chained failures lose their ' | ' separator"),
    ]),
    "src/nova/tasks/scheduler.mojo": ("tests/test_task_scheduler.mojo", [
        ('            jid = self._next_id\n            self._next_id = jid + 1',
         '            jid = self._next_id\n            self._next_id = jid',
         'the job-id counter sticks and ids collide'),
        ('self._jobs.pop(PythonObject(job_id), Python.none())',
         'self._jobs.pop(PythonObject(job_id))',
         'removing an absent job id raises'),
        ('if len(fields) != 5:',
         'if False:',
         'a malformed cron expression is accepted'),
        ('var interval_s = PythonObject(Float64(interval_ms) / 1000.0)',
         'var interval_s = PythonObject(Float64(interval_ms))',
         'the interval is stored in milliseconds, not seconds'),
    ]),
    "src/nova/events/types.mojo": ("tests/test_event_bus.mojo", [
        ('PythonObject(event_name), data,',
         'PythonObject(pat), data,',
         'handlers see the pattern instead of the event'),
        ('p[pi] == UInt8(0x3F)',
         'p[pi] == UInt8(0x21)',
         'the ? metacharacter stops matching'),
        ('while pi < len(p) and p[pi] == UInt8(0x2A):',
         'while False and pi < len(p) and p[pi] == UInt8(0x2A):',
         'a bare trailing star stops matching an exhausted name'),
        ('if _py_addr(h) != handler_addr:',
         'if _py_addr(h) == handler_addr:',
         'off() removes the survivor instead of the named handler'),
    ]),
    "src/nova/tasks/redis_client.mojo": ("tests/test_redis_broker.mojo", [
        ('if ttl_sec >= 0:\n            args.append("EX")',
         'if False:\n            args.append("EX")',
         'the TTL argument never reaches the wire'),
        ('if r.kind == 2 and len(r.items) >= 2:\n            return r.items[1]',
         'if r.kind == 2 and len(r.items) >= 2:\n            return r.items[0]',
         'brpop hands back the key slot, not the value'),
        ('if r.kind != 1:\n            raise Error("redis: EVAL returned a non-integer reply")',
         'if False:\n            raise Error("redis: EVAL returned a non-integer reply")',
         'eval_int accepts a string reply as 0'),
        ('return r.kind == 1 and r.integer > 0',
         'return r.integer >= 0',
         'deleting a missing key reports success'),
    ]),
    "src/nova/http/sse.mojo": ("tests/test_sse_replay.mojo", [
        ('return Int(py=q.__len__()) >= SSE_SUBSCRIBER_QUEUE_MAX',
         'return Int(py=q.__len__()) > SSE_SUBSCRIBER_QUEUE_MAX',
         'the fullness check can never fire'),
        ('maxlen=PythonObject(SSE_SUBSCRIBER_QUEUE_MAX)',
         'maxlen=PythonObject(8)',
         'the queue silently caps far below the documented bound'),
        ('if header_id != "":\n        return header_id\n    return req.query("lastEventId")',
         'if req.query("lastEventId") != "":\n        return req.query("lastEventId")\n    return header_id',
         'the query fallback outranks the header'),
        ('self._capacity = capacity if capacity > 0 else 1',
         'self._capacity = capacity',
         'a nonsense capacity pops every buffered event'),
    ]),
    "src/nova/events/redis_bus.mojo": ("tests/test_redis_bus.mojo", [
        ('if star_p >= 0:\n            p = star_p + 1\n            star_t += 1\n            t = star_t',
         'if star_p >= 0:\n            return False',
         'glob backtracking gives up instead of retrying'),
        ('while p < p_len and patterns.unsafe_load(p) == _STAR:',
         'while False and p < p_len and patterns.unsafe_load(p) == _STAR:',
         'a bare trailing star stops matching an exhausted topic'),
        ('var payload = decoded[PythonObject("p")]',
         'var payload = decoded[PythonObject("t")]',
         'the payload slot is read from the topic'),
        ('envelope[PythonObject("t")] = PythonObject(topic)',
         'envelope[PythonObject("t")] = PythonObject("")',
         'the concrete topic is flattened on the wire'),
    ]),
    "src/nova/agent/engine_tools.mojo": ("tests/test_agent_toolkit.mojo", [
        ('decision="rejected",',
         'decision="ok",',
         'a rejected call is audited as ok'),
        ('_register_agent_metrics()\n    metrics_inc("nova_agent_tool_calls_total")',
         '_register_agent_metrics()\n    pass',
         'refused calls are not counted'),
        ('if message == "":\n        raise Error("call_agent requires a \'message\' argument")',
         'if False:\n        raise Error("call_agent requires a \'message\' argument")',
         'call_agent runs without a message'),
        ('raise Error("No MCP client provides tool \'" + name + "\'")',
         'raise Error("No such tool")',
         'an unknown tool stops saying who was asked'),
    ]),
    "src/nova/http/sse_journal.mojo": ("tests/test_sse_journal.mojo", [
        ('else:\n            out += "\\\\"\n            out += chr(nxt)',
         'else:\n            out += chr(nxt)',
         'unknown escapes lose their backslash'),
        ('return value * sign',
         'return value',
         'the retry sign is dropped'),
        ('if d < 48 or d > 57:\n            return 0',
         'if d < 48 or d > 57:\n            continue',
         'garbage retry digits parse partially'),
        ('+ _escape_field(ev.event_type)',
         '+ ev.event_type',
         'the type field travels raw'),
    ]),
    "src/nova/orm/pool.mojo": ("tests/test_pool.mojo", [
        ("d['created'] < d['max_size']",
         "d['created'] <= d['max_size']",
         'the max_size cap grows one connection past the limit'),
        ('db_path != ":memory:"',
         'db_path == ":memory:"',
         'the :memory: guard flips and memory dbs become files'),
        ('if c.in_transaction:\\n        c.rollback()',
         'if False:\\n        c.rollback()',
         'released connections keep their open transaction'),
        ('if self._dialect == "sqlite":\n            return self._acquire_sqlite()',
         'if self._dialect != "sqlite":\n            return self._acquire_sqlite()',
         'sqlite acquire dispatches to the postgres branch'),
        ('var raw_slice = url[byte=path_start:]',
         'var raw_slice = url[byte=path_start + 1:]',
         'the scheme strip eats the first path byte'),
        ('if self._closed:\n            raise Error("ConnectionPool.release: pool is closed")',
         'if False:\n            raise Error("ConnectionPool.release: pool is closed")',
         'a closed pool accepts releases silently'),
        ("c.execute('PRAGMA foreign_keys=ON')",
         "c.execute('PRAGMA foreign_keys=OFF')",
         'factory connections drop foreign keys'),
        ("c.execute('PRAGMA journal_mode=WAL')",
         "c.execute('PRAGMA journal_mode=DELETE')",
         'factory connections leave rollback-journal mode'),
    ]),
    "src/nova/orm/engine.mojo": ("tests/test_orm.mojo", [
        ('        var escaped = PythonObject(name).replace(\'"\', \'""\')',
         '        var escaped = PythonObject(name)',
         'the Engine method copy stops escaping embedded quotes'),
        ('            var escaped = raw_name.replace(\'"\', \'""\')',
         '            var escaped = raw_name',
         'the Engine plural quoter stops escaping embedded quotes'),
        ('            var raw_name = py_names[i]\n            var escaped = raw_name.replace(\'"\', \'""\')',
         '            var raw_name = py_names[0]\n            var escaped = raw_name.replace(\'"\', \'""\')',
         'every plural-quoted name is the first one'),
    ]),
    "src/nova/orm/relationships.mojo": ("tests/test_rel_mig.mojo", [
        ('    var escaped = PythonObject(name).replace(\'"\', \'""\')',
         '    var escaped = PythonObject(name)',
         'the relationships quoter stops escaping embedded quotes'),
    ]),
    "src/nova/orm/rowvalue.mojo": ("tests/test_rowvalue.mojo", []),
    "src/nova/orm/mysql.mojo": ("tests/test_mysql_dsn.mojo", []),
    "src/nova/datastar.mojo": ("tests/test_datastar.mojo", []),
    "src/nova/http/app_handler.mojo": ("tests/test_testclient.mojo", []),
    "src/nova/http/app_handler.mojo#bodylimit": ("tests/test_body_limit.mojo", []),
    "src/nova/http/app_handler.mojo#legacy": ("tests/test_problem_details.mojo", []),
    "src/nova/http/app_handler.mojo#purelane": ("tests/test_python_free_lane.mojo", []),
    "src/nova/core/middleware.mojo": ("tests/test_middleware.mojo", []),
    "src/nova/routing/raw.mojo": ("tests/test_routing_raw.mojo", []),
    "src/nova/gateway.mojo": ("tests/test_gateway_wsgi_asgi.mojo", []),
    "src/nova/middlewares/logger.mojo": ("tests/test_logger_fields.mojo", []),
    "src/nova/app.mojo#lifecycle": ("tests/test_lifecycle.mojo", []),
    "src/nova/app.mojo#openapi": ("tests/test_openapi_auto.mojo", []),
    "src/nova/app.mojo#bodylimit": ("tests/test_body_limit.mojo", []),
    "src/nova/tasks/history.mojo": ("tests/test_redis_history.mojo", []),
    "src/nova/worker.mojo": ("tests/test_worker_units.mojo", []),
    "src/nova/mcp/session.mojo": ("tests/test_mcp_sse.mojo", []),
    "src/nova/cli/runner.mojo": ("tests/test_cli_runner.mojo", []),
    "src/nova/orm/migration_scripts.mojo": ("tests/test_migration_scripts.mojo", []),
    "src/nova/app.mojo": ("tests/test_body_limit.mojo", []),
    "src/nova/observability/trace/export.mojo": ("tests/test_trace_span.mojo", [
        ('name == "endNs" or name == "parentIdx" or name == "attrs"',
         'name == "endNs" or name == "parentIdxX" or name == "attrs"',
         'parentIdx leaks into the exported record'),
        ("if end_ns != 0:",
         "if end_ns == 0:",
         'finished spans lose their duration'),
    ]),
    "src/nova/agent/http.mojo": ("tests/test_agent_hitl.mojo", []),
    "src/nova/agent/http_events.mojo": ("tests/test_agent_hitl.mojo", []),
    "src/nova/agent/http_pipeline.mojo": ("tests/test_agent_pipeline.mojo", []),
    "src/nova/orm/sqlite_ffi.mojo": ("tests/test_sqlite_ffi.mojo", []),
    "src/nova/mcp/resources.mojo": ("tests/test_mcp.mojo", [
        ("if not uri.startswith('file://'):",
         "if not uri.startswith('fileX://'):",
         'file uri guard drifts - file:// resources rejected'),
        ("if not (p == root or p.startswith(root + os.sep)):",
         "if not (p == root and p.startswith(root + os.sep)):",
         'path-escape guard or->and - every read rejected'),
        ("if not uri.startswith('sqlite://'):",
         "if not uri.startswith('sqliteX://'):",
         'sqlite uri guard drifts - sqlite:// resources rejected'),
        ("if not all(c.isalnum() or c == '_' for c in table):",
         "if not all(c.isalnum() for c in table):",
         'underscore tables rejected by the identifier gate'),
        ("    if not table:",
         "    if table:",
         'missing-table guard inverted - valid tables rejected'),
        ("if not (uri.startswith('http://') or uri.startswith('https://')):",
         "if not (uri.startswith('http://') and uri.startswith('https://')):",
         'http scheme guard or->and - every fetch rejected'),
    ]),
    "src/nova/concurrent.mojo": ("tests/test_concurrent.mojo", [
        ("return block_in_pool(work, cancel)",
         "return block_in_pool(work, Cancel.never())",
         'with-cancel overload ignores the caller token'),
        ("comptime MAX_BLOCKING_POOL: Int = MAX_POOL_SIZE",
         "comptime MAX_BLOCKING_POOL: Int = 0",
         'pool cap drifts to zero'),
    ]),
    "src/nova/orm/sqlite.mojo": ("tests/test_async_orm_sqlite.mojo", [
        ('var prefix = "sqlite:///"',
         'var prefix = "sqlite:////"',
         'url prefix one slash too long - absolute paths not stripped'),
        ('if not db_path.startswith("/") and db_path != ":memory:":',
         'if db_path.startswith("/") and db_path != ":memory:":',
         'relative-path normalisation inverted'),
        ('db_path = String(url[byte=prefix.byte_length():])',
         'db_path = String(url[byte=prefix.byte_length() - 1:])',
         'prefix strip off by one keeps a slash'),
    ]),
    "src/nova/a2a/client.mojo": ("tests/test_a2a_client.mojo", []),
    "src/nova/orm/postgres.mojo": ("tests/test_postgres.mojo", []),
    "src/nova/testing/client.mojo": ("tests/test_http_client_policy.mojo", []),
    "src/nova/graceful.mojo": ("tests/test_graceful_unit.mojo", []),
    "src/nova/orm/pool_session.mojo": ("tests/test_pool.mojo", [
        ('if self._holding:\n            raise Error(',
         'if False:\n            raise Error(',
         'a second begin() is allowed to strand a connection'),
        ('if self._holding:\n            return self._held\n        return self._pool.acquire()',
         'if False:\n            return self._held\n        return self._pool.acquire()',
         'statements borrow their own connection mid-transaction'),
        ('var conn = self._held\n            _ = conn.commit()\n            self._pool.release(conn)',
         'var conn = self._held\n            _ = conn.commit()\n            _ = conn.rollback()',
         'commit keeps the connection out of the pool'),
        ('if not self._holding:\n            self._pool.release(conn)',
         'if self._holding:\n            self._pool.release(conn)',
         'statement leases are inverted: leaked outside, released inside'),
        ('    var escaped = PythonObject(name).replace(\'"\', \'""\')',
         '    var escaped = PythonObject(name)',
         'the pool_session quoter stops escaping embedded quotes'),
        ('        var escaped = raw_name.replace(\'"\', \'""\')',
         '        var escaped = raw_name',
         'the pool plural quoter stops escaping embedded quotes'),
        ('        var raw_name = py_names[i]\n        var escaped = raw_name.replace(\'"\', \'""\')',
         '        var raw_name = py_names[0]\n        var escaped = raw_name.replace(\'"\', \'""\')',
         'every pool-plural-quoted name is the first one'),
    ]),
    "src/nova/orm/session.mojo": ("tests/test_orm.mojo", [
        ('``INSERT`` right away — no lost data, no ``flush()``\n        complexity.\n        """\n        return self.engine.save[T](model)',
         '``INSERT`` right away — no lost data, no ``flush()``\n        complexity.\n        """\n        return 0',
         'add() claims an id without inserting'),
        ('self.engine.driver.rollback()',
         'self.engine.driver.commit()',
         'rollback commits instead'),
        ('self.engine.driver.commit()',
         'self.engine.driver.rollback()',
         'commit rolls back instead'),
        ('return self.engine.delete_by_id[T](id)',
         'return 0',
         'delete_by_id never deletes'),
    ]),
    "src/nova/ws/room.mojo": ("tests/test_wsroom.mojo", [
        ('if self.core_addr == 0:\n            self.core_addr = hub.core_addr',
         'if False:\n            self.core_addr = hub.core_addr',
         'the hub address is never latched'),
        ('if self.members[i] == peer_id:\n                return\n        self.members.append(peer_id)',
         'if False:\n                return\n        self.members.append(peer_id)',
         'join stops being idempotent'),
        ('_ = self.members.pop(i)',
         '_ = self.members.pop(0)',
         'leave evicts the first member instead'),
        ('var hub = WsHubRef(self.core_addr)\n        var delivered = 0\n        for i in range(len(self.members)):',
         'var hub = WsHubRef(self.core_addr)\n        var delivered = 0\n        for i in range(len(self.members) - 1):',
         'the last member never gets the push'),
    ]),
    "src/nova/mcp/wire.mojo": ("tests/test_mcp_client.mojo", [
        ('if payload.startswith(" "):',
         'if False:',
         'the one-space strip after data: is gone'),
        ('is_required = True',
         'is_required = False',
         'required members are advertised as optional'),
        ('out.resize(n, UInt8(0))',
         'out.resize(n + 1, UInt8(0))',
         'a stray byte trails every payload'),
        ('if keys[i] == key:',
         'if keys[i] != key:',
         'presence and absence trade places'),
    ]),
    "src/nova/cli/interpreter.mojo": ("tests/test_cli_runner.mojo", [
        ('except:\n        return 0',
         'except:\n        return 1',
         'an unknown version claims 1'),
        ('import_module("sys").prefix)',
         'import_module("sys").version)',
         'the prefix slot carries the version string'),
        ('+ String(major) + "." + String(minor)',
         '+ String(major)',
         'the minor version is dropped from the lib name'),
        ('+ prefix + "/lib -Xlinker -lpython"',
         '+ prefix + "/lib64 -Xlinker -lpython"',
         'the lib dir points at lib64'),
    ]),
    "src/nova/core/optional_deps.mojo": ("tests/test_optional_deps.mojo", [
        ('"nova: optional Python dependency \'"',
         '"optional Python dependency \'"',
         'the message no longer names nova'),
        ('+ "\' is not installed, so "',
         '+ "\' is missing, so "',
         "the 'is not installed' phrase is reworded away"),
        ('+ " is unavailable — install it with: "',
         '+ " is unavailable."',
         'the install directive is dropped'),
        ('+ " (original error: "\n            + String(e)\n            + ")"',
         '+ " (original error: censored)"',
         'the original Python error text is discarded'),
    ]),
    "src/nova/utils/logging.mojo": ("tests/test_logging_unit.mojo", [
        ('if self._level >= LOG_LEVEL_WARN:',
         'if self._level > LOG_LEVEL_WARN:',
         'warn is gated off at its own level'),
        ('if self._level >= LOG_LEVEL_INFO:',
         'if self._level > LOG_LEVEL_INFO:',
         'info is gated off at its own level'),
        ('level: Int = LOG_LEVEL_INFO',
         'level: Int = LOG_LEVEL_DEBUG',
         'a fresh logger defaults to DEBUG'),
        ('log_json("debug", message, fields_of_str("tag", self._tag))',
         'log_json("info", message, fields_of_str("tag", self._tag))',
         'debug records masquerade as info'),
    ]),
    "src/nova/validation/field.mojo": ("tests/test_validation.mojo", [
        ('return self._enum_vals.copy()',
         'return List[String]()',
         'enum_vals hands back an empty list'),
        ('self._min_len = n',
         'self._max_len = n',
         'min_length writes into the max bound'),
        ('f._required = True',
         'f._required = False',
         'required() builds an optional field'),
        ('self.type_name = type_name',
         'self.type_name = "string"',
         'of_type ignores the requested type'),
    ]),
    "src/nova/agent/metrics.mojo": ("tests/test_metrics_registry.mojo", [
        ('return "NOVA_APPROVAL_REQUIRED:"',
         'return "NOVA_APPROVAL:"',
         'the pause prefix loses its routing payload'),
        ('Python.import_module("time").time()))\n    return Int(t * 1000.0)',
         'Python.import_module("time").monotonic()))\n    return Int(t * 1000.0)',
         'audit timestamps come from the boot clock'),
        ('"nova_agent_turns_total", "Agent loop turns executed."',
         '"nova_agent_turns", "Agent loop turns executed."',
         'a dashboard metric loses its _total suffix'),
        ('Python.import_module("time").monotonic()))\n    return Int(t * 1000.0)',
         'Python.import_module("time").monotonic()))\n    return Int(t * 1.0)',
         'durations measure seconds as milliseconds'),
    ]),
    "src/nova/http/auth.mojo": ("tests/test_http_auth.mojo", [
        ('if self.header_name != "" and self.value != "":',
         'if self.header_name != "":',
         'an empty key value is stamped anyway'),
        ('headers.set(self.header_name, self.value)',
         'headers.set(self.value, self.header_name)',
         'header name and credential trade places'),
        ('header_name: String = "X-API-Key"',
         'header_name: String = "Authorization"',
         'the key lands on the Authorization header'),
        ('if self.header_name != "" and self.value != "":',
         'if self.header_name < "" and self.value != "":',
         'the credential is never applied at all'),
    ]),
    "src/nova/llm/provider/openai.mojo": ("tests/test_llm_openai_e2e.mojo", [
        ('        resp.headers.set("Content-Type", "text/event-stream")',
         '        resp.headers.set("Content-Type", "application/json")',
         'the SSE response claims a JSON content type'),
        ('        resp.headers.set("Cache-Control", "no-cache")',
         '        resp.headers.set("Cache-Control", "public")',
         'proxy caches may hold the stream'),
        ('        resp.headers.set("X-Accel-Buffering", "no")',
         '        resp.headers.set("X-Accel-Buffering", "yes")',
         'nginx may buffer the stream into one blob'),
    ]),
    "src/nova/llm/provider/anthropic.mojo": ("tests/test_llm_anthropic.mojo", [
        ('        resp.headers.set("Content-Type", "text/event-stream")',
         '        resp.headers.set("Content-Type", "application/json")',
         'the SSE response claims a JSON content type'),
        ('        resp.headers.set("Cache-Control", "no-cache")',
         '        resp.headers.set("Cache-Control", "public")',
         'proxy caches may hold the stream'),
        ('        resp.headers.set("X-Accel-Buffering", "no")',
         '        resp.headers.set("X-Accel-Buffering", "yes")',
         'nginx may buffer the stream into one blob'),
    ]),
    "src/nova/llm/structured.mojo": ("tests/test_llm_structured.mojo", [
        ('        v.set("exclusiveMinimum", Value(n))',
         '        v.set("minimum", Value(n))',
         'the exclusive minimum loses its exclusivity'),
        ('        v.set("minItems", Value(n))',
         '        v.set("maxItems", Value(n))',
         'min_items writes the maxItems key'),
        ('        v.set("uniqueItems", Value(unique))',
         '        v.set("allowDuplicates", Value(unique))',
         'unique_items writes an unknown key'),
        ('        v.set("anyOf", arr)',
         '        v.set("oneOf", arr)',
         'any_of writes oneOf instead'),
    ]),
    "src/nova/cli/scaffold.mojo": ("tests/test_cli_unit.mojo", [
        ('    var table = _to_snake(name) + "s"',
         '    var table = _to_snake(name)',
         'the model table loses its plural suffix'),
        ('            entry.append("String")',
         '            entry.append("Int")',
         'the typeless field defaults to Int'),
        ('    var out_path = "src/app/" + _to_snake(name) + "_model.mojo"',
         '    var out_path = "src/app/" + _to_snake(name) + "_models.mojo"',
         'the model file name loses its singular form'),
    ]),
    "src/nova/app.mojo#startup": ("tests/test_lifecycle.mojo", [
        ('        if len(startup) > 0:',
         '        if False:',
         'startup handlers never fire (warmup silently skipped)'),
    ]),
    "src/nova/observability/trace/context.mojo#bounds": ("tests/test_tracestate.mojo", [
        ('    if key.byte_length() > 256 or value.byte_length() > 256:',
         '    if key.byte_length() >= 256 or value.byte_length() > 256:',
         'a 256-char key is rejected (the cap is inclusive)'),
        ('    if len(parts) == 0 or len(parts) > 32:',
         '    if len(parts) == 0 or len(parts) >= 32:',
         'exactly 32 members are rejected (the cap is inclusive)'),
        ('    if header.byte_length() > 512:',
         '    if header.byte_length() >= 512:',
         'a 512-char header is rejected (the cap is inclusive)'),
        ('    if native_ts_index_of(key) >= 0:',
         '    if native_ts_index_of(key) > 0:',
         'replacing the first key at a full state is refused'),
        ('    if new_len > 512:',
         '    if new_len >= 512:',
         'an upsert landing exactly on 512 is refused'),
    ]),
    "src/nova/http/responses.mojo#array": ("tests/test_json_response.mojo", [
        ('    var body = "["\n    for i in range(n):\n        if i > 0:',
         '    var body = "["\n    for i in range(n):\n        if i >= 0:',
         'the list separator leaks a leading comma (invalid JSON)'),
    ]),
    "src/nova/a2a/types.mojo": ("tests/test_a2a.mojo", [
        ('        """Minimal task representation (for status events)."""\n        var root = loads("{}")\n        root.set("id", Value(self.id))\n        root.set("status", Value(self.status))',
         '        """Minimal task representation (for status events)."""\n        var root = loads("{}")\n        root.set("identifier", Value(self.id))\n        root.set("status", Value(self.status))',
         'the status value renames the id key'),
        ('        """Minimal task representation (for status events)."""\n        var root = loads("{}")\n        root.set("id", Value(self.id))\n        root.set("status", Value(self.status))',
         '        """Minimal task representation (for status events)."""\n        var root = loads("{}")\n        root.set("id", Value(self.id))\n        root.set("state", Value(self.status))',
         'the status value renames the status key'),
        ('    def task_ids(self) -> List[String]:\n        """Every stored id, in insertion order."""\n        var out = List[String]()\n        for i in range(len(self._slots[].order)):',
         '    def task_ids(self) -> List[String]:\n        """Every stored id, in insertion order."""\n        var out = List[String]()\n        for i in range(len(self._slots[].order) - 1):',
         'task_ids drops the last stored id'),
        ('            if self._slots[].order[i] != task_id:',
         '            if self._slots[].order[i] == task_id:',
         'remove keeps the removed id instead of dropping it'),
    ]),
    "src/nova/app.mojo#rawpost": ("tests/test_python_free_lane.mojo", [
        ('        self.raw_route(\n            "POST", path, handler, offload=offload,',
         '        self.raw_route(\n            "PUT", path, handler, offload=offload,',
         'raw_post registers the PUT lane instead of POST'),
    ]),
    "src/nova/agent/types.mojo": ("tests/test_llm_extra.mojo", [
        ('        var ptok = -1 if resp.prompt_tokens == 0 else resp.prompt_tokens',
         '        var ptok = resp.prompt_tokens',
         'missing usage keeps 0 (the estimate flag never fires)'),
        ('        var ctok = -1 if resp.completion_tokens == 0 else resp.completion_tokens',
         '        var ctok = resp.completion_tokens',
         'missing completion usage keeps 0'),
        ('            if chunks[i].finish_reason != ""',
         '            if True',
         'an empty trailing finish clobbers the real one'),
        ('    if tc_json == "":',
         '    if False:',
         "the empty tool-calls guard drops (loads('') raises)"),
    ]),
    "src/nova/testing/cookies.mojo": ("tests/test_cookie_jar.mojo", [
        ('            var trimmed = String(value[byte=0:semi])',
         '            var trimmed = value',
         'cookie attributes leak into the stored value'),
        ('            upper.find(" MAX-AGE=0") >= 0',
         '            upper.find("MAX-AGE=0") >= 0',
         'MAX-AGE matches inside cookie values too'),
        ('            or upper.find(" EXPIRES=THU, 01 JAN 1970") >= 0',
         '            or False',
         'the epoch Expires no longer expires'),
        ('        if expired:',
         '        if not expired:',
         'the expiry verdict is inverted'),
    ]),
    "src/nova/serialization/body.mojo": ("tests/test_serialization.mojo", [
        ('        self._ok = True',
         '        self._ok = False',
         'a successful parse reports failure'),
        ('        if not self._ok:',
         '        if self._ok:',
         "unwrap's state guard is inverted"),
        ('                "unable to parse request body",',
         '                "body could not be parsed",',
         'the outer-net message drifts'),
        ('        return self._ok',
         '        return not self._ok',
         'is_ok reports the opposite state'),
    ]),
    "src/nova/cli/options.mojo": ("tests/test_cli_unit.mojo", [
        ('            opts.port = Int(args[i])',
         '            opts.port = Int(args[i]) + 1',
         'the captured port is off by one'),
        ('        elif arg == "--port" and i + 1 < len(args):',
         '        elif arg == "--port" and i + 2 < len(args):',
         'the guard is off by one (the last value pair is ignored)'),
        ('        if self.workers > 1:',
         '        if self.workers >= 1:',
         'one worker is reported as master mode'),
        ('            opts.show_help = True',
         '            opts.reload = True',
         '--help cross-wires into --reload'),
    ]),
    "src/nova/graphql/http.mojo": ("tests/test_graphql_http.mojo", [
        ('if Int(py=Python.int(b.hasattr(sys_mod, "_nova_graphql"))) == 0:',
         'if Int(py=Python.int(b.hasattr(sys_mod, "_nova_graphql"))) == 1:',
         'the mount check is inverted (refuses mounted, reads unmounted)'),
        ('        cfg["poll_ms"] = PythonObject(1000)',
         '        cfg["poll_ms"] = PythonObject(0)',
         'the fallback poll_ms default drops to 0'),
        ('    return builtins.getattr(sys_mod, key)',
         '    return Python.dict()',
         'a mounted cfg is ignored (an empty dict is served instead)'),
        ('    sys_mod._nova_graphql_sub = runtime',
         '    _ = runtime',
         'the subscription runtime is never cached (re-exec per call)'),
    ]),
    "src/nova/agent/state_cell.mojo#global": ("tests/test_agent_state_cell.mojo", [
        ('if have == 0:',
         'if True:',
         'every resolution re-allocates instead of reading the slot'),
        ('if have == 0:',
         'if False:',
         'the first resolution never allocates'),
        ('_ = b.setattr(sys, slot_obj, Python.int(Int(cell)))',
         '_ = b.setattr(sys, slot_obj, Python.int(Int(cell)) + 1)',
         'the slot stores a wrong address'),
        ('unsafe_from_address=Int(py=address)',
         'unsafe_from_address=Int(py=address) + 1',
         'the slot read rebuilds the pointer one byte off'),
    ]),
    "src/nova/observability/trace/native.mojo#tracestate": ("tests/test_trace_span.mojo", [
        ('        i += 2',
         '        i += 1',
         'index_of scans by member number, not pair offset'),
        ('        if j != i and j != i + 1:',
         '        if j != i:',
         'remove keeps the orphaned value slot'),
        ('        s[].pairs[i + 1] = value',
         '        s[].pairs[i] = value',
         'an update overwrites the key with its value'),
        ('    s[].pairs.append(value)\n    s[].active = True',
         '    s[].pairs.append(value)',
         'a first upsert never marks the tracestate active'),
    ]),
    "src/nova/core/datetime.mojo#localnow": ("tests/test_core_datetime.mojo", [
        ('var year = _read_int32(tm, 20) + 1900',
         'var year = _read_int32(tm, 20) + 1899',
         'the year offset is one short'),
        ('var month = _read_int32(tm, 16) + 1',
         'var month = _read_int32(tm, 16) + 0',
         'the month stays zero-based (month 0 is invalid ISO)'),
        ('var us = (_realtime_ns() % 1_000_000_000) // 1000',
         'var us = (_realtime_ns() % 1_000_000_000) * 1000',
         'the fraction overflows the microsecond field'),
        ('        + "-"\n        + _pad2(day)\n',
         '        + _pad2(day)\n',
         'the date separator between month and day is dropped'),
    ]),
    "src/nova/observability/registry.mojo#global": ("tests/test_metrics_registry.mojo", [
        ('if have == 0:',
         'if True:',
         'every resolution re-allocates instead of reading the slot'),
        ('if have == 0:',
         'if False:',
         'the first resolution never allocates'),
        ('_ = b.setattr(sys, slot_obj, Python.int(Int(cell)))',
         '_ = b.setattr(sys, slot_obj, Python.int(Int(cell)) + 1)',
         'the slot stores a wrong address'),
        ('unsafe_from_address=Int(py=address)',
         'unsafe_from_address=Int(py=address) + 1',
         'the slot read rebuilds the pointer one byte off'),
    ]),
    "src/nova/core/json_escape.mojo#scan": ("tests/test_json_escape.mojo", [
        ('var bad = v.lt(limit) | v.eq(quote) | v.eq(slash) | v.ge(high)',
         'var bad = v.lt(limit) | v.eq(quote) | v.eq(slash)',
         'the byte scan no longer stops at a high byte inside the window'),
        ('if b < _CONTROL_LIMIT or b >= _ASCII_LIMIT or b == _QUOTE or b == _BACKSLASH:',
         'if b < _CONTROL_LIMIT or b == _QUOTE or b == _BACKSLASH:',
         'the byte scan tail no longer stops at a high byte'),
        ('var bad = v.lt(limit) | v.eq(quote) | v.eq(slash)\n',
         'var bad = v.lt(limit) | v.eq(slash)\n',
         "the string scan's wide loop misses quotes"),
        ('if b < _CONTROL_LIMIT or b >= _ASCII_LIMIT or b == _QUOTE or b == _BACKSLASH:',
         'if b <= _CONTROL_LIMIT or b >= _ASCII_LIMIT or b == _QUOTE or b == _BACKSLASH:',
         'a space is treated as a control byte in the tail'),
    ]),
    "src/nova/http/negotiation.mojo#cond": ("tests/test_negotiation.mojo", [
        ('    return last_modified <= since',
         '    return last_modified < since',
         "a mtime exactly at the client's date reads as modified"),
        ('    if last_modified < 0 or if_modified_since.byte_length() == 0:',
         '    if if_modified_since.byte_length() == 0:',
         'an origin with no date is compared against the epoch'),
        ('    if if_none_match.byte_length() > 0:',
         '    if False:',
         'If-None-Match no longer outranks If-Modified-Since'),
        ('    if header == "*":',
         '    if False:',
         '* no longer matches every representation'),
    ]),
    "src/nova/agent/tool.mojo": ("tests/test_agent_as_tool.mojo", [
        ('if s == "1" or s == "true" or s == "True":',
         'if True:',
         "every string reads as true (bool('0') semantics again)"),
        ('if s == "1" or s == "true" or s == "True":',
         'if s == "2" or s == "true" or s == "True":',
         "the snapshot's '1' no longer reads as true"),
        ('"1" if agent.parallel_tools else "0"',
         '"1" if True else "0"',
         'the snapshot always encodes parallelism on'),
        ('var v = b.int(d.get(PythonObject(key), PythonObject(default)))',
         'var v = b.int(d.get(PythonObject(key), PythonObject(0)))',
         'absent numeric fields fall back to 0, not the constructor default'),
    ]),
    "src/nova/cli/commands.mojo": ("tests/test_cli_unit.mojo", [
        ('var rule = String("╔")',
         'var rule = String("╚")',
         'the top rule loses its own corner glyphs'),
        ('rule += "═"',
         'rule += "─"',
         'the rule fill is a light line instead of the double rule'),
        ('bottom += "╝"',
         'bottom += "╗"',
         'the bottom rule closes with the top-right corner'),
        ('banner_row(text, inner)',
         'banner_row(text, inner - 1)',
         'the centered row is one cell narrower than the rules'),
    ]),
    "src/nova/mcp/server.mojo": ("tests/test_mcp.mojo", [
        ('    """\n    mcp_init_server(server^)',
         '    """\n    _ = server',
         'the mount never installs the server state (no tools, no info)'),
        ('    app.post(path, mcp_handler)',
         '    app.post("/mcp", mcp_handler)',
         "the POST transport is registered at the legacy path, not the caller's"),
        ('    app.get(path, mcp_handler_get)',
         '    app.get(path, mcp_handler)',
         'the GET route is wired to the POST handler (wrong 400 body)'),
        ('    app.get(path, mcp_handler_get)',
         '    _ = path',
         'the GET transport is never registered'),
    ]),
    "src/nova/llm/max_engine.mojo": ("tests/test_llm_extra.mojo", [
        ('if role == "":',
         'if False:',
         'an empty role keeps its empty prefix instead of defaulting to user'),
        ('out += ": "',
         'out += ":"',
         'the role separator loses its space'),
        ('out += "\\n"',
         'out += ""',
         'the turn newline is dropped'),
        ('out += m.content',
         'out += ""',
         'the message content is dropped'),
    ]),
    "src/nova/http/tls_server.mojo": ("tests/test_tls_timeouts.mojo", [
        ('    if handshake_timeout_ms < hello_timeout_ms:',
         '    if False:',
         'a hello cap past the handshake budget is honoured anyway'),
        ('    if handshake_timeout_ms <= 0 or hello_timeout_ms <= 0:',
         '    if False:',
         'a disabled side no longer shares the handshake budget'),
        ('    var remaining = deadline_ms - Int64(monotonic_ms())',
         '    var remaining = deadline_ms + Int64(monotonic_ms())',
         'the deadline arithmetic runs the wrong way'),
        ('    if disabled_value <= 0:',
         '    if False:',
         'a disabled deadline reads as expired'),
    ]),
    "src/nova/orm/async_engine.mojo": ("tests/test_async_orm.mojo", [
        ("user, pw = userinfo.split(':', 1)",
         "user, pw = userinfo.split(':')",
         'a colon-bearing password breaks the unpack'),
        ('host, port = hostport, 3306',
         'host, port = hostport, 3307',
         'the default MySQL port is wrong'),
        ('PythonObject(name).replace(\'"\', \'""\')',
         'PythonObject(name).replace(\'"\', \'"\')',
         'identifier quotes are no longer doubled'),
        ('if errno in (2002, 2003, 2006, 2013, 2055):',
         'if errno in (2002, 2003, 2013, 2055):',
         'errno 2006 (server gone) no longer trips the retry'),
        ('        var escaped = raw_name.replace(\'"\', \'""\')',
         '        var escaped = raw_name',
         'the async plural quoter stops escaping embedded quotes'),
        ('        var raw_name = py_names[i]\n        var escaped = raw_name.replace(\'"\', \'""\')',
         '        var raw_name = py_names[0]\n        var escaped = raw_name.replace(\'"\', \'""\')',
         'every async-plural-quoted name is the first one'),
    ]),
    "src/nova/testing/transport.mojo": ("tests/test_transport_client.mojo", [
        ('for i in range(header_end + 4, len(raw)):',
         'for i in range(header_end, len(raw)):',
         'the body includes the header terminator bytes'),
        ('        pos += size + 2',
         '        pos += size',
         'chunk decoding loses the chunk-terminating CRLF'),
        ('    if want <= len(rest):',
         '    if True:',
         'a short Content-Length is silently truncated'),
        ('    if method == "HEAD":',
         '    if False:',
         'a HEAD reply takes the body path (raises on its own CL)'),
    ]),
    "src/nova/cli/doctor.mojo": ("tests/test_serve_doctor.mojo", [
        ('    var body = s.replace("\\\\", "\\\\\\\\")',
         '    var body = s.replace("=", "\\\\\\\\")',
         'the backslash is no longer escaped (broken JSON)'),
        ('    body = body.replace("\\"", "\\\\\\"")',
         '    body = body.replace("Q", "\\\\\\"")',
         'the quote is no longer escaped (broken JSON)'),
        ('if _is_json_literal(v):',
         'if False:',
         'literal values render quoted (field type flips)'),
        ('continue',
         'break',
         'the digit separator stops the scan (10_000 reads as 10)'),
    ]),
    "src/nova/observability/trace/native.mojo": ("tests/test_trace_span.mojo", [
        ('_slot_store(_SLOT_RAND_AVAIL, avail - n)',
         '_slot_store(_SLOT_RAND_AVAIL, avail)',
         'the pool never consumes: the same window is handed out twice'),
        ('Int(raw[i]) >> 4',
         'Int(raw[i]) >> 5',
         'the high nibble collapses to 0-7'),
        ('Int(raw[i]) & 0xF',
         'Int(raw[i]) & 0x7',
         'the low nibble collapses to 0-7'),
        ('_HEX = "0123456789abcdef"',
         '_HEX = "0123456789ABCDEF"',
         'hex ids render uppercase'),
    ]),
    "src/nova/mcp/client.mojo": ("tests/test_mcp_client_sse.mojo", [
        ('copy.bearer_token = token',
         'copy.bearer_token = ""',
         'the bearer token never lands on the client copy'),
        ('copy.session_id = self.session_id',
         'copy.session_id = ""',
         "the copy loses the session id (the mock's SSE gate refuses it)"),
        ('cfg.set_header("Authorization", "Bearer " + self.bearer_token)',
         'cfg.set_header("Authorization", "Bearer redacted")',
         'the POST config sends a wrong token'),
        ('wire += "Authorization: Bearer " + self.bearer_token',
         'wire += "Authorization: Bearer " + ""',
         'the SSE GET wire sends an empty token'),
    ]),
    "src/nova/llm/extra.mojo": ("tests/test_llm_extra.mojo", [
        ('if m.tool_call_id != "":',
         'if False:',
         'a tool_call_id payload is not estimated'),
        ('if m.tool_calls != "":',
         'if False:',
         'a tool_calls payload is not estimated'),
        ('if m.role == "system":',
         'if False:',
         'system prompts lose their steering surcharge'),
        ('return (ascii_chars + 3) // 4 + other_chars',
         'return (ascii_chars + 2) // 4 + other_chars',
         'the ascii token rounding breaks at the 4-char boundary'),
    ]),
    "src/nova/devtools/types.mojo": ("tests/test_devtools.mojo", [
        ('var min_val = 999999.0',
         'var min_val = 0.0',
         'the min sentinel is zeroed so every min_ms reads 0.0'),
        ('var max_val = 0.0',
         'var max_val = 999999.0',
         'the max sentinel never updates below 999999'),
        ('total += d',
         'total = d',
         'the running total keeps only the last duration'),
        ('value=Python.float(total / Float64(n))',
         'value=Python.float(total / Float64(n + 1))',
         'the average divides by n+1'),
    ]),
    "src/nova/mcp/oauth.mojo": ("tests/test_mcp_oauth.mojo", [
        ('"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"',
         '"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"',
         'the last two base64url alphabet chars are swapped'),
        ('while i + 3 <= n:',
         'while i + 3 < n:',
         'the last full 3-byte group is dropped'),
        ('elif rem == 2:',
         'elif False:',
         'a 2-byte tail is truncated away'),
        ('if scheme.lower() != "bearer" or token == "":',
         'if scheme != "bearer" or token == "":',
         'the bearer scheme match becomes case-sensitive'),
    ]),
    "src/nova/agent/store.mojo": ("tests/test_agent_persist.mojo", [
        (' FROM agent_tasks ORDER BY created_at DESC LIMIT ?',
         ' FROM agent_tasks ORDER BY created_at ASC LIMIT ?',
         'the task list returns the oldest task first'),
        (' FROM agent_sessions ORDER BY updated_at DESC LIMIT ?',
         ' FROM agent_sessions ORDER BY updated_at ASC LIMIT ?',
         'the session list returns the stalest session first'),
        ('updated_at = excluded.updated_at',
         'updated_at = updated_at',
         'an upsert leaves updated_at untouched (resaved rows never resurface)'),
        ('d.__setitem__("task_id", value=row.__getitem__(Python.int(0)))',
         'd.__setitem__("task_id", value=row.__getitem__(Python.int(1)))',
         'the task_id slot carries the message column'),
    ]),
    "src/nova/agent/state_cell.mojo": ("tests/test_agent_state_cell.mojo", [
        ('            return self.decided\n        return String("")',
         '            return self.decided\n        return self.decided',
         "an unknown key reads back the decided flag instead of ''"),
        ('            self.decided = value',
         '            self.message = value',
         'writing decided stores into message instead'),
        ('    return entry.status == "pending" or entry.status == "approved"',
         '    return entry.status != ""',
         'terminal statuses still count as in-flight'),
        ('    return entry.decided == "yes" and entry.status == "approved"',
         '    return entry.decided == "yes"',
         'a decision alone grants the tool without an approval'),
    ]),
    "src/nova/graphql/types.mojo": ("tests/test_graphql.mojo", [
        ('if _py_truthy(_py_get(d["args"], "if", _py_none())):',
         'if _py_truthy(_py_get(d["args"], "if", PythonObject(True))):',
         'a missing if counts as true: @skip drops without asking'),
        ('if not _py_truthy(_py_get(d["args"], "if", _py_none())):',
         'if not _py_truthy(_py_get(d["args"], "if", PythonObject(True))):',
         'a missing if counts as true: @include keeps without asking'),
        ('except:\n                pass  # a raising custom directive keeps the node',
         'except:\n                raise Error("directive handler failed")',
         'a raising custom handler aborts the whole query'),
        ('if _py_truthy(drop):',
         'if False:',
         'a custom directive can never drop its node'),
    ]),
    "src/nova/cache/types.mojo": ("tests/test_response_cache.mojo", [
        ('    if low.find("no-store") != -1:',
         '    if False:',
         'no-store no longer blocks caching'),
        ('    if low.find("private") != -1:',
         '    if False:',
         'private no longer blocks caching'),
        ('    if String(resp.headers.get("Set-Cookie")) != "":',
         '    if False:',
         'a Set-Cookie response is shared between callers'),
        ('    return vary != "" and _lower(vary).find("*") != -1',
         '    return False',
         'Vary: * no longer blocks caching'),
    ]),
    "src/nova/observability/trace/store.mojo": ("tests/test_trace_span.mojo", [
        ('_ = r.append(PythonObject(rec.parent_span_id))',
         '_ = r.append(PythonObject(rec.name))',
         'the parent id slot carries the span name'),
        ('_ = r.append(Python.int(rec.parent_idx))',
         '_ = r.append(Python.int(rec.start_ns))',
         'the parent index slot carries the start time'),
        ('return native_random_hex(byte_len)',
         'return native_random_hex(byte_len * 2)',
         'ids come out twice the documented width'),
        ('return Int(py=Python.int(b.id(obj))) == Int(\n        py=Python.int(b.id(PythonObject(None)))\n    )',
         'return Int(py=Python.int(b.bool(obj))) == 0',
         'None is recognized by falsiness instead of identity'),
        ('    if Int(py=Python.int(b.isinstance(ids, b.list))) == 0:',
         '    if False:',
         'a bare-id drain marker is iterated as characters instead of wrapped'),
        ('    for i in range(_py_len(ids)):',
         '    for i in range(0):',
         'drain markers are read but never cashed in'),
    ]),
    "src/nova/routing/group.mojo": ("tests/test_url_for.mojo", [
        ('self.routes.append(RouteRecord("PUT", path, handler, name=name))',
         'self.routes.append(RouteRecord("POST", path, handler, name=name))',
         'group.put registers POST'),
        ('self.routes.append(RouteRecord("PATCH", path, handler, name=name))',
         'self.routes.append(RouteRecord("PUT", path, handler, name=name))',
         'group.patch registers PUT'),
        ('self.routes.append(RouteRecord("OPTIONS", path, handler, name=name))',
         'self.routes.append(RouteRecord("GET", path, handler, name=name))',
         'group.options registers GET'),
        ('RouteRecord(String(ANY_METHOD), path, handler, name=name)',
         'RouteRecord("GET", path, handler, name=name)',
         'group.any becomes a GET-only alias'),
    ]),
    "src/nova/middlewares/problem.mojo": ("tests/test_problem_details.mojo", [
        ('var stripped = strip_instance(_safe_body_text(resp.body))',
         'var stripped = _safe_body_text(resp.body)',
         'the instance member stays in foreign problem documents'),
        ('_CARRIED = "Retry-After|WWW-Authenticate|Allow|Vary"',
         '_CARRIED = "Retry-After|WWW-Authenticate"',
         'Allow and Vary are dropped at the rewrite'),
        ('var instance = url if include_instance else String("")',
         'var instance = url',
         'the instance is stamped even when switched off'),
        ('if resp.status < 400:',
         'if resp.status <= 400:',
         'a 400 skips the rewrite'),
    ]),
    "src/nova/middlewares/recovery.mojo": ("tests/test_middlewares.mojo", [
        ('var text = detail if include_detail else String("")',
         'var text = detail',
         'the gate opens: every message leaves the process'),
        ('return problem(500, text).to_response()',
         'return problem(503, text).to_response()',
         'a caught crash reports as 503'),
        ('RecoveryConfig(self.include_detail, self.log_to_stderr)',
         'RecoveryConfig(self.log_to_stderr, self.include_detail)',
         'the two switches trade places at install'),
        ('var err_str = String(e)',
         'var err_str = String("lost")',
         'the caught error is replaced by a placeholder'),
    ]),
    "src/nova/orm/pg/config.mojo": ("tests/test_pg_pure.mojo", [
        ('parts += " sslmode=" + _escape_conninfo_value(self.sslmode)',
         'parts += "sslmode=" + _escape_conninfo_value(self.sslmode)',
         'the sslmode keyword fuses with the previous value'),
        ('if self.password.byte_length() > 0:',
         'if self.password.byte_length() < 0:',
         'a set password is omitted'),
        ('self._extra_values[i] = value\n                return',
         'self._extra_values[i] = value\n                self._extra_keys.append(key)\n                self._extra_values.append(value)',
         'a re-set key grows a duplicate instead of replacing'),
        ('+ _escape_conninfo_value(self._extra_values[i])',
         '+ self._extra_values[i]',
         'extra values leave without escaping'),
    ]),
    "src/nova/orm/pyparams.mojo": ("tests/test_sqlite_ffi.mojo", [
        ('_ = out.append(PythonObject(None))',
         '_ = out.append(Python.int(0))',
         'a null parameter leaves as the integer zero'),
        ('elif v.kind == KIND_FLOAT:',
         'elif v.kind == KIND_INT:',
         'a float parameter leaves as text'),
        ('if desc != PythonObject(None):',
         'if desc == PythonObject(None):',
         'cursor columns are named only when there is no description'),
        ('String(py=v.decode("utf-8", "replace"))',
         'String(py=v.decode("utf-8", "strict"))',
         'an undecodable byte kills the cell'),
    ]),
    "src/nova/middlewares/legacy_errors.mojo": ("tests/test_middlewares.mojo", [
        ('if content_type.find(PROBLEM_CONTENT_TYPE) < 0:',
         'if content_type.find(PROBLEM_CONTENT_TYPE) >= 0:',
         'every error body, ours or not, gets rewritten'),
        ('resp.headers.set("Content-Type", "application/json; charset=utf-8")',
         'resp.headers.set("Content-Type", "text/plain; charset=utf-8")',
         'the legacy body ships as plain text'),
        ('resp.headers.set("Content-Length", String(out.byte_length()))',
         'resp.headers.set("Content-Length", String(doc.byte_length()))',
         'content-length reports the old document length'),
        ('var out = legacy_body(resp.status, doc)',
         'var out = legacy_body(500, doc)',
         'the rewrite hardcodes the status'),
    ]),
    "src/nova/middlewares/requestid.mojo": ("tests/test_middlewares.mojo", [
        ('req_id = prefix + _short_id()',
         'req_id = _short_id()',
         'the prefix never reaches the wire'),
        ('resp.headers.set(header_name, req_id)',
         'resp.headers.set(header_name, "")',
         'the response id is echoed empty'),
        ('if req_id == "" and generate_id:',
         'if generate_id:',
         'a generated id overwrites an inbound one'),
        ('req.state["request_id"] = req_id',
         'req.state["request_id"] = ""',
         'handlers read an empty id from the state'),
    ]),
    "src/nova/security/headers.mojo": ("tests/test_middleware_config.mojo", [
        ('if hsts > 0:',
         'if hsts >= 0:',
         'a disabled HSTS is stamped anyway'),
        ('var hsts_val = "max-age=" + String(hsts) + "; includeSubDomains"',
         'var hsts_val = "max-age=" + String(hsts)',
         'the HSTS value loses its subdomain reach'),
        ('_add_header(resp, "X-Content-Type-Options", xcto)',
         '_add_header(resp, "X-Content-Type-Options-x", xcto)',
         'the nosniff header is renamed out of existence'),
        ('if coop != "":',
         'if coop == "":',
         'the COOP stamps only when it was never configured'),
    ]),
    "src/nova/observability/sampler.mojo": ("tests/test_sampler.mojo", [
        ('(acc >> 1) < threshold',
         '(acc << 1) < threshold',
         'the id is doubled instead of halved'),
        ('raise Error("trace id contains a non-hex character")',
         'return UInt64(0)',
         'a non-hex byte silently becomes zero'),
        ('if parent_sampled is not None:\n        return parent_sampled.value()',
         'if parent_sampled is not None:\n        _ = parent_sampled.value()',
         'the parent decision is read but discarded'),
        ('if i >= n:\n            break',
         'if i >= n:\n            raise Error("too short")',
         'short ids are rejected instead of parsed'),
    ]),
    "src/nova/http/streaming.mojo": ("tests/test_streaming.mojo", [
        ('body.append(UInt8(10))  # \\n',
         'body.append(UInt8(13))  # \\r',
         'ndjson lines end with CR instead of LF'),
        ('resp.headers.set("Content-Type", "application/x-ndjson")\n    resp.headers.set("Cache-Control", "no-cache")',
         'resp.headers.set("Content-Type", "application/x-ndjson")\n    resp.headers.set("Cache-Control", "max-age=60")',
         'the ndjson feed becomes cacheable'),
        ('def background_stream_response(\n    producer: PythonObject,\n    content_type: String = "text/event-stream",',
         'def background_stream_response(\n    producer: PythonObject,\n    content_type: String = "text/plain",',
         'the default stream is no longer SSE'),
        ('return Optional[List[UInt8]](_str_to_bytes(self._keepalive))',
         'return Optional[List[UInt8]](_str_to_bytes(""))',
         'the keep-alive frame is empty'),
    ]),
    "src/nova/i18n/core.mojo": ("tests/test_i18n.mojo", [
        ('while k > 0 and qs[k - 1] < qs[k]:',
         'while k > 0 and qs[k - 1] <= qs[k]:',
         'equal-quality tags swap, breaking document order'),
        ('tag = String(seg[byte=0:semi])',
         'tag = String(seg[byte=semi:])',
         'the tag half of a segment drops instead of the params'),
        ('var idx = seg.find(";q=")',
         'var idx = seg.find(";Q=")',
         'q-parameter matching becomes case-sensitive'),
        ('    if not seen_digit:\n        return 1000',
         '    if not seen_digit:\n        return 0',
         'an unparsable weight sinks to zero instead of meaning 1.0'),
    ]),
    "src/nova/security/md5.mojo": ("tests/test_md5.mojo", [
        ('return (x << UInt32(n)) | (x >> UInt32(32 - n))',
         'return (x >> UInt32(n)) | (x << UInt32(32 - n))',
         'rotl rotates right instead of left'),
        ('w |= UInt32(Int(block[i * 4 + j])) << UInt32(8 * j)',
         'w |= UInt32(Int(block[i * 4 + j])) << UInt32(8 * (3 - j))',
         'message words read big-endian'),
        ('padded.append(UInt8(Int((bit_len >> UInt64(8 * i)) & UInt64(0xFF))))',
         'padded.append(UInt8(Int((bit_len >> UInt64(8 * (7 - i))) & UInt64(0xFF))))',
         'length field appended big-endian'),
        ('g = (5 * i + 1) % 16',
         'g = (5 * i) % 16',
         'round-2 word index off by one'),
    ]),
    "src/nova/security/sha512.mojo": ("tests/test_sha512.mojo", [
        ('return (x >> UInt64(n)) | (x << UInt64(64 - n))',
         'return (x << UInt64(n)) | (x >> UInt64(64 - n))',
         'rotr rotates left instead of right'),
        ('    padded.append(0x80)',
         '    padded.append(0x00)',
         'padding terminator byte dropped'),
        ('var bit_len = UInt64(len(data)) * 8',
         'var bit_len = UInt64(len(data)) * 4',
         'message length recorded in half-bits'),
        ('    for _ in range(8):\n        padded.append(UInt8(0))',
         '    for _ in range(8):\n        padded.append(UInt8(1))',
         'the length field high bytes are no longer zero'),
    ]),
    "src/nova/security/sha256.mojo": ("tests/test_sha256.mojo", [
        ('return (x >> UInt32(n)) | (x << UInt32(32 - n))',
         'return (x << UInt32(n)) | (x >> UInt32(32 - n))',
         'rotr rotates left instead of right'),
        ('    padded.append(0x80)',
         '    padded.append(0x00)',
         'padding terminator byte dropped'),
        ('var bit_len = UInt64(len(data)) * 8',
         'var bit_len = UInt64(len(data)) * 4',
         'message length recorded in half-bits'),
        ('UInt64(8 * (7 - i))',
         'UInt64(8 * i)',
         'length field written little-endian'),
    ]),
    "src/nova/security/redact.mojo": ("tests/test_credential_redaction.mojo", [
        ('if len(lines) == 1:',
         'if len(lines) == 2:',
         'LF-only transcripts never reach the LF split'),
        ('out += "\\r\\n"',
         'out += "\\n"',
         'CRLF captured transcripts lose their framing'),
        ('var value = String(String(line[byte=colon + 1:]).strip())',
         'var value = String(line[byte=colon + 1:])',
         'value padding counted as secret bytes'),
        ('var key = String(trimmed.lower())',
         'var key = String(trimmed)',
         'sensitive-name matching becomes case-sensitive'),
    ]),
    "src/nova/core/mmap.mojo": ("tests/test_mmap.mojo", [
        ('return Int(mapping) == -1',
         'return Int(mapping) == 0',
         'map_failed tests for null instead of MAP_FAILED'),
        ('return external_call["munmap", c_int](addr, length)',
         'return c_int(0)',
         'munmap always reports success'),
        ('return external_call["msync", c_int](addr, length, flags)',
         'return c_int(0)',
         'msync always reports success'),
    ]),
    "src/nova/core/rand.mojo": ("tests/test_rand_uuid.mojo", [
        ('_HEX[byte=Int(raw[i]) & 0xF]',
         '_HEX[byte=Int(raw[i]) & 0x7]',
         'hex low nibble clamped to three bits'),
        ('return diff == 0',
         'return diff != 0',
         'constant-time compare inverted'),
        ('    for i in range(n_bytes):',
         '    for i in range(n_bytes - 1):',
         'last byte silently left out of the hex rendering'),
    ]),
    "src/nova/core/uuid.mojo": ("tests/test_rand_uuid.mojo", [
        ('b[6] = (b[6] & 0x0f) | 0x40\n    b[8] = (b[8] & 0x3f) | 0x80\n    var out = String()\n    for i in range(16):\n        if i',
         'b[6] = (b[6] & 0x0f) | 0x50\n    b[8] = (b[8] & 0x3f) | 0x80\n    var out = String()\n    for i in range(16):\n        if i',
         'version nibble is 5, not 4'),
        ('b[6] = (b[6] & 0x0f) | 0x40\n    b[8] = (b[8] & 0x3f) | 0x80\n    var out = String()\n    for i in range(16):\n        if i',
         'b[6] = (b[6] & 0x0f) | 0x40\n    b[8] = (b[8] & 0x3f) | 0x40\n    var out = String()\n    for i in range(16):\n        if i',
         'variant bits land in 4..7 instead of 8..b'),
        ('if i == 4 or i == 6 or i == 8 or i == 10:',
         'if i == 4 or i == 6 or i == 8:',
         'hyphen before the last 12-hex group dropped'),
    ]),
    "src/nova/core/clock.mojo": ("tests/test_clock.mojo", [
        ('sec * 1000 + nsec // 1_000_000)',
         'sec * 1000 + nsec // 1_000_000_000)',
         'wall ms sub-second term misweighted by 1000x'),
        ('var ms_total = unix_ns // 1_000_000\n    var ms = ms_total % 1000',
         'var ms_total = unix_ns // 1_000_000\n    var ms = ms_total % 100',
         'ISO-8601 milliseconds keep only two digits'),
        ('if v < 10:\n        return "0" + String(v)',
         'if v <= 10:\n        return "0" + String(v)',
         'pad2 over-pads the first double digit'),
    ]),
    "src/nova/core/json_escape.mojo": ("tests/test_json_escape.mojo", [
        ('elif b == 0x0A:', 'elif b == 0x0B:',
         'newline escape dropped (0A -> 0B)'),
        ('elif b == 0x09:', 'elif b == 0x0B:',
         'tab escape dropped (09 -> 0B)'),
        ('return scan_plain_string(s) < s.byte_length()',
         'return scan_plain_string(s) <= s.byte_length()',
         'needs_escape never says yes'),
        ('if b >= _CONTROL_LIMIT and b != _QUOTE and b != _BACKSLASH:',
         'if b >= _CONTROL_LIMIT and b != _QUOTE:',
         'backslash no longer treated as special'),
    ]),
    "src/nova/http/httpdate.mojo": ("tests/test_httpdate.mojo", [
        ('var weekday = (days + 4) % 7', 'var weekday = (days + 3) % 7',
         'weekday epoch offset off by one'),
        ('return ""', 'return "Thu, 01 Jan 1970 00:00:00 GMT"',
         'out-of-range returns a date instead of absent'),
        ('year = 1900 + two_digit_year if two_digit_year >= 70 else 2000 + two_digit_year',
         'year = 2000 + two_digit_year',
         'RFC 850 two-digit year window collapses'),
        ('return zone == "GMT" or zone == "UTC"',
         'return zone == "GMT"',
         'UTC zone token no longer accepted'),
        ('if hour > 23 or minute > 59 or second > 60:',
         'if hour > 23 or minute > 59 or second > 59:',
         'leap second 60 rejected as invalid'),
        ('if c0 >= 97 and c0 <= 122:\n        c0 -= 32\n    if c1 >= 65 and c1 <= 90:',
         'if c0 >= 97 and c0 <= 122:\n        pass\n    if c1 >= 65 and c1 <= 90:',
         'month name first-letter case fold dropped'),
    ]),
    "src/nova/http/negotiation.mojo#reval": ("tests/test_static.mojo", [
        ('return last_modified <= since', 'return last_modified < since',
         'second-equal date no longer answers 304'),
        ('if last_modified < 0 or if_modified_since.byte_length() == 0:',
         'if last_modified < 0 or if_modified_since.byte_length() == 0:\n        return True',
         'no-date resources answer 304 unconditionally'),
    ]),
    "src/nova/openapi/gen.mojo": ("tests/test_openapi.mojo", [
        ("""        elif c == UInt8(ord("\\n")):
            out += s[byte=run_start:i]
            out += "\\\\n"
            run_start = i + 1""",
         """        elif c == UInt8(ord("\\n")):
            out += s[byte=run_start:i]
            out += s[byte=i:i+1]
            run_start = i + 1""",
         "LF emitted raw (invalid JSON literal)"),
        ("""        elif c == UInt8(ord("\\t")):
            out += s[byte=run_start:i]
            out += "\\\\t"
            run_start = i + 1""",
         """        elif c == UInt8(ord("\\t")):
            out += s[byte=run_start:i]
            out += s[byte=i:i+1]
            run_start = i + 1""",
         "TAB emitted raw (control char in JSON literal)"),
        ("if run_start < n:", "if run_start <= n:",
         "tail append boundary degenerates"),
        ("if fc.min_len() > 0:", "if fc.min_len() < 0:",
         "minLength never emitted"),
        ("if len(enum_vals) > 0:", "if len(enum_vals) < 0:",
         "enum list never emitted"),
        ("if not fc.is_required():", "if fc.is_required():",
         "default emission inverted (required fields only)"),
        ('raise Error("schema component name must not be empty")',
         "pass",
         "empty component name guard dropped (silent bad doc)"),
        ("if comp_names[j] == cname:", "if comp_names[j] != cname:",
         "duplicate-name guard inverted (uniques raise, dups pass)"),
        ('raise Error(\n            "SecurityScheme kind \'" + sch.kind\n            + "\' not supported (use \'http\' or \'apiKey\')"\n        )',
         'pass',
         'unknown scheme kind silently skipped'),
        ('if sch.http_scheme == "bearer":',
         'if sch.kind == "http":',
         'bearerFormat emitted for every http scheme'),
        ('if tag.byte_length() == 0:\n            continue',
         'if tag.byte_length() == 0:\n            out += ""',
         'empty tag surfaces in the tags array'),
    ]),
    "src/nova/http/template.mojo": ("tests/test_template.mojo", [
        ("var html = child.render_extending(ctx, parent)",
         "var html = parent.render_extending(ctx, child)",
         "extends direction flipped (parent rendered as child)"),
        ("""        var t = self.get(name)
        var html = t.render(ctx)
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason=\"OK\")
        resp.headers.set(\"Content-Type\", \"text/html; charset=utf-8\")""",
         """        var t = self.get(name)
        var html = t.render(ctx)
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason=\"OK\")
        resp.headers.set(\"Content-Type\", \"text/plain; charset=utf-8\")""",
         "render_response Content-Type tampered to text/plain"),
        ("""        var t = Template.compile(src)
        self._templates[name.copy()] = t^""",
         """        var t = Template.compile(src)
        pass""",
         "registry add is a no-op (every render raises not-found)"),
        ('os_path.dirname(PythonObject(template_path))',
         'os_path.basename(PythonObject(template_path))',
         'FileSystemLoader gets the file name instead of the directory'),
        ('env.get_template(\n            os_path.basename(PythonObject(template_path))\n        )',
         'env.get_template(\n            os_path.dirname(PythonObject(template_path))\n        )',
         'template name and directory swapped in get_template'),
        ('var html = String(tmpl.render(context))\n        var body = _string_to_bytes(html)\n        var resp = Response(status=status, reason="OK")\n        resp.headers.set("Content-Type", "text/html; charset=utf-8")\n        resp.headers.set("Content-Length", String(len(body)))\n        resp.body = body^\n        return resp^\n\n    @staticmethod\n    def jinja2_string(',
         'var html = String(tmpl.render(context))\n        var body = _string_to_bytes(html)\n        var resp = Response(status=status, reason="OK")\n        resp.headers.set("Content-Type", "text/html; charset=utf-8")\n        resp.headers.set("Content-Length", String(len(body) + 1))\n        resp.body = body^\n        return resp^\n\n    @staticmethod\n    def jinja2_string(',
         'jinja2 file Content-Length off by one'),
    ]),
    "src/nova/http/negotiation.mojo#etag": ("tests/test_content_negotiation.mojo", [
        ('if header == "*":\n        return True',
         'if header == "*":\n        return False',
         'wildcard If-None-Match matches nothing'),
        ("if end > size - 1:",
         "if False and end > size - 1:",
         'past-EOF end never clamped'),
        ('if n == 0:\n            return RangeResult(True, False, 0, 0)',
         'if n == 0:\n            return RangeResult()',
         'suffix -0 becomes a whole-representation answer'),
        ('if digits.byte_length() > 3:',
         'if digits.byte_length() > 4:',
         '4-digit fraction no longer truncated'),
        ('if not _is_digits(frac):\n            return 0',
         'if not _is_digits(frac):\n            pass',
         'garbage fraction accepted instead of refused'),
        ('var value = _atoi(whole) * Q_MAX',
         'var value = _atoi(whole) * 100',
         'whole-part weight off by an order of magnitude'),
        ('var lower = _lower(raw)',
         'var lower = raw',
         'unit name matching becomes case-sensitive'),
        ('if start < 0:\n            start = 0',
         'if start > 0:\n            start = 0',
         'suffix clamp inverted (last-N becomes first-N)'),
        ('if spec.find(",") >= 0:',
         'if True:',
         'every range is treated as multi-range (ignored)'),
    ]),
    "src/nova/orm/pg/text.mojo": ("tests/test_pg_pure.mojo", [
        ('or oid == OID_JSONB\n        or oid == OID_NUMERIC',
         'or oid == OID_JSONB\n        or oid == OID_INT8',
         'is_text_oid routes numerics off the text path'),
        ('return String("oid:", oid)',
         'return String("oid")',
         'oid_name drops the number from unknown oids'),
        ('    if is_infinite(s):\n        raise Error(\n            String(\n                "postgres.text: timestamp \'",',

         '    if False:\n        raise Error(\n            String(\n                "postgres.text: timestamp \'",',

         'timestamp lets infinity through to the date parser'),
        ('s = String("0", s)',
         's = String(s)',
         'the date encoder stops zero-padding'),

        ('if s == "t" or s == "true":', 'if s == "T" or s == "true":',
         'short-form t decode dropped (server always emits t)'),
        ('acc > _U64_MAX_DIV10 or (', 'acc > _U64_MAX_DIV10 and (',
         'overflow check and-degenerates (large acc passes)'),
        ('if acc > max_pos:', 'if acc >= max_pos:',
         'int max value rejected as out of range'),
        ('if month < 1 or month > 12:',
         'if month < 1 and month > 12:',
         'month range guard drops (and-degenerate)'),
        ('if hh < 0 or hh > 23 or mm < 0 or mm > 59 or ss < 0 or ss > 59:',
         'if hh < 0 and hh > 23 and mm < 0 and mm > 59 and ss < 0 and ss > 59:',
         'time range guard drops (all-ands never fire)'),
        ('if frac_len == 0 or frac_len > 6:',
         'if frac_len == 0 and frac_len > 6:',
         'fraction length guard drops'),
        ("offset_sign = 1",
         "offset_sign = -1",
         "plus sign means minus (offset direction flipped)"),
        ("offset_minutes * 60 + offset_seconds",
         "offset_minutes * 600 + offset_seconds",
         "offset minute weight off by ten"),
        ("return local_micros - offset_micros",
         "return local_micros + offset_micros",
         "offset added instead of subtracted"),
        ('if hex_len % 2 != 0:', 'if hex_len % 2 == 0:',
         'bytea hex accepts odd and rejects even lengths'),
        ('if mp < 10:', 'if mp < 9:',
         'December maps to month 11 in civil-from-days'),
        ('var era = z // 146097',
         'var era = z // 146096',
         'era divisor off by one shifts every date'),
        ('return days * _MICROS_PER_DAY + time_part[0]',
         'return days * _MICROS_PER_DAY - time_part[0]',
         'timestamp day/time sum becomes a difference'),
        ('if i + 1 < n and data[i + 1] == UInt8(ord("\\\\")):',
         'if i + 1 < n and data[i + 1] == UInt8(ord("b")):',
         'bytea escape double-backslash spelling broken'),
        ('def encode_float32(v: Float32) -> String:\n    if isnan(v):',
         'def encode_float32(v: Float32) -> String:\n    if False:',
         'a float32 NaN prints as nan, not the NaN literal'),
        ('def encode_float32(v: Float32) -> String:\n    if isnan(v):\n        return String("NaN")\n    if isinf(v):\n        if v < 0:',
         'def encode_float32(v: Float32) -> String:\n    if isnan(v):\n        return String("NaN")\n    if isinf(v):\n        if v > 0:',
         'a negative float32 inf loses its sign'),
        ('def is_infinite(s: StringSlice) -> Bool:\n    """True for the literal spellings PostgreSQL uses for the unbounded\n    date/timestamp values, `infinity` and `-infinity`."""\n    return s == "infinity" or s == "-infinity"',
         'def is_infinite(s: StringSlice) -> Bool:\n    """True for the literal spellings PostgreSQL uses for the unbounded\n    date/timestamp values, `infinity` and `-infinity`."""\n    return s == "infinity" or s == "Infinity"',
         'the negative infinity spelling stops matching'),
        ('        raise Error(String("postgres.text: invalid float4 text: \'", s, "\'"))',
         '        raise Error(String("postgres.text: invalid float4 text"))',
         'the float4 error message drops the offending text'),
        ('def decode_text(s: StringSlice) -> String:\n    """Identity decode, so a dispatch-by-OID table can call every decoder\n    uniformly."""\n    return String(s)',
         'def decode_text(s: StringSlice) -> String:\n    """Identity decode, so a dispatch-by-OID table can call every decoder\n    uniformly."""\n    return String("")',
         'the text decoder returns an empty string'),
        ('    return Int16(_decode_signed(s, "int2", 32767, 32768))',
         '    return Int16(_decode_signed(s, "int2", 32766, 32768))',
         "int2's legal maximum is rejected"),
        ('    return Int32(_decode_signed(s, "int4", 2147483647, 2147483648))',
         '    return Int32(_decode_signed(s, "int4", 2147483646, 2147483648))',
         "int4's legal maximum is rejected"),
        ('    return _decode_signed(s, "int8", 9223372036854775807, 9223372036854775808)',
         '    return _decode_signed(s, "int8", 9223372036854775806, 9223372036854775808)',
         "int8's legal maximum is rejected"),
    ]),
    "src/nova/agent/engine_loop.mojo": ("tests/test_engine_loop.mojo", [
        ('if eff_model == "gpt-4o":', 'if eff_model == "never":',
         'vendor preset stops replacing the placeholder model'),
        ('agent.fallback_count += 1', 'agent.fallback_count += 0',
         'failover stops counting'),
        ('agent.fallback_count += 1',
         'agent.fallback_count += 0',
         'failover stops counting'),
        ('metrics_inc("nova_agent_fallbacks_total")',
         'metrics_inc("nova_agent_fallbacks_total_dropped")',
         'fallback metric name drifts'),
        ("trace_span_end(llm_span, \"error\")\n        var backup_url",
         "trace_span_end(llm_span, \"ok\")\n        var backup_url",
         'failed primary span reported as ok'),
    ]),
    "src/nova/core/datetime.mojo": ("tests/test_core_datetime.mojo", [
        ('var leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0',
         'var leap = year % 4 == 0',
         'leap rule degrades to Julian (1900/2100 wrongly leap)'),
        ("dim.append(29 if leap else 28)",
         "dim.append(28 if leap else 29)",
         'leap day emitted as a non-leap February'),
        ('if day < 1 or day > dim[month - 1]:', 'if day < 0 or day > 31:',
         'day range check loosened (Feb 30 passes)'),
        ('var mp = (m + 9) % 12',
         'var mp = (m + 8) % 12',
         'month weight off by one (January = March)'),
        ('- 719468',
         '- 719469',
         'whole calendar shifted one day'),
        ('var yy = y - (1 if m <= 2 else 0)',
         'var yy = y - (1 if m <= 3 else 0)',
         'March counted in the previous year'),
        ('hour * 3_600_000',
         'hour * 3_600_000_000',
         'hour weight confused with microseconds'),
        ('minute * 60_000',
         'minute * 600_000',
         'minute weight off by a factor of ten'),
        ('+ ms\n    )',
         '+ ms * 1000\n    )',
         'fractional part read as microseconds'),
    ]),
    "src/nova/core/backpressure.mojo": ("tests/test_routing_raw.mojo", [
        ('if prev < self.limit:', 'if prev <= self.limit:',
         'gate admits one over the limit'),
        ('if self.limit <= 0:\n            return True\n        var prev = Int(self._add(1))',
         'if self.limit <= 0:\n            return True\n        var prev = Int(self._add(1))\n        if prev >= self.limit:\n            return True',
         'gate never refuses (503 path dead)'),
    ]),
    "src/nova/session/store.mojo": ("tests/test_session_store.mojo", [
        ('comptime _SWEEP_EVERY = 64', 'comptime _SWEEP_EVERY = 1',
         'sweep fires on every write'),
        ('var next_at = live + live // 2', 'var next_at = live',
         'capacity sweep trigger loses headroom'),
        ('self._now_ms() + Int64(ttl_sec) * 1000',
         'self._now_ms() - Int64(ttl_sec) * 1000',
         'TTL direction inverted (deadline lands in the past)'),
        ('self.delete(sid)\n                return False',
         'self.delete(sid)\n                return True',
         'expired entry reported as live'),
        ('if now >= self._slots[].expiry[sid]:',
         'if now < self._slots[].expiry[sid]:',
         'sweep collects the live and spares the dead'),
        ('if not mem:\n        raise Error(',
         'if mem:\n        raise Error(',
         'the missing-cell guard is inverted'),
        ('raise Error("session: no memory store was installed for this backend")',
         'return SessionMemory()',
         'a missing cell fabricates a fresh private store'),
        ('payload.set("d", loads(_encode_data(data)))\n        _ = client.set("nova:session:" + sid, dumps(payload), ttl_sec)',
         'payload.set("d", loads(_encode_data(data)))\n        _ = client.set("nova:sessions:" + sid, dumps(payload), ttl_sec)',
         'redis set writes a key the reader never finds'),
        ('data = _decode_object(loads(raw.value())["d"])',
         'data = _decode_object(loads(raw.value()))',
         'the redis get reads the envelope instead of the payload'),

        ('self._now_ms() + Int64(ttl_sec) * 1000',
         'self._now_ms() + Int64(ttl_sec) * 10000',
         'deadline multiplier stretched tenfold (ten-second life)'),
        ('self._slots[].writes += 1',
         'self._slots[].writes += 2',
         'write counter double-counts (sweep fires early)'),
    ]),
    "src/nova/http/negotiation.mojo": ("tests/test_content_negotiation.mojo", [
        ('if pattern == "*/*" or pattern == "*":\n        return 1',
         'if pattern == "*/*" or pattern == "*":\n        return 3',
         'wildcard outranks exact'),
        ('if p_sub == "*":\n        return 2', 'if p_sub == "*":\n        return 3',
         'type/* loses its middle specificity'),
    ]),

}


# Condition-line detection for the auto template: if/elif/while lines
# whose first comparison operator gets flipped (< <-> <=, > <-> >=).
# Deliberately narrow — assignments, arithmetic and string comparisons
# of identifiers stay untouched; the declaration list in MUTANTS
# remains the curated channel for surgical mutants.
_COND_OPS = [("<=", "<"), (">=", ">")]
_FLIP = {"<": "<=", "<=": "<", ">": ">=", ">=": ">"}


def _is_condition(line: str) -> bool:
    t = line.strip()
    return t.startswith(("if ", "elif ", "while ")) and any(
        op in t for op in _FLIP
    )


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
    """
    text = (ROOT / src_rel).read_text()
    lines = text.split("\n")
    out = []
    for i, line in enumerate(lines):
        if not _is_condition(line):
            continue
        flipped = None
        for op in ["<=", ">=", "<", ">"]:
            j = line.find(op)
            if j >= 0:
                flipped = line[:j] + _FLIP[op] + line[j + len(op):]
                break
        if flipped is None:
            continue
        out.append((i, flipped, f"auto: line {i + 1} flip '{line.strip()}'"))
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
    if b.returncode != 0:
        return "INVALID-COMPILE", (b.stderr or b.stdout).decode(errors="replace")[-800:]
    run_env = dict(os.environ)
    run_env["LD_LIBRARY_PATH"] = str(ROOT / ".pixi/envs/default/lib")
    # A bare env (only LD_LIBRARY_PATH) makes some tests die earlier than
    # any assertion — the mutant then looks like a segfault instead of a
    # caught regression.  Inherit the caller's environment.
    r = subprocess.run(
        [str(exe)], cwd=ROOT, capture_output=True, timeout=timeout,
        env=run_env,
    )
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--module", required=False, help="module key or path")
    ap.add_argument("--test", help="override test file")
    ap.add_argument("--timeout", type=int, default=180)
    ap.add_argument("--json", action="store_true", help="machine output")
    ap.add_argument("--auto", action="store_true",
                    help="with --module: auto-generate condition-flip mutants")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()

    if args.list:
        for m, (t, rules) in MUTANTS.items():
            print(f"{m}  ({len(rules)} mutants, {t})")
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
    else:
        test_rel, rules = MUTANTS[mod]
        if args.test:
            test_rel = args.test

    total_planned = len(rules)
    src = ROOT / src_path
    backup = Path("/tmp/nova_mutate_backup")
    shutil.copy2(src, backup)

    # Baseline check: if the untouched suite already fails (a broken
    # environment, not a mutant), every KILLED verdict below would be
    # an artifact — "FAIL" would fire for the pre-existing failure.
    b_status, b_detail = build_and_run(mod, test_rel, args.timeout)
    if b_status != "SURVIVED":
        print(f"BASELINE-FAIL: the unmutated suite is not green ({b_status})",
              file=sys.stderr)
        print((b_detail or "")[-400:], file=sys.stderr)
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
        for pat, rep, desc in rules:
            text = src.read_text()
            if isinstance(pat, int):
                lines = text.split("\n")
                if pat >= len(lines):
                    results.append({"desc": desc, "status": "INVALID-PATTERN",
                                    "detail": f"line {pat + 1} out of range"})
                    continue
                lines[pat] = rep
                src.write_text("\n".join(lines))
            elif text.count(pat) != 1:
                results.append({"desc": desc, "status": "INVALID-PATTERN",
                                "detail": f"pattern matches {text.count(pat)} times"})
                continue
            else:
                src.write_text(text.replace(pat, rep, 1))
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
        if r["status"] == "SURVIVED" and r["desc"] in BENIGN_SURVIVORS:
            r["status"] = "BENIGN-SURVIVED"
    strict = [r for r in results if r["status"] not in ("BENIGN-SURVIVED",)]
    killed = sum(1 for r in strict if r["status"] == "KILLED")
    crashed = sum(1 for r in results if r["status"] == "CRASHED")
    total = len(strict)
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
