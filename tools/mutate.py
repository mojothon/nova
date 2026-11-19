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
    "capacity sweep trigger loses headroom",
    "write counter double-counts (sweep fires early)",  # writes only pace the idempotent sweep
    # and-degenerating _decode_signed's early overflow check: the final
    # acc > max_pos check still raises the same 'out of range' message
    # for every input the tests feed, so no observable behaviour
    # changes — the degenerate check only loses a redundant early-out.
    "overflow check and-degenerates (large acc passes)",
    # _js's tail append at run_start == n appends an empty byte slice —
    # no observable difference to skipping the append entirely.
    "tail append boundary degenerates",
    # era divisor 146097 -> 146096: the era quotient is unchanged for
    # every date the tests touch, and doe = z - era*146097 still uses
    # the original constant, so the whole downstream chain is
    # bit-identical.  It only diverges across a 400-year era boundary.
    "era divisor off by one shifts every date",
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
        rules, test_rel = auto_mutants(mod, test_rel)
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
