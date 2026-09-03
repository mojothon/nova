#!/usr/bin/env bash
# Nova Tutorial Chapter Smoke Gate
#
# 编译 docs/examples/todo-tutorial 的逐章快照(ch1–ch5)与终点态(src),
# 并运行终点态第 6 章的 TestClient 冒烟测试。教程是用户第一接触面,
# 正文与 docs/examples/todo-tutorial 逐字对应——任何破坏性 API 变更
# 若未同步更新教程,此门禁即在 CI 拦截(见 docs/release.md 教程复核)。
#
# 失败条件(任一如真即 exit 1):
#   - 任一章节 / 终点 main.mojo 编译失败
#   - 编译输出含弃用警告(deprecated)或 docstring 标点警告
#   - 终点态 TestClient 冒烟测试未通过(9 请求 8 端点预期状态码)
#
# Usage:
#   scripts/tutorial_smoke.sh
#
# Exit codes:
#   0 — 全部通过
#   1 — 任一环节失败

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

export LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:$PROJECT_ROOT/src/build:${LD_LIBRARY_PATH:-}"
export CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default"

TUT="$PROJECT_ROOT/docs/examples/todo-tutorial"
LOG="$(mktemp)"
DB_DIR="$(mktemp -d)"
BIN_CH=/tmp/nova_tut_ch_bin
BIN_MAIN=/tmp/nova_tut_main_bin
trap 'rm -f "$LOG" "$LOG.run" "$BIN_CH" "$BIN_MAIN"; rm -rf "$DB_DIR"' EXIT

fail() {
    echo "FAIL: $1"
    grep -E "error|warning" "$LOG" | head -20 || true
    exit 1
}

echo "--- Compiling per-chapter snapshots (ch1–ch5) ---"
for ch in ch1 ch2 ch3 ch4 ch5; do
    if ! pixi run mojo build -I "$TUT/$ch/src" -I "$PROJECT_ROOT/src" \
        "$TUT/$ch/src/main.mojo" -o "$BIN_CH" >>"$LOG" 2>&1; then
        fail "compile $ch snapshot"
    fi
    echo "  [PASS] compile $ch"
done

echo "--- Compiling final-state app (src/main.mojo) ---"
if ! pixi run mojo build -I "$TUT/src" -I "$PROJECT_ROOT/src" \
    "$TUT/src/main.mojo" -o "$BIN_MAIN" >>"$LOG" 2>&1; then
    fail "compile final-state main.mojo"
fi
echo "  [PASS] compile src/main.mojo"

# 弃用 / docstring 标点警告视为回归信号(与 zero_warning_gate 同语义)
if grep -iE "deprecat|doc string summary" "$LOG" >/dev/null; then
    fail "deprecation / docstring warnings found"
fi

echo "--- Running chapter-6 TestClient smoke (isolated db) ---"
ENV="$PROJECT_ROOT/.pixi/envs/default"
if ! (cd "$DB_DIR" && env CONDA_PREFIX="$ENV" MODULAR_HOME="$ENV/share/max" \
    LD_LIBRARY_PATH="$ENV/lib:${LD_LIBRARY_PATH:-}" PYTHONHOME="$ENV" \
    PATH="$ENV/bin:$PATH" MOJO_PYTHON_LIBRARY="$ENV/lib/libpython3.14.so" \
    "$ENV/bin/mojo" run -I "$TUT/src" -I "$PROJECT_ROOT/src" \
    "$TUT/src/test_todo.mojo" >"$LOG.run" 2>&1); then
    echo "FAIL: test_todo.mojo crashed"
    tail -20 "$LOG.run"
    exit 1
fi
if ! grep -q "教程冒烟测试全部通过" "$LOG.run"; then
    echo "FAIL: smoke assertions incomplete"
    tail -20 "$LOG.run"
    exit 1
fi
echo "  [PASS] chapter-6 TestClient smoke (9 requests, all expected codes)"

echo "PASS: tutorial chapters compile zero-warning; final-state smoke green"
