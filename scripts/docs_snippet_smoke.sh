#!/usr/bin/env bash
# Nova Docs Snippet Smoke Gate
#
# Compiles the Mojo blocks in the docs that opt in with a leading
# ``# nova-smoke`` comment. See scripts/extract_doc_snippets.py for why
# it is opt-in rather than "compile every block": the blanket approach
# was closed on purpose (docs/examples/README.md, 2026-09-04) because
# tutorial blocks are trimmed teaching fragments. The API pages have no
# snapshot counterpart though — nothing compiles them, so a page can
# drift from the code and stay green. This gate covers that half.
#
# Failure conditions (any one → exit 1):
#   - extracting the marked blocks fails
#   - a marked block does not compile
#   - compiler output contains a deprecation / docstring warning
#     (same semantics as zero_warning_gate.sh)
#
# Usage:
#   scripts/docs_snippet_smoke.sh
#
# Exit codes:
#   0 — every marked block compiles clean
#   1 — something failed
#   2 — no marked blocks found (the gate has nothing to guard; that is a
#       mistake in the docs, not a pass)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

export LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:${LD_LIBRARY_PATH:-}"
export CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default"

OUT_DIR="$(mktemp -d)"
BIN=/tmp/nova_doc_snippet_bin
LOG="$(mktemp)"
trap 'rm -rf "$OUT_DIR" "$BIN" "$LOG"' EXIT

# mojo build is static-linking: importing nova pulls in http3's
# PyGILState_* symbols and the ORM's default driver calls libsqlite3
# directly — same link line as tutorial_smoke.sh.
LINK=(-Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3)

echo "--- Extracting # nova-smoke blocks from docs/*.md ---"
if ! python3 "$SCRIPT_DIR/extract_doc_snippets.py" "$OUT_DIR" >"$OUT_DIR/.list" 2>"$LOG"; then
    echo "FAIL: extraction failed"
    cat "$LOG"
    exit 1
fi
grep -c . "$OUT_DIR/.list" >/dev/null 2>&1 || true
COUNT=$(grep -c '\.mojo$' "$OUT_DIR/.list" || true)
echo "  found $COUNT marked block(s)"
if [ "$COUNT" -eq 0 ]; then
    echo "FAIL: no '# nova-smoke' blocks anywhere — the gate has nothing to guard"
    exit 2
fi

FAILED=0
while IFS= read -r f; do
    name="$(basename "$f")"
    if ! pixi run mojo build -I "$PROJECT_ROOT/src" "$f" -o "$BIN" "${LINK[@]}" >>"$LOG" 2>&1; then
        echo "  [FAIL] $name"
        grep -E "error:" "$LOG" | head -8
        FAILED=$((FAILED + 1))
        : >"$LOG"
        continue
    fi
    # 例外:flare 源码树(env 内源码遮蔽 mojoc 的验证期)自身警告不计 ——
    # 0.4.2 正式发包后不存在这些输出。
    if grep -iE "deprecat|doc string summary" "$LOG" | grep -av "lib/mojo/flare/" >/dev/null; then
        echo "  [FAIL] $name — deprecation / docstring warning"
        grep -iE "deprecat|doc string summary" "$LOG" | grep -av "lib/mojo/flare/" | head -5
        FAILED=$((FAILED + 1))
        : >"$LOG"
        continue
    fi
    echo "  [PASS] $name"
    : >"$LOG"
done < <(grep '\.mojo$' "$OUT_DIR/.list")

if [ "$FAILED" -ne 0 ]; then
    echo "FAIL: $FAILED of $COUNT marked doc block(s) did not compile"
    exit 1
fi
echo "PASS: $COUNT marked doc block(s) compile zero-warning"
