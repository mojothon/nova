#!/usr/bin/env bash
# Nova Tutorial Chapter Smoke Gate
#
# 编译两个教程的逐章快照(按目录实际存在的 chN 编译:todo ch1–ch5,
# bookmarks ch1–ch7)与终点态(src):
#   - todo-tutorial(纯 API,正文 docs/tutorial.md)
#   - bookmarks-tutorial(登录/表单/i18n 浏览器侧,正文 docs/tutorial-bookmarks.md)
# 并运行各自终点态的 TestClient 冒烟测试(bookmarks 另跑第 6 章快照的
# 那一份)。教程是用户第一接触面,每章的可执行代码状态由
# docs/examples/<tutorial> 的 chN 快照 + 终点态承载并在此逐章编译——
# 任何破坏性 API 变更若未同步更新教程配套代码,此门禁即在 CI 拦截
# (见 CONTRIBUTING.md「CI 门禁」)。正文内嵌代码块含教学性裁剪片段,
# 不参与编译(抽取编译不可行,见 docs/examples/README.md)。
#
# 覆盖核对(2026-09-23 加):docs/examples 下的每个 .mojo 要么是编译/运行
# 过的入口,要么被自己那份快照 import —— 孤立的报 ORPHAN 并失败。没有
# 这一条,新增一个章节文件却忘了接进编译清单是静默的(第 6 章的
# test_bookmarks.mojo 就是这样躺了很久:它从未被跑过,也从未报错)。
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
BIN_TEST=/tmp/nova_tut_test_bin
# COVERED 收集「编译过 / 运行过」的入口,供末尾的覆盖核对使用。
COVERED=()
trap 'rm -f "$LOG" "$LOG_RUN" "$BIN_CH" "$BIN_MAIN" "$BIN_TEST"; rm -rf "$DB_DIR"' EXIT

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
    # -lsqlite3:the ORM's default driver is SQLiteFFIDriver, which calls
    # libsqlite3 directly. Without it the link fails on sqlite3_open etc.
    local LINK=(-Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3)
    echo "--- Compiling per-chapter snapshots (ch1–ch6) [$label] ---"
    for ch in ch1 ch2 ch3 ch4 ch5 ch6; do
        [ -d "$tut/$ch/src" ] || continue  # todo 教程只到 ch5
        if ! pixi run mojo build -I "$tut/$ch/src" -I "$PROJECT_ROOT/src" \
            "$tut/$ch/src/main.mojo" -o "$BIN_CH" "${LINK[@]}" >>"$LOG" 2>&1; then
            fail "compile $label $ch snapshot"
        fi
        echo "  [PASS] compile $label/$ch"
        COVERED+=("$tut/$ch/src/main.mojo")
    done

    echo "--- Compiling final-state app (src/main.mojo) [$label] ---"
    if ! pixi run mojo build -I "$tut/src" -I "$PROJECT_ROOT/src" \
        "$tut/src/main.mojo" -o "$BIN_MAIN" "${LINK[@]}" >>"$LOG" 2>&1; then
        fail "compile $label final-state main.mojo"
    fi
    echo "  [PASS] compile $label/src/main.mojo"
    COVERED+=("$tut/src/main.mojo")
}

run_smoke() {
    # $1 = 教程根目录(可指到某个 chN); $2 = 测试文件; $3 = 哨兵子串;
    # $4 = 展示名; $5 = 是否复制 templates/static; $6 = 资产来源目录(默认 $1)
    local tut="$1" test_file="$2" sentinel="$3" label="$4" need_assets="$5"
    local assets_src="${6:-$1}"
    echo "--- Running TestClient smoke (isolated db) [$label] ---"
    local run_dir="$DB_DIR"
    if [ "$need_assets" = "yes" ]; then
        # bookmarks 模板路径相对 cwd,且挂载 static/:复制资产后原地运行。
        # 章节快照自己不带资产(只有教程根有),所以来源可单独指定。
        cp -r "$assets_src/templates" "$assets_src/static" "$DB_DIR/" 2>/dev/null || true
    fi
    # 编译成二进制再跑(而不是 `mojo run`):教程经 SQLiteFFIDriver 直接调
    # libsqlite3,而 JIT 的 `mojo run` 解析不了外部库符号(sqlite3_open
    # 等),只能靠静态链接。
    local LINK=(-Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3)
    if ! pixi run mojo build -I "$tut/src" -I "$PROJECT_ROOT/src" \
        "$tut/src/$test_file" -o "$BIN_TEST" "${LINK[@]}" >>"$LOG" 2>&1; then
        echo "FAIL: compile $label $test_file"
        grep -E "error" "$LOG" | head -20 || true
        exit 1
    fi
    COVERED+=("$tut/src/$test_file")
    local ENV="$PROJECT_ROOT/.pixi/envs/default"
    if ! (cd "$run_dir" && env CONDA_PREFIX="$ENV" MODULAR_HOME="$ENV/share/max" \
        LD_LIBRARY_PATH="$ENV/lib:${LD_LIBRARY_PATH:-}" PYTHONHOME="$ENV" \
        PATH="$ENV/bin:$PATH" MOJO_PYTHON_LIBRARY="$ENV/lib/libpython3.14.so" \
        "$BIN_TEST" >"$LOG_RUN" 2>&1); then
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
# 第 6 章自己的那份冒烟测试(11 项断言)此前从未被跑过 —— 终点态那份是
# 第 7 章的(12 项)。资产在教程根,章节快照里没有。
run_smoke "$TUT_BM/ch6" test_bookmarks.mojo "书签教程冒烟测试全部通过" "bookmarks ch6 (browser)" yes "$TUT_BM"
run_smoke "$TUT_BM" test_bookmarks.mojo "书签教程冒烟测试全部通过" "bookmarks (browser)" yes

# ── 覆盖核对:每个 .mojo 要么被编译/运行过,要么被自己那份快照 import ──
check_coverage() {
    # $1 = 教程根目录; $2 = 展示名
    local tut="$1" label="$2" total=0 orphan=0
    while IFS= read -r f; do
        total=$((total + 1))
        if [[ " ${COVERED[*]:-} " == *" $f "* ]]; then
            continue
        fi
        # 非入口文件:只要被同一份快照(src 根)里的谁 import 过就算覆盖。
        local base root
        base="$(basename "$f" .mojo)"
        root="${f%%/src/*}/src"
        if grep -rqsE "(from|import)[[:space:]]+.*\b${base}\b" "$root"; then
            continue
        fi
        echo "  [ORPHAN] $label: $f —— 既没被编译/运行,也没被同快照 import"
        orphan=$((orphan + 1))
    done < <(find "$tut" -name '*.mojo' -not -path '*/.pixi/*' | sort)
    echo "  coverage: $label —— $total 个 .mojo,孤立 $orphan 个"
    [ "$orphan" -eq 0 ] || exit 1
}

echo "--- Coverage check ---"
check_coverage "$TUT_TODO" "todo"
check_coverage "$TUT_BM" "bookmarks"

echo "PASS: tutorial chapters compile zero-warning; every snapshot smoke green; no orphan .mojo"
