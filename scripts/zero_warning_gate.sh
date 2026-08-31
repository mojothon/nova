#!/usr/bin/env bash
# Nova Zero-Deprecation-Warning Gate
#
# 编译应用入口(拉全 src 依赖闭包)与全部测试文件,把 stderr 中出现的
# Mojo 弃用警告(deprecated)视为失败。弃用警告是机械性回归信号:
# 一旦出现,先清理再合入(见 docs/release.md 门禁清单)。
#
# Usage:
#   scripts/zero_warning_gate.sh
#
# Exit codes:
#   0 — 无弃用警告
#   1 — 发现弃用警告(或编译失败)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

export LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:$PROJECT_ROOT/src/build:${LD_LIBRARY_PATH:-}"
export CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default"
export PYTHONPATH="$PROJECT_ROOT/packages/mojo-bcrypt"

LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT

echo "--- Compiling application entry (full src dependency closure) ---"
pixi run mojo build -I src src/main.mojo -o /tmp/nova_gate_bin \
    -Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 >>"$LOG" 2>&1

# 全包预编译:覆盖 src 下所有顶层包(flare/json 均已独立发布,
# 经 pixi 依赖从其 flare.mojoc / json.mojoc 解析),比入口闭包更全。
# 注意:precompile 只做类型检查,不实例化方法体——方法体内的弃用警告
# (如 Pointer.__add__)只在实例化时触发,由下方 gate 探针编译覆盖。
echo "--- Precompiling nova package (flare/json via pixi deps) ---"
(cd src && pixi run mojo precompile nova) >>"$LOG" 2>&1

# Gate 探针:强制实例化 tests/src/nova 零引用的底层模块方法体
# (flare.udp.batch / flare.udp.socket / flare.net.socket / json.streaming /
# json.gpu),堵住惰性实例化导致的弃用警告盲区。新增底层模块时在
# scripts/gate_probe.mojo 补锚点。
echo "--- Compiling gate probe (instantiates zero-reference method bodies) ---"
if ! pixi run mojo build -I src scripts/gate_probe.mojo -o /tmp/nova_gate_probe >>"$LOG" 2>&1; then
    echo "FAIL: gate probe failed to compile"
    grep -E "error" "$LOG" | tail -20
    exit 1
fi
rm -f /tmp/nova_gate_probe

echo "--- Compiling all test files ---"
FAILED_TESTS=0
# test_sqlite_ffi instantiates SQLiteFFIDriver bodies (-lsqlite3) and any
# test that pulls in nova.app instantiates the HTTP/3 thread entry
# (-lpython3.14 for PyGILState).  Harmless when a test needs neither.
for t in tests/test_*.mojo; do
    if ! pixi run mojo build -I src "$t" -o /tmp/nova_gate_test_bin \
        -Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 \
        -Xlinker -lsqlite3 >>"$LOG" 2>&1; then
        echo "  [FAIL] compile $t"
        FAILED_TESTS=$((FAILED_TESTS + 1))
    fi
done
rm -f /tmp/nova_gate_bin /tmp/nova_gate_test_bin

if [ "$FAILED_TESTS" -gt 0 ]; then
    echo "FAIL: $FAILED_TESTS test file(s) failed to compile"
    grep -E "error" "$LOG" | head -20 || true
    exit 1
fi

# 弃用警告特征词。src/ 路径的警告必失败;测试路径的弃用警告同样计为失败。
DEPRECATED=$(grep -iE "deprecat" "$LOG" || true)
if [ -n "$DEPRECATED" ]; then
    echo "FAIL: deprecation warnings found:"
    echo "$DEPRECATED" | head -20
    exit 1
fi

echo "PASS: zero deprecation warnings (src + tests)"
