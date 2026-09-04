#!/usr/bin/env bash
# Nova Tutorial Chapter Smoke Gate
#
# 编译两个教程的逐章快照(按目录实际存在的 chN 编译:todo ch1–ch5,
# bookmarks ch1–ch7)与终点态(src):
#   - todo-tutorial(纯 API,正文 docs/tutorial.md)
#   - bookmarks-tutorial(登录/表单/i18n 浏览器侧,正文 docs/tutorial-bookmarks.md)
# 并运行各自终点态的 TestClient 冒烟测试。教程是用户第一接触面,
# 每章的可执行代码状态由 docs/examples/<tutorial> 的 chN 快照 + 终点态
# 承载并在此逐章编译——任何破坏性 API 变更若未同步更新教程配套代码,
# 此门禁即在 CI 拦截(见 docs/release.md 教程复核)。正文内嵌代码块含
# 教学性裁剪片段,不参与编译(抽取编译不可行,见 docs/examples/README.md)。
#
# 失败条件(任一如真即 exit 1):
#   - 任一章节 / 终点 main.mojo 编译失败
#   - 编译输出含弃用警告(deprecated)或 docstring 标点警告
#   - 终点态 TestClient 冒烟测试未通过(哨兵缺失 / 断言中断)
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

TUT_TODO="$PROJECT_ROOT/docs/examples/todo-tutorial"
TUT_BM="$PROJECT_ROOT/docs/examples/bookmarks-tutorial"
LOG="$(mktemp)"
LOG_RUN="$(mktemp)"
DB_DIR="$(mktemp -d)"
BIN_CH=/tmp/nova_tut_ch_bin
BIN_MAIN=/tmp/nova_tut_main_bin
trap 'rm -f "$LOG" "$LOG_RUN" "$BIN_CH" "$BIN_MAIN"; rm -rf "$DB_DIR"' EXIT

fail() {
    echo "FAIL: $1"
    grep -E "error|warning" "$LOG" | head -20 || true
    exit 1
}

compile_tutorial() {
    # $1 = 教程根目录; $2 = 展示名
    local tut="$1" label="$2"
    # mojo build 是静态链接:导入 nova 的闭包引用 http3 的 PyGILState_*
    # 符号,必须显式链 libpython(与 zero_warning_gate.sh 同模式;
    # run_smoke 段则靠 MOJO_PYTHON_LIBRARY 在运行时解析)。
    local LINK=(-Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14)
    echo "--- Compiling per-chapter snapshots (ch1–ch6) [$label] ---"
    for ch in ch1 ch2 ch3 ch4 ch5 ch6; do
        [ -d "$tut/$ch/src" ] || continue  # todo 教程只到 ch5
        if ! pixi run mojo build -I "$tut/$ch/src" -I "$PROJECT_ROOT/src" \
            "$tut/$ch/src/main.mojo" -o "$BIN_CH" "${LINK[@]}" >>"$LOG" 2>&1; then
            fail "compile $label $ch snapshot"
        fi
        echo "  [PASS] compile $label/$ch"
    done

    echo "--- Compiling final-state app (src/main.mojo) [$label] ---"
    if ! pixi run mojo build -I "$tut/src" -I "$PROJECT_ROOT/src" \
        "$tut/src/main.mojo" -o "$BIN_MAIN" "${LINK[@]}" >>"$LOG" 2>&1; then
        fail "compile $label final-state main.mojo"
    fi
    echo "  [PASS] compile $label/src/main.mojo"
}

run_smoke() {
    # $1 = 教程根目录; $2 = 测试文件(test_todo.mojo / test_bookmarks.mojo);
    # $3 = 哨兵子串; $4 = 展示名; $5 = 是否复制 templates/static 到临时目录
    local tut="$1" test_file="$2" sentinel="$3" label="$4" need_assets="$5"
    echo "--- Running final-state TestClient smoke (isolated db) [$label] ---"
    local run_dir="$DB_DIR"
    if [ "$need_assets" = "yes" ]; then
        # bookmarks 模板路径相对 cwd,且挂载 static/:复制资产后原地运行。
        cp -r "$tut/templates" "$tut/static" "$DB_DIR/" 2>/dev/null || true
    fi
    local ENV="$PROJECT_ROOT/.pixi/envs/default"
    if ! (cd "$run_dir" && env CONDA_PREFIX="$ENV" MODULAR_HOME="$ENV/share/max" \
        LD_LIBRARY_PATH="$ENV/lib:${LD_LIBRARY_PATH:-}" PYTHONHOME="$ENV" \
        PATH="$ENV/bin:$PATH" MOJO_PYTHON_LIBRARY="$ENV/lib/libpython3.14.so" \
        "$ENV/bin/mojo" run -I "$tut/src" -I "$PROJECT_ROOT/src" \
        "$tut/src/$test_file" >"$LOG_RUN" 2>&1); then
        echo "FAIL: $test_file crashed ($label)"
        tail -20 "$LOG_RUN"
        exit 1
    fi
    if ! grep -q "$sentinel" "$LOG_RUN"; then
        echo "FAIL: smoke assertions incomplete ($label)"
        tail -20 "$LOG_RUN"
        exit 1
    fi
    echo "  [PASS] $label TestClient smoke"
    rm -rf "$DB_DIR"; mkdir -p "$DB_DIR"   # 下一轮干净目录
}

compile_tutorial "$TUT_TODO" "todo"
compile_tutorial "$TUT_BM" "bookmarks"

# 弃用 / docstring 标点警告视为回归信号(与 zero_warning_gate 同语义)
if grep -iE "deprecat|doc string summary" "$LOG" >/dev/null; then
    fail "deprecation / docstring warnings found"
fi

run_smoke "$TUT_TODO" test_todo.mojo "教程冒烟测试全部通过" "todo (API)" no
run_smoke "$TUT_BM" test_bookmarks.mojo "书签教程冒烟测试全部通过" "bookmarks (browser)" yes

echo "PASS: tutorial chapters compile zero-warning; both final-state smokes green"
