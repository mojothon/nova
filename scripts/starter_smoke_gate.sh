#!/usr/bin/env bash
# Starter 模板门禁：复制即用路径的工程必须能编译、运行、通过 TestClient 冒烟。
# 不跑 pixi install（无网络），复用开发环境的 mojo + 双库链接参数。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

TEMPLATE="$PROJECT_ROOT/templates/starter"
LOG="$(mktemp)"
LOG_RUN="$(mktemp)"
BIN_MAIN=/tmp/nova_starter_main_bin
BIN_TEST=/tmp/nova_starter_test_bin
RUN_DIR="$(mktemp -d)"
trap 'rm -f "$LOG" "$LOG_RUN" "$BIN_MAIN" "$BIN_TEST"; rm -rf "$RUN_DIR"' EXIT

fail() {
    echo "FAIL: $1"
    grep -iE "error|warning" "$LOG" | head -20 || true
    tail -20 "$LOG_RUN" 2>/dev/null || true
    exit 1
}

# README 里给的 5 分钟路径必须真的写在模板里。
for needle in 'pixi install' 'pixi run dev' '/health'; do
    grep -q -- "$needle" "$TEMPLATE/README.md" || fail "README misses $needle"
done
grep -q '^dev = ' "$TEMPLATE/pixi.toml" || fail "pixi.toml misses dev task"
grep -q '^test = ' "$TEMPLATE/pixi.toml" || fail "pixi.toml misses test task"

LINK=(-Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3)

echo "--- Compiling starter app ---"
if ! pixi run mojo build -I "$TEMPLATE/src" -I "$PROJECT_ROOT/src" \
    "$TEMPLATE/src/main.mojo" -o "$BIN_MAIN" "${LINK[@]}" >>"$LOG" 2>&1; then
    fail "compile starter main.mojo"
fi

echo "--- Compiling starter TestClient smoke ---"
if ! pixi run mojo build -I "$TEMPLATE/src" -I "$PROJECT_ROOT/src" \
    "$TEMPLATE/src/test_starter.mojo" -o "$BIN_TEST" "${LINK[@]}" >>"$LOG" 2>&1; then
    fail "compile starter test_starter.mojo"
fi

if grep -iE "deprecat|doc string summary" "$LOG" >/dev/null; then
    fail "deprecation / docstring warnings in starter"
fi

ENV="$PROJECT_ROOT/.pixi/envs/default"
echo "--- Running starter TestClient smoke ---"
if ! (cd "$RUN_DIR" && env CONDA_PREFIX="$ENV" MODULAR_HOME="$ENV/share/max" \
    LD_LIBRARY_PATH="$ENV/lib:${LD_LIBRARY_PATH:-}" PYTHONHOME="$ENV" \
    PATH="$ENV/bin:$PATH" MOJO_PYTHON_LIBRARY="$ENV/lib/libpython3.14.so" \
    "$BIN_TEST" >"$LOG_RUN" 2>&1); then
    fail "starter TestClient smoke crashed"
fi
if ! grep -q "starter smoke passed" "$LOG_RUN"; then
    fail "starter smoke assertions incomplete"
fi

echo "PASS: starter template compiles zero-warning and its CRUD smoke is green"
