#!/usr/bin/env bash
# Nova CI Test Runner — compile and run all tests.
#
# Usage:
#   tests/run_tests.sh                          # 全量
#   tests/run_tests.sh --no-api                 # 跳过需要起来真实服务的段落
#   tests/run_tests.sh --only <pattern>         # 只跑段落里提到该模式的用例
#   tests/run_tests.sh --list --only <pattern>  # 只看会被选中哪些段落,不执行
#   tests/run_tests.sh --jobs 8                 # 编译并行度(默认 4)
#   tests/run_tests.sh --clean                  # 丢弃全部编译产物后重建
#
# 例子 —— 只重跑某一个用例(pixi 的 test-<name> 任务干的就是这个):
#   tests/run_tests.sh --only static_range_wire
#
# 编译产物落在 .cache/nova-tests/(以及脚本里原本指定的 /tmp/nova_* 路径)。
# 判定规则:测试文件本身或任一 `src/**/*.mojo` 比产物新,就重建;否则直接跑
# 上次的二进制。改一个测试只重建一个测试,改 src 则全部重建(必然)。
#
# Exit codes:
#   0 — all tests passed
#   1 — one or more tests failed
#   2 — server failed to start / 用法错误
#   3 — compilation failed

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

# Ensure compiled .so libraries are discoverable (libflare_tls.so,
# libflare_rustls_quic.so, etc.) — they live in the pixi env and in
# src/build/ as a bare-checkout fallback.
export LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:$PROJECT_ROOT/src/build:${LD_LIBRARY_PATH:-}"

# Override CONDA_PREFIX so find_flare_lib() resolves libflare_*.so to the
# pixi environment instead of the user's base conda (which won't have them).
# The pixi env is self-contained: it ships Python + all deps.
export CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default"

# The env's bin dir must be on PATH: `nova serve --doctor` probes the compiler
# with `which mojo` and reports a *blocking* failure when it is missing, so
# tests/test_serve_doctor.mojo only passes when mojo is reachable. Under
# `pixi run test` pixi puts it there for us; a plain `bash tests/run_tests.sh`
# runs with the caller's PATH and the doctor segment fails on that alone —
# an entry-point accident, not a framework fact. Pin it here so both entries
# see the same suite.
export PATH="$PROJECT_ROOT/.pixi/envs/default/bin:${PATH:-}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

PASS=0
FAIL=0
SKIP=0
RUN_API="${NOVA_RUN_API:-1}"
NOVA_ONLY=""
NOVA_LIST=0
NOVA_CLEAN=0
TEST_JOBS="${NOVA_TEST_JOBS:-4}"

while [ $# -gt 0 ]; do
    case "$1" in
        --no-api)      RUN_API=0; shift ;;
        --only)        NOVA_ONLY="${2:?--only 需要一个模式}"; shift 2 ;;
        --only=*)      NOVA_ONLY="${1#*=}"; shift ;;
        --jobs)        TEST_JOBS="${2:?--jobs 需要一个数字}"; shift 2 ;;
        --jobs=*)      TEST_JOBS="${1#*=}"; shift ;;
        --list)        NOVA_LIST=1; shift ;;
        --clean)       NOVA_CLEAN=1; shift ;;
        -h|--help)     sed -n '2,26p' "$0"; exit 0 ;;
        *)             echo "未知参数: $1(用 --help 看用法)" >&2; exit 2 ;;
    esac
done

log_pass()  { echo -e "${GREEN}[PASS]${NC} $1"; PASS=$((PASS + 1)); }
log_fail()  { echo -e "${RED}[FAIL]${NC} $1"; FAIL=$((FAIL + 1)); }
log_skip()  { echo -e "${YELLOW}[SKIP]${NC} $1"; SKIP=$((SKIP + 1)); }

NOVA_HEALTH_URL="http://127.0.0.1:8080/health"

# Fail fast if port 8080 is already occupied — a stale server from a
# previous run would otherwise answer the health probe below and silently
# corrupt results (see research_report_nova_production_grade.md §端口检查).
check_port_free() {
    if (exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null; then
        exec 3>&- 3<&- 2>/dev/null || true
        echo "ERROR: port 8080 is already in use before the test server starts."
        echo "  A stale Nova process is likely running — kill it first, e.g.:"
        echo "    pkill -f '$PROJECT_ROOT/nova'  # or: kill <pid>"
        return 2
    fi
    return 0
}

# Wait until the launched Nova instance answers GET /health with the
# liveness payload '{"status":"ok"}'. Probing the bare port (or any HTTP
# 200) is not enough: a stale server on :8080 would pass and corrupt the
# section. $1 = PID, $2 = logfile, $3 = label.
wait_for_nova() {
    local pid=$1 logfile=$2 label=$3
    local body
    for i in $(seq 1 20); do
        body=$(curl -s --max-time 2 "$NOVA_HEALTH_URL" 2>/dev/null || true)
        if echo "$body" | grep -q '"status":"ok"'; then
            echo "$label ready (PID $pid)"
            return 0
        fi
        sleep 1
    done
    echo "ERROR: $label failed to become healthy"
    cat "$logfile" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return 2
}

echo "=========================================="
echo "  Nova CI Test Suite"
echo "  Project: $PROJECT_ROOT"
echo "=========================================="
echo ""

# ---------------------------------------------------------------------------
# 编译缓存 / 并行预编译 / 段落筛选(段落编号不得写成 `N. 标题`,那会被 --only
# 的段落切分当成普通段落 —— helper 必须永远留在前导区)
# ---------------------------------------------------------------------------
#
# 每个用例原先都是 `pixi run mojo run -I src tests/x.mojo`:JIT 每跑一次都要把
# 它 import 到的 nova 包从源码重过一遍前端,而且 JIT 路径本身会偶发失败(旧
# unit_run 里那段 "retrying via mojo build" 就是给这条路径兜底)。现在换成:
#
#   ① 一律 AOT 编译成可执行文件再执行 —— 不走 JIT,也就没有那类假失败;
#   ② 产物留在磁盘,比依赖新就跳过 —— 改一个用例只重建那一个;
#   ③ 编译阶段并行(默认 4 路)—— 冷跑不必逐个串行等待;
#   ④ --only 筛段落 —— 单次迭代不必等全量。
#
# 新鲜度判定:测试文件本身,或任一 src/**/*.mojo 比产物新 → 重建。tests/ 之间
# 不互相 import(已核实),所以改一个测试不会牵连其它测试的产物。
MOJO_BIN="$(command -v mojo 2>/dev/null || true)"   # pixi 任务里已是绝对路径
_PIXI_ENV="$PROJECT_ROOT/.pixi/envs/default"
if [ -d "$_PIXI_ENV/share/max" ]; then
    # mojo resolves std.mojoc/flare.mojoc through MODULAR_HOME
    # (share/max/modular.cfg package_root) — NOT through CONDA_PREFIX;
    # unset/empty MODULAR_HOME kills every compile with "unable to
    # locate module 'std'" (bisected 343 轮: CONDA_PREFIX + a *valid*
    # MODULAR_HOME is the minimal working pair).  `pixi run` always sets
    # it; every other invocation needs this guarantee, independent of
    # how mojo itself was found (a stale PATH entry used to make the
    # old MOJO_BIN-only guard skip it entirely).
    if [ -z "${MODULAR_HOME:-}" ]; then
        export MODULAR_HOME="$_PIXI_ENV/share/max"
    fi
    if [ -z "$MOJO_BIN" ]; then
        MOJO_BIN="$_PIXI_ENV/bin/mojo"
    fi
    if [ "${CONDA_PREFIX:-}" != "$_PIXI_ENV" ]; then
        export CONDA_PREFIX="$_PIXI_ENV"
    fi
fi
unset _PIXI_ENV
CACHE_DIR="${NOVA_TEST_CACHE:-$PROJECT_ROOT/.cache/nova-tests}"
TEST_TIMEOUT="${NOVA_TEST_TIMEOUT:-900}"
mkdir -p "$CACHE_DIR"

nova_mojo() {
    if [ -n "$MOJO_BIN" ]; then "$MOJO_BIN" "$@"; else pixi run mojo "$@"; fi
}

nova_out() { printf '%s/%s' "$CACHE_DIR" "$(basename "$1" .mojo)"; }

# 构建环境指纹:编译器版本 + pixi.lock + 本次额外编译参数。
# 只比 mtime 是不够的 —— 换编译器、抬 flare/json、改链接参数之后,
# 产物不会变旧,于是旧二进制被继续当成新的跑,"全绿"就此失真。
NOVA_STAMP_MOJO=""
nova_stamp() {                                  # $1=src  $2=out  $3..=额外参数
    local src="$1" out="$2"; shift 2
    if [ -z "$NOVA_STAMP_MOJO" ]; then
        NOVA_STAMP_MOJO=$(nova_mojo --version 2>/dev/null || echo "mojo-unknown")
    fi
    {
        echo "$NOVA_STAMP_MOJO"
        sha256sum "$PROJECT_ROOT/pixi.lock" 2>/dev/null | cut -d' ' -f1
        echo "$*"
    } | sha256sum | cut -d' ' -f1
}

# 产物存在、比所有依赖都新、且构建环境没变 → 不用重建
nova_fresh() {                                  # $1=src  $2=out  $3..=额外参数
    [ -f "$2" ] || return 1
    [ -f "$2.stamp" ] || return 1
    [ "$2" -nt "$1" ] || return 1
    local newer
    newer=$(find "$PROJECT_ROOT/src" -name '*.mojo' -newer "$2" -print -quit)
    [ -z "$newer" ] || return 1
    [ "$(cat "$2.stamp")" = "$(nova_stamp "$@")" ]
}

nova_build() {                                   # $1=src  $2=out  ${@:3}=额外参数
    local src="$1" out="$2" log
    shift 2
    log="$out.buildlog"
    if nova_fresh "$src" "$out" "$@"; then return 0; fi
    mkdir -p "$(dirname "$out")"
    if ! nova_mojo build -I src "$@" "$src" -o "$out" \
            -Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" \
            -Xlinker -lpython3.14 \
            -Xlinker -lsqlite3 > "$log" 2>&1; then
        # 失败一律把编译日志摊到 stderr。段里直接调 nova_build 的那一类
        # （`if nova_build …; then`，共 5 处）自己不会 cat，之前它们的红只有一行
        # "[FAIL] xxx build"、看不到任何编译错误 —— 2026-09-28 为此绕了五轮才找到
        # 真因（缺 MODULAR_HOME）。「红了却不说话」是最贵的一种失败。
        cat "$log" >&2
        return 1
    fi
    nova_stamp "$src" "$out" "$@" > "$out.stamp"
    rm -f "$log"
    return 0
}

# 编译(命中缓存则跳过)后执行;编译失败把编译日志摊出来,便于直接看原因。
nova_run() {                                     # $1=src
    local src="$1" out
    out=$(nova_out "$src")
    if ! nova_build "$src" "$out"; then
        echo "编译失败: $src" >&2   # nova_build 已把编译日志摊出,这里别再重复 cat
        return 3
    fi
    LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:${LD_LIBRARY_PATH:-}" \
        timeout -s KILL "$TEST_TIMEOUT" "$out"
}

# 把清单里已知的 `$SCRIPT_DIR/` / `$PROJECT_ROOT/` 前缀展开。还留有 `$` 的
# (例如 unit_run 里以变量传进来的 `$name`)返回 1 —— 那种调用在 nova_run 现场
# 按需编译,不进预编译清单。不用 eval 展开:那会连带展开局部变量。
nova_expand() {                                  # $1=可能含变量的路径
    local v="$1" name val lit
    for pair in SCRIPT_DIR PROJECT_ROOT; do
        eval "val=\"\$$pair\""
        lit="\$$pair/"
        if [ "${v#"$lit"}" != "$v" ]; then v="$val/${v#"$lit"}"; fi
    done
    case "$v" in
        *'$'*) return 1 ;;
    esac
    printf '%s' "$v"
}

# 目标清单从脚本自身抽取:调用点就是唯一事实来源,不必另维护一份名单。
# 跳过 nova_plan / nova_prebuild 自己那几行(它们同样含有调用点的文本)。
nova_plan() {
    grep -F 'nova_run "' "$0" | grep -v -e nova_plan -e 'sed -n' -e nv_filter |
        sed -n 's/.*nova_run "\([^"]*\)".*/\1/p' | sort -u | while IFS= read -r p; do
        src=$(nova_expand "$p") || continue
        printf '%s\t%s\n' "$src" "$(nova_out "$src")"
    done
    grep -F 'nova_build "' "$0" | grep -v -e nova_plan -e 'sed -n' -e nv_filter |
        sed -n 's/.*nova_build "\([^"]*\)" "\([^"]*\)".*/\1\t\2/p' | sort -u |
        while IFS=$'\t' read -r p o; do
            src=$(nova_expand "$p") || continue
            out=$(nova_expand "$o") || continue
            printf '%s\t%s\n' "$src" "$out"
        done
}

nova_prebuild() {
    local plan="$CACHE_DIR/.prebuild_plan" worker="$CACHE_DIR/.prebuild_worker"
    nova_plan > "$plan"
    local total pending=0 running=0 missing=0 began ended
    total=$(wc -l < "$plan")
    {
        echo "PROJECT_ROOT=\"$PROJECT_ROOT\""
        echo "MOJO_BIN=\"$MOJO_BIN\""
        echo "CACHE_DIR=\"$CACHE_DIR\""
        echo "LD_LIBRARY_PATH=\"$LD_LIBRARY_PATH\""
        # export: plain assignment inside the worker would not reach the
        # mojo subprocess, and mojo resolves std.mojoc via CONDA_PREFIX —
        # the silent flaky-"std"-failure root (343 轮).
        echo "export PROJECT_ROOT=\"$PROJECT_ROOT\""
        echo "export MOJO_BIN=\"$MOJO_BIN\""
        echo "export CACHE_DIR=\"$CACHE_DIR\""
        echo "export LD_LIBRARY_PATH=\"$LD_LIBRARY_PATH\""
        echo "export CONDA_PREFIX=\"$CONDA_PREFIX\""
        if [ -n "${MODULAR_HOME:-}" ]; then
            echo "export MODULAR_HOME=\"$MODULAR_HOME\""
        fi
        echo 'cd "$PROJECT_ROOT" || exit 1'
        declare -f nova_mojo nova_stamp nova_fresh nova_build
        echo 'nova_build "$1" "$2" $3'
    } > "$worker"

    while IFS=$'\t' read -r _s _o _e; do
        nova_fresh "$_s" "$_o" || pending=$((pending + 1))
    done < "$plan"

    began=$(date +%s)
    if [ "$pending" -gt 0 ]; then
        echo "预编译:$total 个目标中 $pending 个需要重建(${TEST_JOBS} 路并行)..."
        while IFS=$'\t' read -r src out extra; do
            nova_fresh "$src" "$out" && continue
            bash "$worker" "$src" "$out" $extra &
            running=$((running + 1))
            if [ "$running" -ge "$TEST_JOBS" ]; then wait -n || true; running=$((running - 1)); fi
        done < "$plan"
        wait || true
        ended=$(date +%s)
        echo "预编译完成,用时 $((ended - began))s"
    else
        echo "预编译:$total 个目标全部命中缓存,0s"
    fi

    while IFS=$'\t' read -r src out extra; do
        if [ ! -f "$out" ]; then
            echo "" >&2
            echo "编译失败: $src" >&2
            cat "$out.buildlog" >&2 2>/dev/null || true
            missing=$((missing + 1))
        fi
    done < "$plan"
    if [ "$missing" -gt 0 ]; then
        echo "" >&2
        echo "$missing 个目标编译失败(exit 3)" >&2
        exit 3
    fi
}

# --only:按段落文本筛。前提是本脚本每段都有 `--- N. 标题 ---` 的起手注释,
# 与 Summary 之前的固定结构;筛过的副本落在 tests/ 下(同目录 ⇒ $0 推导出的
# SCRIPT_DIR / PROJECT_ROOT 不变),随后 exec 过去。
nova_filter() {                                  # $1=pattern
    awk -v pat="$1" '
        # 函数定义无论在哪一段都必须留下(helper 定义在文件中段,用法在各段里)
        /^[a-z_][A-Za-z0-9_]*\(\) \{/ { infn = 1 }
        {
            if (infn) {
                out = out $0 "\n"
                if ($0 ~ /^\}/) infn = 0
                next
            }
        }
        # 段落起点:`# ---` 分隔线之后的 `# N. 标题`
        {
            if (was_sep && $0 ~ /^# [0-9]/) { if (have) nova_emit(); have = 1; buf = "" }
            was_sep = ($0 ~ /^# -{5,}$/) ? 1 : 0
        }
        /^# Summary/ {
            if (have) nova_emit()
            have = 0; always = 1
        }
        {
            if (always || !have) { out = out $0 "\n"; next }
            buf = buf $0 "\n"
        }
        function nova_emit() {
            total++
            if (index(buf, pat) > 0) { out = out buf; kept++ }
        }
        END {
            if (have) nova_emit()
            printf "%s", out
            printf "FILTER total=%d kept=%d\n", total, kept > "/dev/stderr"
        }
    ' "$0"
}

if [ "$NOVA_LIST" -eq 1 ] && [ -z "$NOVA_ONLY" ]; then
    sed -n 's/^echo "--- \(.*\) ---"$/  \1/p' "$0"
    exit 0
fi

if [ -n "$NOVA_ONLY" ] && [ -z "${NOVA_TEST_FILTERED:-}" ]; then
    filtered="$SCRIPT_DIR/.run_tests.filtered.sh"
    rm -f "$filtered"
    nova_filter "$NOVA_ONLY" > "$filtered"
    if [ "$NOVA_LIST" -eq 1 ]; then
        sed -n 's/^echo "--- \(.*\) ---"$/  \1/p' "$filtered"
        rm -f "$filtered"
        exit 0
    fi
    # 一段都没匹配上时如实失败:拼错文件名的 `pixi run test-<x>` 会因此暴露,
    # 而不是 "0 passed, 0 failed → ALL TESTS PASSED" 这种假绿。
    if ! grep -q '^echo "--- ' "$filtered"; then
        echo "没有任何段落匹配 '$NOVA_ONLY' —— 检查拼写(用 --list 看全部标题)" >&2
        rm -f "$filtered"
        exit 3
    fi
    echo "只跑匹配 '$NOVA_ONLY' 的段落:"
    sed -n 's/^echo "--- \(.*\) ---"$/  \1/p' "$filtered"
    echo ""
    exec env NOVA_TEST_FILTERED=1 NOVA_TEST_JOBS="$TEST_JOBS" NOVA_RUN_API="$RUN_API" bash "$filtered"
fi

if [ "$NOVA_CLEAN" -eq 1 ]; then
    echo "清空编译产物 ($CACHE_DIR + 脚本指定的 /tmp 二进制)"
    rm -rf "$CACHE_DIR"
    mkdir -p "$CACHE_DIR"
fi

nova_prebuild

# ---------------------------------------------------------------------------
# 1. Mojo Serialization Tests (compile-time)
# ---------------------------------------------------------------------------
echo "--- 1. Mojo Serialization Tests ---"

if nova_run "$SCRIPT_DIR/test_serialization.mojo" 2>&1 | tee /tmp/nova_ser_test.log; then
    log_pass "serialization (compile-time)"
else
    log_fail "serialization (compile-time)"
    cat /tmp/nova_ser_test.log
fi

# ---------------------------------------------------------------------------
# 2. Mojo ORM Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 2. Mojo ORM Tests ---"

if nova_run "$SCRIPT_DIR/test_orm.mojo" 2>&1 | tee /tmp/nova_orm_test.log; then
    log_pass "ORM integration"
else
    log_fail "ORM integration"
    cat /tmp/nova_orm_test.log
fi

if nova_run "$SCRIPT_DIR/test_pg_pure.mojo" 2>&1 | tee /tmp/nova_pg_pure.log; then
    log_pass "PG driver pure logic (conninfo escape / text codecs / Params)"
else
    log_fail "PG driver pure logic"
    cat /tmp/nova_pg_pure.log
fi
rm -f /tmp/nova_pg_pure.log

# Live libpq integration: skips when no PostgreSQL answers at
# NOVA_TEST_PG_CONNINFO (default: the peer-auth unix socket).
if nova_run "$SCRIPT_DIR/test_ws.mojo" 2>&1 | tee /tmp/nova_ws.log; then
    if grep -q "SKIP:" /tmp/nova_ws.log; then
        log_skip "WS subsystem (no reachable Redis)"
    else
        log_pass "WS subsystem (heartbeat policy / room / bus over Redis)"
    fi
else
    log_fail "WS subsystem"
    cat /tmp/nova_ws.log
fi
rm -f /tmp/nova_ws.log

if nova_run "$SCRIPT_DIR/test_pg_live.mojo" 2>&1 | tee /tmp/nova_pg_live.log; then
    if grep -q "SKIP:" /tmp/nova_pg_live.log; then
        log_skip "PG driver live libpq (no reachable PostgreSQL)"
    else
        log_pass "PG driver live libpq (connect/params/tx/SQLSTATE/timeout)"
    fi
else
    log_fail "PG driver live libpq"
    cat /tmp/nova_pg_live.log
fi
rm -f /tmp/nova_pg_live.log

# ---------------------------------------------------------------------------
# 3. Mojo ORM Relationships & Migrations Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 3. ORM Relationships & Migrations ---"

if nova_run "$SCRIPT_DIR/test_rel_mig.mojo" 2>&1 | tee /tmp/nova_rel_mig_test.log; then
    log_pass "ORM relationships & migrations"
else
    log_fail "ORM relationships & migrations"
    cat /tmp/nova_rel_mig_test.log
fi

# ---------------------------------------------------------------------------
# 4. Mojo DI Container Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 4. DI Container ---"

if nova_run "$SCRIPT_DIR/test_di.mojo" 2>&1 | tee /tmp/nova_di_test.log; then
    log_pass "DI container"
else
    log_fail "DI container"
    cat /tmp/nova_di_test.log
fi

# ---------------------------------------------------------------------------
# 5. Mojo Router Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 5. Router ---"

if nova_run "$SCRIPT_DIR/test_router.mojo" 2>&1 | tee /tmp/nova_router_test.log; then
    log_pass "router"
else
    log_fail "router"
    cat /tmp/nova_router_test.log
fi

# ---------------------------------------------------------------------------
# 6. Mojo Middleware Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 6. Middleware ---"

if nova_run "$SCRIPT_DIR/test_middleware.mojo" 2>&1 | tee /tmp/nova_mw_test.log; then
    log_pass "middleware"
else
    log_fail "middleware"
    cat /tmp/nova_mw_test.log
fi

# ---------------------------------------------------------------------------
# 7. Mojo JWT Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 7. JWT ---"

if nova_run "$SCRIPT_DIR/test_jwt.mojo" 2>&1 | tee /tmp/nova_jwt_test.log; then
    log_pass "JWT"
else
    log_fail "JWT"
    cat /tmp/nova_jwt_test.log
fi

# ---------------------------------------------------------------------------
# 8. Mojo OpenAPI Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 8. OpenAPI ---"

if nova_run "$SCRIPT_DIR/test_openapi.mojo" 2>&1 | tee /tmp/nova_openapi_test.log; then
    log_pass "OpenAPI"
else
    log_fail "OpenAPI"
    cat /tmp/nova_openapi_test.log
fi

# ---------------------------------------------------------------------------
# 8b. Nova explicitly hosted /docs + /openapi.json (opt-in since V2-04)
# ---------------------------------------------------------------------------
echo ""
echo "--- 8b. OpenAPI Docs Mount ---"

if nova_run "$SCRIPT_DIR/test_openapi_docs.mojo" 2>&1 | tee /tmp/nova_openapi_docs_test.log; then
    log_pass "OpenAPI docs mount"
else
    log_fail "OpenAPI docs mount"
    cat /tmp/nova_openapi_docs_test.log
fi

# ---------------------------------------------------------------------------
# 9. Mojo SSE Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 9. SSE ---"

if nova_run "$SCRIPT_DIR/test_sse.mojo" 2>&1 | tee /tmp/nova_sse_test.log; then
    log_pass "SSE"
else
    log_fail "SSE"
    cat /tmp/nova_sse_test.log
fi

# ---------------------------------------------------------------------------
# 10. TestClient Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 10. TestClient ---"

if nova_run "$SCRIPT_DIR/test_testclient.mojo" 2>&1 | tee /tmp/nova_testclient_test.log; then
    log_pass "TestClient"
else
    log_fail "TestClient"
    cat /tmp/nova_testclient_test.log
fi

# ---------------------------------------------------------------------------
# 11. JSON Response Auto-Serialization
# ---------------------------------------------------------------------------
echo ""
echo "--- 11. JSON Response ---"

if nova_run "$SCRIPT_DIR/test_json_response.mojo" 2>&1 | tee /tmp/nova_json_resp_test.log; then
    log_pass "JSON Response"
else
    log_fail "JSON Response"
    cat /tmp/nova_json_resp_test.log
fi

# ---------------------------------------------------------------------------
# 12. Global Exception Handling
# ---------------------------------------------------------------------------
echo ""
echo "--- 12. Exception Handler ---"

if nova_run "$SCRIPT_DIR/test_exception.mojo" 2>&1 | tee /tmp/nova_exception_test.log; then
    log_pass "Exception Handler"
else
    log_fail "Exception Handler"
    cat /tmp/nova_exception_test.log
fi

# ---------------------------------------------------------------------------
# 13. Lifecycle Hooks
# ---------------------------------------------------------------------------
echo ""
echo "--- 13. Lifecycle Hooks ---"

if nova_run "$SCRIPT_DIR/test_lifecycle.mojo" 2>&1 | tee /tmp/nova_lifecycle_test.log; then
    log_pass "Lifecycle Hooks"
else
    log_fail "Lifecycle Hooks"
    cat /tmp/nova_lifecycle_test.log
fi

# ---------------------------------------------------------------------------
# 14. Middleware Library (内置中间件库)
# ---------------------------------------------------------------------------
echo ""
echo "--- 14. Middleware Library ---"

if nova_run "$SCRIPT_DIR/test_middlewares.mojo" 2>&1 | tee /tmp/nova_mw_lib_test.log; then
    log_pass "middleware library"
else
    log_fail "middleware library"
    cat /tmp/nova_mw_lib_test.log
fi

# ---------------------------------------------------------------------------
# 15. Connection Pool Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 15. Connection Pool ---"

if nova_run "$SCRIPT_DIR/test_pool.mojo" 2>&1 | tee /tmp/nova_pool_test.log; then
    log_pass "connection pool"
else
    log_fail "connection pool"
    cat /tmp/nova_pool_test.log
fi

# ---------------------------------------------------------------------------
# 16. Body Size Limit Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 16. Body Size Limit ---"

if nova_run "$SCRIPT_DIR/test_body_limit.mojo" 2>&1 | tee /tmp/nova_body_limit_test.log; then
    log_pass "body size limit"
else
    log_fail "body size limit"
    cat /tmp/nova_body_limit_test.log
fi

# ---------------------------------------------------------------------------
# 16a. Trusted Proxy Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 16a. Trusted Proxy (X-Forwarded-For) ---"

if nova_run "$SCRIPT_DIR/test_trusted_proxy.mojo" 2>&1 \
    | tee /tmp/nova_trusted_proxy_test.log; then
    log_pass "trusted proxy (X-Forwarded-For)"
else
    log_fail "trusted proxy (X-Forwarded-For)"
    cat /tmp/nova_trusted_proxy_test.log
fi

# ---------------------------------------------------------------------------
# 16b. JSON Security Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 16b. JSON Security (nosniff) ---"

if nova_run "$SCRIPT_DIR/test_json_security.mojo" 2>&1 \
    | tee /tmp/nova_json_security_test.log; then
    log_pass "json security (X-Content-Type-Options: nosniff)"
else
    log_fail "json security (X-Content-Type-Options: nosniff)"
    cat /tmp/nova_json_security_test.log
fi

# ---------------------------------------------------------------------------
# 17. Content Negotiation Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 17. Content Negotiation ---"

if nova_run "$SCRIPT_DIR/test_negotiation.mojo" 2>&1 | tee /tmp/nova_negotiation_test.log; then
    log_pass "content negotiation"
else
    log_fail "content negotiation"
    cat /tmp/nova_negotiation_test.log
fi

# ---------------------------------------------------------------------------
# 18. Static File Serving Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 18. Static Files ---"

if nova_run "$SCRIPT_DIR/test_static.mojo" 2>&1 | tee /tmp/nova_static_test.log; then
    log_pass "static files"
else
    log_fail "static files"
    cat /tmp/nova_static_test.log
fi

# ---------------------------------------------------------------------------
# 19. Template Engine Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 19. Template Engine ---"

if nova_run "$SCRIPT_DIR/test_template.mojo" 2>&1 | tee /tmp/nova_template_test.log; then
    log_pass "template engine"
else
    log_fail "template engine"
    cat /tmp/nova_template_test.log
fi

# ---------------------------------------------------------------------------
# 20. OpenAPI Auto-Derivation Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 20. OpenAPI Auto ---"

if nova_run "$SCRIPT_DIR/test_openapi_auto.mojo" 2>&1 | tee /tmp/nova_openapi_auto_test.log; then
    log_pass "OpenAPI auto-derivation"
else
    log_fail "OpenAPI auto-derivation"
    cat /tmp/nova_openapi_auto_test.log
fi

# ---------------------------------------------------------------------------
# 21. WebSocket Room Tests
# ---------------------------------------------------------------------------
echo ""
echo "--- 21. WebSocket Rooms ---"

if nova_run "$SCRIPT_DIR/test_wsroom.mojo" 2>&1 | tee /tmp/nova_wsroom_test.log; then
    log_pass "WebSocket rooms"
else
    log_fail "WebSocket rooms"
    cat /tmp/nova_wsroom_test.log
fi

# ---------------------------------------------------------------------------
# 22. MCP Server (Phase 1: AI Agent 原生)
# ---------------------------------------------------------------------------
echo ""
echo "--- 22. MCP Server ---"

if nova_run "$SCRIPT_DIR/test_mcp.mojo" 2>&1 | tee /tmp/nova_mcp_test.log; then
    log_pass "MCP server"
else
    log_fail "MCP server"
    cat /tmp/nova_mcp_test.log
fi

# ---------------------------------------------------------------------------
# 22b. MCP server→client SSE 长连接 (P0 #4)
# ---------------------------------------------------------------------------
echo ""
echo "--- 22b. MCP SSE 长连接 ---"

if nova_run "$SCRIPT_DIR/test_mcp_sse.mojo" 2>&1 | tee /tmp/nova_mcp_sse_test.log; then
    log_pass "MCP SSE 长连接"
else
    log_fail "MCP SSE 长连接"
    cat /tmp/nova_mcp_sse_test.log
fi

# ---------------------------------------------------------------------------
# 22c. MCP OAuth 2.1 PKCE 端点 (注册 / 授权 / 换 token + 负例)
# ---------------------------------------------------------------------------

echo ""
echo "--- 22c. MCP OAuth PKCE ---"

if nova_run "$SCRIPT_DIR/test_mcp_oauth.mojo" 2>&1 | tee /tmp/nova_mcp_oauth_test.log; then
    log_pass "MCP OAuth PKCE"
else
    log_fail "MCP OAuth PKCE"
    cat /tmp/nova_mcp_oauth_test.log
fi

# ---------------------------------------------------------------------------
# 23. LLM Provider (Phase 1: AI Agent 原生)
# ---------------------------------------------------------------------------
echo ""
echo "--- 23. LLM Provider ---"

if nova_run "$SCRIPT_DIR/test_llm_provider.mojo" 2>&1 | tee /tmp/nova_llm_test.log; then
    log_pass "LLM provider"
else
    log_fail "LLM provider"
    cat /tmp/nova_llm_test.log
fi

# ---------------------------------------------------------------------------
# 24. SSE Streaming (Phase 1: AI Agent 原生)
# ---------------------------------------------------------------------------
echo ""
echo "--- 24. SSE Streaming ---"

if nova_run "$SCRIPT_DIR/test_sse_streaming.mojo" 2>&1 | tee /tmp/nova_sse_streaming_test.log; then
    log_pass "SSE streaming"
else
    log_fail "SSE streaming"
    cat /tmp/nova_sse_streaming_test.log
fi

# ---------------------------------------------------------------------------
# 25. SSE Auth & Heartbeat (升华方向一: SSE 事件总线生产化 — 鉴权/心跳)
# ---------------------------------------------------------------------------
echo ""
echo "--- 25. SSE Auth & Heartbeat ---"

if nova_run "$SCRIPT_DIR/test_sse_auth_heartbeat.mojo" 2>&1 | tee /tmp/nova_sse_auth_heartbeat_test.log; then
    log_pass "sse-auth-heartbeat (Bearer/query auth + interval heartbeat)"
else
    log_fail "sse-auth-heartbeat (Bearer/query auth + interval heartbeat)"
    cat /tmp/nova_sse_auth_heartbeat_test.log
fi

# ---------------------------------------------------------------------------
# 26. Anthropic LLM Provider (升华方向三: LLM Provider 家族 — 原生 HTTP,无 Python SDK)
# ---------------------------------------------------------------------------
echo ""
echo "--- 26. Anthropic LLM Provider ---"

if nova_run "$SCRIPT_DIR/test_llm_anthropic.mojo" 2>&1 | tee /tmp/nova_llm_anthropic_test.log; then
    log_pass "anthropic-llm (native HTTP provider + mock e2e)"
else
    log_fail "anthropic-llm (native HTTP provider + mock e2e)"
    cat /tmp/nova_llm_anthropic_test.log
fi

# ---------------------------------------------------------------------------
# 27. OpenAI LLM Provider 原生 HTTP(升华方向三: 消除 openai SDK 依赖,CI 不再 skip)
# ---------------------------------------------------------------------------
echo ""
echo "--- 27. OpenAI LLM Provider (native HTTP) ---"

if nova_run "$SCRIPT_DIR/test_llm_openai_e2e.mojo" 2>&1 | tee /tmp/nova_llm_openai_e2e_test.log; then
    log_pass "openai-llm-e2e (native HTTP provider + mock e2e)"
else
    log_fail "openai-llm-e2e (native HTTP provider + mock e2e)"
    cat /tmp/nova_llm_openai_e2e_test.log
fi

# ---------------------------------------------------------------------------
# 28. Streaming Response 增强 (升华方向 A3: 真后台 producer + NDJSON + 通用 StreamingResponse)
# ---------------------------------------------------------------------------
echo ""
echo "--- 28. Streaming Response (background + NDJSON) ---"

if nova_run "$SCRIPT_DIR/test_streaming.mojo" 2>&1 | tee /tmp/nova_streaming_test.log; then
    log_pass "streaming (background producer + NDJSON + builder)"
else
    log_fail "streaming (background producer + NDJSON + builder)"
    cat /tmp/nova_streaming_test.log
fi

# ---------------------------------------------------------------------------
# 29. OpenTelemetry 风格分布式追踪 (W3C traceparent + span 树 + TraceMiddleware)
# ---------------------------------------------------------------------------
echo ""
echo "--- 29. Distributed Tracing (W3C traceparent + spans) ---"

if nova_run "$SCRIPT_DIR/test_tracing.mojo" 2>&1 | tee /tmp/nova_tracing_test.log; then
    log_pass "tracing (W3C traceparent + span tree + middleware)"
else
    log_fail "tracing (W3C traceparent + span tree + middleware)"
    cat /tmp/nova_tracing_test.log
fi

# ---------------------------------------------------------------------------
# 30. 文件日志大小轮转 (生产运维增强: RotatingFileHandler sink)
# ---------------------------------------------------------------------------
echo ""
echo "--- 30. File Log Rotation (size-rotating NDJSON sink) ---"

if nova_run "$SCRIPT_DIR/test_logfile.mojo" 2>&1 | tee /tmp/nova_logfile_test.log; then
    log_pass "file logging (RotatingFileHandler + backup cap + close/reconfigure)"
else
    log_fail "file logging (RotatingFileHandler + backup cap + close/reconfigure)"
    cat /tmp/nova_logfile_test.log
fi

# ---------------------------------------------------------------------------
# 31. W3C tracestate (供应商状态透传: 解析/校验/构建/upsert/中间件)
# ---------------------------------------------------------------------------
echo ""
echo "--- 31. W3C tracestate (vendor state propagation) ---"

if nova_run "$SCRIPT_DIR/test_tracestate.mojo" 2>&1 | tee /tmp/nova_tracestate_test.log; then
    log_pass "tracestate (parse/validate/build + upsert/remove + middleware pass-through)"
else
    log_fail "tracestate (parse/validate/build + upsert/remove + middleware pass-through)"
    cat /tmp/nova_tracestate_test.log
fi

# ---------------------------------------------------------------------------
# 32. Request-body Validation (Field builder + Schema.validate + 422 errors)
# ---------------------------------------------------------------------------
echo ""
echo "--- 32. Request-body Validation (nova.validation) ---"

if nova_run "$SCRIPT_DIR/test_validation.mojo" 2>&1 | tee /tmp/nova_validation_test.log; then
    log_pass "request-body validation (Field/Schema/422 error responses)"
else
    log_fail "request-body validation (Field/Schema/422 error responses)"
    cat /tmp/nova_validation_test.log
fi

# ---------------------------------------------------------------------------
# 33. Package facade (src/nova/__init__.mojo re-exports + import propagation)
# ---------------------------------------------------------------------------
echo ""
echo "--- 33. Package facade (from nova import ... top-level re-exports) ---"

if nova_run "$SCRIPT_DIR/test_package_facade.mojo" 2>&1 | tee /tmp/nova_facade_test.log; then
    log_pass "package facade (top-level re-exports + Field alias + Nova/TestClient)"
else
    log_fail "package facade (top-level re-exports + Field alias + Nova/TestClient)"
    cat /tmp/nova_facade_test.log
fi

# ---------------------------------------------------------------------------
# 34. Background Tasks (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 34. Background Tasks ---"

if nova_run "$SCRIPT_DIR/test_background_tasks.mojo" 2>&1 | tee /tmp/nova_bg_tasks_test.log; then
    log_pass "background tasks"
else
    log_fail "background tasks"
    cat /tmp/nova_bg_tasks_test.log
fi

# ---------------------------------------------------------------------------
# 35. Event Bus (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 35. Event Bus ---"

if nova_run "$SCRIPT_DIR/test_event_bus.mojo" 2>&1 | tee /tmp/nova_event_bus_test.log; then
    log_pass "event bus"
else
    log_fail "event bus"
    cat /tmp/nova_event_bus_test.log
fi

# ---------------------------------------------------------------------------
# 36. Security (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 36. Security ---"

if nova_run "$SCRIPT_DIR/test_security.mojo" 2>&1 | tee /tmp/nova_security_test.log; then
    log_pass "security (CSRF + headers)"
else
    log_fail "security (CSRF + headers)"
    cat /tmp/nova_security_test.log
fi

# ---------------------------------------------------------------------------
# 37. Response Cache (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 37. Response Cache ---"

if nova_run "$SCRIPT_DIR/test_response_cache.mojo" 2>&1 | tee /tmp/nova_cache_test.log; then
    log_pass "response cache"
else
    log_fail "response cache"
    cat /tmp/nova_cache_test.log
fi

# ---------------------------------------------------------------------------
# 38. API Versioning (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 38. API Versioning ---"

if nova_run "$SCRIPT_DIR/test_api_versioning.mojo" 2>&1 | tee /tmp/nova_api_ver_test.log; then
    log_pass "API versioning"
else
    log_fail "API versioning"
    cat /tmp/nova_api_ver_test.log
fi

# ---------------------------------------------------------------------------
# 39. Hot Reload (Phase 2: 生产增强)
# ---------------------------------------------------------------------------
echo ""
echo "--- 39. Hot Reload ---"

if nova_run "$SCRIPT_DIR/test_hot_reload.mojo" 2>&1 | tee /tmp/nova_hot_reload_test.log; then
    log_pass "hot reload"
else
    log_fail "hot reload"
    cat /tmp/nova_hot_reload_test.log
fi

# ---------------------------------------------------------------------------
# 40. Migration V2 (Phase 3: 开发者体验)
# ---------------------------------------------------------------------------
echo ""
echo "--- 40. Migration V2 ---"

if nova_run "$SCRIPT_DIR/test_migration_v2.mojo" 2>&1 | tee /tmp/nova_mig_v2_test.log; then
    log_pass "migration v2"
else
    log_fail "migration v2"
    cat /tmp/nova_mig_v2_test.log
fi

# ---------------------------------------------------------------------------
# 41. DevTools (Phase 3: 开发者体验)
# ---------------------------------------------------------------------------
echo ""
echo "--- 41. DevTools ---"

if nova_run "$SCRIPT_DIR/test_devtools.mojo" 2>&1 | tee /tmp/nova_devtools_test.log; then
    log_pass "devtools"
else
    log_fail "devtools"
    cat /tmp/nova_devtools_test.log
fi

# ---------------------------------------------------------------------------
# 42. GraphQL (Phase 3: 开发者体验)
# ---------------------------------------------------------------------------
echo ""
echo "--- 42. GraphQL ---"

if nova_run "$SCRIPT_DIR/test_graphql.mojo" 2>&1 | tee /tmp/nova_graphql_test.log; then
    log_pass "graphql"
else
    log_fail "graphql"
    cat /tmp/nova_graphql_test.log
fi

# ---------------------------------------------------------------------------
# 43. A2A Protocol (Phase 3: 开发者体验)
# ---------------------------------------------------------------------------
echo ""
echo "--- 43. A2A Protocol ---"

if nova_run "$SCRIPT_DIR/test_a2a.mojo" 2>&1 | tee /tmp/nova_a2a_test.log; then
    log_pass "A2A protocol"
else
    log_fail "A2A protocol"
    cat /tmp/nova_a2a_test.log
fi

# ---------------------------------------------------------------------------
# 44. Observability (升华方向四: Metrics / Health / 结构化日志)
# ---------------------------------------------------------------------------
echo ""
echo "--- 44. Observability ---"

if nova_run "$SCRIPT_DIR/test_observability.mojo" 2>&1 | tee /tmp/nova_observability_test.log; then
    log_pass "observability (metrics + health + structured logs)"
else
    log_fail "observability (metrics + health + structured logs)"
    cat /tmp/nova_observability_test.log
fi

# ---------------------------------------------------------------------------
# 45. MCP Client (升华方向一: Agent 协议栈 — 消费外部 MCP Server)
# ---------------------------------------------------------------------------
echo ""
echo "--- 45. MCP Client ---"

# timeout 保护: test_call_tool_with_pool(flare with_pool keep-alive)曾挂起。
# 代理必须清空: flare 不识别 CIDR 形式的 no_proxy,走代理会退化为
# Connection: close(每 RPC 新连接),池化复用断言(maxPerConn >= 5)无法成立。
# 陷阱二:nova_run 是**函数**。`timeout N nova_run …` 与 `env VAR=… nova_run …`
# 都不成立——两者都去找同名可执行文件,然后 `env: 'nova_run': No such file or
# directory`。旧形态 `timeout 120 env … <命令>` 之所以能跑,是因为那时命令是
# pixi(真实可执行文件),赋值的陷阱也在于此:coreutils 会把紧跟 `timeout` 的
# 首个赋值当命令名(timeout: failed to run command 'HTTP_PROXY='),该节 0.13.0
# 曾以这种形态合入且从未在全量中真实通过(3deae69 修了一半)。现在:超时交给
# nova_run 自己的 TEST_TIMEOUT,清空代理放进子 shell 再 export —— 既不触发
# coreutils 的解析,也不会把这些空 *_PROXY 泄漏给后续段落。
if (
    export HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy=""
    export NO_PROXY="" no_proxy=""
    TEST_TIMEOUT=120 nova_run "$SCRIPT_DIR/test_mcp_client.mojo" 2>&1 | tee /tmp/nova_mcp_client_test.log
); then
    log_pass "MCP client (handshake + tools + resources + SSE)"
else
    log_fail "MCP client (handshake + tools + resources + SSE)"
    cat /tmp/nova_mcp_client_test.log
fi

# ---------------------------------------------------------------------------
# 46. Agent Orchestration Engine (升华方向一: LLM 工具调用循环 + MCP 执行)
# ---------------------------------------------------------------------------
echo ""
echo "--- 46. Agent Orchestration Engine ---"

if nova_run "$SCRIPT_DIR/test_agent.mojo" 2>&1 | tee /tmp/nova_agent_test.log; then
    log_pass "agent (LLM tool-calling loop over MCP tools)"
else
    log_fail "agent (LLM tool-calling loop over MCP tools)"
    cat /tmp/nova_agent_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_approval.mojo" 2>&1 | tee /tmp/nova_agent_approval_test.log; then
    log_pass "agent-approval (HITL gate / approve-reject-status over TestClient)"
else
    log_fail "agent-approval (HITL gate / approve-reject-status over TestClient)"
    cat /tmp/nova_agent_approval_test.log
fi
rm -f /tmp/nova_agent_approval_test.log

if nova_run "$SCRIPT_DIR/test_agent_events.mojo" 2>&1 | tee /tmp/nova_agent_events_test.log; then
    log_pass "agent-events (SSE frame / history / fan-out / slow-consumer / token gate)"
else
    log_fail "agent-events (SSE frame / history / fan-out / slow-consumer / token gate)"
    cat /tmp/nova_agent_events_test.log
fi
rm -f /tmp/nova_agent_events_test.log

if nova_run "$SCRIPT_DIR/test_engine_loop.mojo" 2>&1 | tee /tmp/nova_engine_loop_test.log; then
    log_pass "engine-loop (token estimate / failover / vendor preset fill)"
else
    log_fail "engine-loop (token estimate / failover / vendor preset fill)"
    cat /tmp/nova_engine_loop_test.log
fi
rm -f /tmp/nova_engine_loop_test.log

if nova_run "$SCRIPT_DIR/test_core_datetime.mojo" 2>&1 | tee /tmp/nova_datetime_test.log; then
    log_pass "core-datetime (ISO-8601 anchors / calendar validation / diff / roundtrip)"
else
    log_fail "core-datetime (ISO-8601 anchors / calendar validation / diff / roundtrip)"
    cat /tmp/nova_datetime_test.log
fi
rm -f /tmp/nova_datetime_test.log

if nova_run "$SCRIPT_DIR/test_routing_raw.mojo" 2>&1 | tee /tmp/nova_routing_raw_test.log; then
    log_pass "routing-raw (key/lookup/methods_for + admission gate)"
else
    log_fail "routing-raw (key/lookup/methods_for + admission gate)"
    cat /tmp/nova_routing_raw_test.log
fi
rm -f /tmp/nova_routing_raw_test.log

if nova_run "$SCRIPT_DIR/test_session_store.mojo" 2>&1 | tee /tmp/nova_session_store_test.log; then
    log_pass "session-store (payload roundtrip / TTL expiry / sweep / addr parser)"
else
    log_fail "session-store (payload roundtrip / TTL expiry / sweep / addr parser)"
    cat /tmp/nova_session_store_test.log
fi
rm -f /tmp/nova_session_store_test.log

if nova_run "$SCRIPT_DIR/test_http_auth.mojo" 2>&1 | tee /tmp/nova_http_auth_test.log; then
    log_pass "http-auth (ApiKeyAuth no-op semantics / apply replaces / Bearer+Basic)"
else
    log_fail "http-auth (ApiKeyAuth no-op semantics / apply replaces / Bearer+Basic)"
    cat /tmp/nova_http_auth_test.log
fi
rm -f /tmp/nova_http_auth_test.log

if nova_run "$SCRIPT_DIR/test_agent_http.mojo" 2>&1 | tee /tmp/nova_agent_http_test.log; then
    log_pass "agent-http (POST /agent endpoint over TestClient)"
else
    log_fail "agent-http (POST /agent endpoint over TestClient)"
    cat /tmp/nova_agent_http_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_as_tool.mojo" 2>&1 | tee /tmp/nova_agent_as_tool_test.log; then
    log_pass "agent-as-tool (Agent-as-MCP-tool + Agent-as-A2A-skill + MCP OAuth PKCE + rate limit)"
else
    log_fail "agent-as-tool (Agent-as-MCP-tool + Agent-as-A2A-skill + MCP OAuth PKCE + rate limit)"
    cat /tmp/nova_agent_as_tool_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_hitl.mojo" 2>&1 | tee /tmp/nova_agent_hitl_test.log; then
    log_pass "agent-hitl (approval lifecycle over POST /agent)"
else
    log_fail "agent-hitl (approval lifecycle over POST /agent)"
    cat /tmp/nova_agent_hitl_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_persist.mojo" 2>&1 | tee /tmp/nova_agent_persist_test.log; then
    log_pass "agent-persist (SQLite durability: approvals/tasks/SSE history)"
else
    log_fail "agent-persist (SQLite durability: approvals/tasks/SSE history)"
    cat /tmp/nova_agent_persist_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_state_cell.mojo" 2>&1 | tee /tmp/nova_agent_state_cell_test.log; then
    log_pass "agent-state-cell (approval-table bound, SSE history cap, scan semantics)"
else
    log_fail "agent-state-cell (approval-table bound, SSE history cap, scan semantics)"
    cat /tmp/nova_agent_state_cell_test.log
fi

if nova_run "$SCRIPT_DIR/test_agent_parallel.mojo" 2>&1 | tee /tmp/nova_agent_parallel_test.log; then
    log_pass "agent-parallel (parallel MCP fan-out: Bearer auth, https branch, order)"
else
    log_fail "agent-parallel (parallel MCP fan-out: Bearer auth, https branch, order)"
    cat /tmp/nova_agent_parallel_test.log
fi

# ---------------------------------------------------------------------------
# 47. Minimal Entry Contract (requires running server)
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 47. Minimal Entry Contract ---"

    # Rebuild if any source file is newer than the binary.
    # The simple timestamp check on main.mojo doesn't catch changes
    # in imported modules (auth.mojo, models.mojo, etc.).
    if [ ! -f "$PROJECT_ROOT/nova" ] || find "$PROJECT_ROOT/src" -name "*.mojo" -newer "$PROJECT_ROOT/nova" 2>/dev/null | grep -q .; then
        echo "Building Nova server (source changes detected)..."
        if ! nova_build "$PROJECT_ROOT/src/main.mojo" "$PROJECT_ROOT/nova" 2>&1; then
            log_fail "server build"
        fi
    fi

    # Clean database to ensure a fresh state for each test run.
    # Without this, stale rows from a previous crashed run can
    # cause duplicate-email errors (409 → 500) and login failures.
    rm -f "$PROJECT_ROOT/nova.db" "$PROJECT_ROOT/nova.db-shm" "$PROJECT_ROOT/nova.db-wal"

    # Fail fast BEFORE starting: a stale Nova on :8080 would answer the
    # health probe and silently corrupt results. Checking after launch is
    # racy — a fast-booting server makes the /dev/tcp probe connect to
    # itself and falsely report the port occupied.
    if ! check_port_free; then
        log_fail "server startup"
        exit 2
    fi

    # Start server in background.
    # LD_LIBRARY_PATH includes the pixi environment so libflare_tls.so
    # and other shared libraries are found at runtime.
    echo "Starting Nova server (single-process)..."
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    PYTHONPATH="$PROJECT_ROOT/../mojo-bcrypt:${PYTHONPATH:-}" \
        "$PROJECT_ROOT/nova" > /tmp/nova_server_test.log 2>&1 &
    SERVER_PID=$!

    # Wait for the /health liveness payload (the only readiness contract).
    if ! wait_for_nova "$SERVER_PID" /tmp/nova_server_test.log "Server"; then
        log_fail "server startup"
        exit 2
    fi

    # Minimal entry contract: the kernel ships a minimal demo entry
    # (GET / + GET /health only). The full API integration suite
    # (tests/test_api.py — demo routes) moved to the nova-demo repo
    # (run there via `pixi run api-test`).
    code=$(curl -s -o /dev/null -w "%{http_code}" "$NOVA_HEALTH_URL")
    [ "$code" = "200" ] || { log_fail "minimal entry /health contract"; exit 2; }
    body=$(curl -s "$NOVA_HEALTH_URL")
    echo "$body" | grep -q '"status":"ok"' || { log_fail "minimal entry /health payload"; exit 2; }
    code=$(curl -s -o /dev/null -w "%{http_code}" "${NOVA_HEALTH_URL%/health}/")
    [ "$code" = "200" ] || { log_fail "minimal entry / contract"; exit 2; }
    echo "Minimal entry contract ok (/, /health)"

    # Kill server
    echo "Stopping server..."
    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
else
    log_skip "API integration tests (--no-api)"
fi

# ---------------------------------------------------------------------------
# 48. A2A Client (升华方向一: Agent 间协作 — 消费远程 A2A Agent)
# ---------------------------------------------------------------------------
echo ""
echo "--- 48. A2A Client ---"

if nova_run "$SCRIPT_DIR/test_a2a_client.mojo" 2>&1 | tee /tmp/nova_a2a_client_test.log; then
    log_pass "A2A client (card + tasks + messages + artifacts)"
else
    log_fail "A2A client (card + tasks + messages + artifacts)"
    cat /tmp/nova_a2a_client_test.log
fi

# ---------------------------------------------------------------------------
# 49. Agent Peer Routing (升华方向一: 多 Agent 协作 — 子任务路由给 peer)
# ---------------------------------------------------------------------------
echo ""
echo "--- 49. Agent Peer Routing ---"

if nova_run "$SCRIPT_DIR/test_agent_peers.mojo" 2>&1 | tee /tmp/nova_agent_peers_test.log; then
    log_pass "agent-peers (call_agent tool routes subtasks to peer agents)"
else
    log_fail "agent-peers (call_agent tool routes subtasks to peer agents)"
    cat /tmp/nova_agent_peers_test.log
fi

# ---------------------------------------------------------------------------
# 50. Agent Pipeline Orchestration (升华方向一: 声明式多步骤工作流)
# ---------------------------------------------------------------------------
echo ""
echo "--- 50. Agent Pipeline Orchestration ---"

if nova_run "$SCRIPT_DIR/test_agent_pipeline.mojo" 2>&1 | tee /tmp/nova_agent_pipeline_test.log; then
    log_pass "agent-pipeline (sequential + parallel groups + output recording)"
else
    log_fail "agent-pipeline (sequential + parallel groups + output recording)"
    cat /tmp/nova_agent_pipeline_test.log
fi

# ---------------------------------------------------------------------------
# 51. Agent Pipeline HTTP (升华方向一: /agent/pipeline 后台运行 + 持久化)
# ---------------------------------------------------------------------------
echo ""
echo "--- 51. Agent Pipeline HTTP ---"

if nova_run "$SCRIPT_DIR/test_agent_pipeline_http.mojo" 2>&1 | tee /tmp/nova_agent_pipeline_http_test.log; then
    log_pass "agent-pipeline-http (register_pipeline + background runs + persistence)"
else
    log_fail "agent-pipeline-http (register_pipeline + background runs + persistence)"
    cat /tmp/nova_agent_pipeline_http_test.log
fi

# ---------------------------------------------------------------------------
# 52. Multi-Agent Orchestration (升华方向一: 任务分解 → 并行执行 → 聚合)
# ---------------------------------------------------------------------------
echo ""
echo "--- 52. Multi-Agent Orchestration ---"

if nova_run "$SCRIPT_DIR/test_agent_multi.mojo" 2>&1 | tee /tmp/nova_agent_multi_test.log; then
    log_pass "agent-multi (MultiAgentOrchestrator decompose + parallel + aggregate)"
else
    log_fail "agent-multi (MultiAgentOrchestrator decompose + parallel + aggregate)"
    cat /tmp/nova_agent_multi_test.log
fi

# ---------------------------------------------------------------------------
# 53. HTTPS/TLS (PLAN.md #14 — Nova.run(ssl_certfile=..., ssl_keyfile=...))
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 53. HTTPS/TLS (self-signed cert + TLS client) ---"

    # Throwaway self-signed certificate for the test server.
    if ! openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout /tmp/nova_tls_key.pem -out /tmp/nova_tls_cert.pem \
        -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1; then
        log_fail "https cert generation (openssl)"
    fi

    # Build the dedicated HTTPS test server (blocks, so run as a binary).
    if ! nova_build "$SCRIPT_DIR/https_server.mojo" /tmp/nova_https_test 2>&1; then
        log_fail "https server build"
    fi

    # Start it over TLS on 127.0.0.1:8443.
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
        /tmp/nova_https_test > /tmp/nova_https_server.log 2>&1 &
    SERVER_PID=$!

    # Wait for a TLS request to succeed (readiness probe).
    for i in $(seq 1 20); do
        if python3 -c "
import http.client, ssl
c = http.client.HTTPSConnection('127.0.0.1', 8443,
    context=ssl._create_unverified_context(), timeout=2)
c.request('GET', '/')
r = c.getresponse()
assert r.status == 200, r.status
c.close()
" 2>/dev/null; then
            echo "HTTPS server ready (PID $SERVER_PID)"
            break
        fi
        if [ "$i" -eq 20 ]; then
            echo "ERROR: HTTPS server failed to start"
            cat /tmp/nova_https_server.log
            kill $SERVER_PID 2>/dev/null || true
            log_fail "https server startup"
            exit 2
        fi
        sleep 1
    done

    # Run the HTTPS integration tests (HTTP/1.1 + HTTP/2 over the same port).
    if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
       NO_PROXY="" no_proxy="" \
       python3 "$SCRIPT_DIR/test_https.py" 2>&1; then
        log_pass "HTTPS/TLS end-to-end (HTTP/1.1)"
    else
        log_fail "HTTPS/TLS end-to-end (HTTP/1.1)"
    fi

    # HTTP/2 (PLAN.md #15): ALPN negotiates h2 on the same TLS port. The
    # test client is the pure-Python ``h2`` package.
    if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
       NO_PROXY="" no_proxy="" \
       python3 -c "import h2" 2>/dev/null; then
        if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
           NO_PROXY="" no_proxy="" \
           python3 "$SCRIPT_DIR/test_h2.py" 2>&1; then
            log_pass "HTTP/2 end-to-end (ALPN h2)"
        else
            log_fail "HTTP/2 end-to-end (ALPN h2)"
        fi
    else
        log_skip "HTTP/2 end-to-end (python 'h2' package not installed)"
    fi

    # ── HTTP/2 interop with third-party stacks (2026-11-05) ──
    # The python ``h2`` client above is written by the same author as the
    # server, so a shared misreading of RFC 9113 stays invisible to both.
    # These clients are independent implementations: curl (libcurl/nghttp2)
    # and nghttp (the nghttp2 reference client). Both are optional — a
    # machine without them skips rather than fails.
    #
    # The last case *was* a known gap (2026-11-05, closed with flare 0.4.1):
    # HEADERS carrying the PRIORITY flag (RFC 7540 §6.2 — nghttp2's default
    # framing for a request with a body) killed the connection because the
    # released flare 0.3.1 package decoded the 5-byte priority prefix as
    # HPACK ("hpack: index 0"). The SKIP branch below is kept as a safety
    # net for regression bisects against old flare builds; it flips to
    # PASS by itself on fixed dependencies.
    if command -v curl >/dev/null 2>&1 && curl --version 2>/dev/null | grep -q HTTP2; then
        CURL_GET=$(curl -sk --http2 --noproxy '*' -w '\n__%{http_code} %{http_version}' \
            https://127.0.0.1:8443/ 2>/dev/null || true)
        if printf '%s' "$CURL_GET" | grep -q "Hello, Nova!" \
           && printf '%s' "$CURL_GET" | grep -q "__200 2"; then
            log_pass "h2 interop: curl GET / over ALPN h2 (:status 200, body intact)"
        else
            log_fail "h2 interop: curl GET / over ALPN h2"
            printf '%s\n' "$CURL_GET" | head -4
        fi

        CURL_POST=$(curl -sk --http2 --noproxy '*' \
            -d '{"ping":1}' -H 'Content-Type: application/json' \
            -w '\n__%{http_code} %{http_version}' \
            https://127.0.0.1:8443/echo 2>/dev/null || true)
        if printf '%s' "$CURL_POST" | grep -q '"length": 10' \
           && printf '%s' "$CURL_POST" | grep -q "__200 2"; then
            log_pass "h2 interop: curl POST /echo (request DATA frame, body length echoed)"
        else
            log_fail "h2 interop: curl POST /echo"
            printf '%s\n' "$CURL_POST" | head -4
        fi

        # Same port, downgraded by ALPN: HTTP/1.1 must still work.
        CURL_H1=$(curl -sk --http1.1 --noproxy '*' -w '\n__%{http_code} %{http_version}' \
            https://127.0.0.1:8443/ 2>/dev/null || true)
        if printf '%s' "$CURL_H1" | grep -q "__200 1.1"; then
            log_pass "h2 interop: HTTP/1.1 still negotiates on the same TLS port"
        else
            log_fail "h2 interop: HTTP/1.1 fallback on the h2 port"
        fi
    else
        log_skip "h2 interop: curl (no HTTP/2 support in this curl)"
    fi

    NGHTTP_BIN=$(command -v nghttp 2>/dev/null || true)
    if [ -n "$NGHTTP_BIN" ]; then
        NG_GET=$("$NGHTTP_BIN" -v --no-verify-peer -t 8 https://127.0.0.1:8443/ 2>&1 || true)
        if printf '%s' "$NG_GET" | grep -q ":status: 200" \
           && printf '%s' "$NG_GET" | grep -q "Hello, Nova!"; then
            log_pass "h2 interop: nghttp (reference client) GET / (h2 negotiated, :status 200)"
        else
            log_fail "h2 interop: nghttp GET /"
            printf '%s\n' "$NG_GET" | tail -5
        fi

        NG_POST=$(printf '{"ping":1}' | "$NGHTTP_BIN" --no-verify-peer -t 6 -d - \
            https://127.0.0.1:8443/echo 2>&1 || true)
        if printf '%s' "$NG_POST" | grep -q '"length": 10'; then
            log_pass "h2 interop: nghttp POST /echo (PRIORITY-flagged HEADERS + DATA)"
        elif printf '%s' "$NG_POST" | grep -q "not processed"; then
            log_skip "h2 interop: nghttp POST (known gap — flare ≤0.3.1 decoded the PRIORITY prefix as HPACK; fixed since flare 0.4.1 — check the pinned dependency)"
        else
            log_fail "h2 interop: nghttp POST /echo"
            printf '%s\n' "$NG_POST" | tail -5
        fi
    else
        log_skip "h2 interop: nghttp (reference client not installed)"
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
    rm -f /tmp/nova_https_test /tmp/nova_tls_cert.pem /tmp/nova_tls_key.pem
else
    log_skip "HTTPS/TLS end-to-end (--no-api)"
fi

# ---------------------------------------------------------------------------
# 54. LLM Extra Providers (升华方向三: 多厂商 Provider + Token 估算 + 成本追踪 + Fallback)
# ---------------------------------------------------------------------------
echo ""
echo "--- 54. LLM Extra Providers (multi-vendor + cost + fallback) ---"

if nova_run "$SCRIPT_DIR/test_llm_extra.mojo" 2>&1 | tee /tmp/nova_llm_extra_test.log; then
    log_pass "llm-extra (multi-vendor providers + token estimation + cost ledger + fallback)"
else
    log_fail "llm-extra (multi-vendor providers + token estimation + cost ledger + fallback)"
    cat /tmp/nova_llm_extra_test.log
fi

# ---------------------------------------------------------------------------
# 55. Benchmark Regression
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 55. Benchmark Regression ---"

    # Build if needed
    if [ ! -f "$PROJECT_ROOT/nova" ]; then
        nova_build "$PROJECT_ROOT/src/main.mojo" "$PROJECT_ROOT/nova"
    fi

    # Fail fast before starting the 4-worker master: a stale server on
    # :8080 would answer the health probe and skew benchmark numbers.
    if ! check_port_free; then
        log_fail "benchmark server startup"
        exit 2
    fi

    # Start server with 4 workers for benchmark
    echo "Starting Nova (--workers 4) for benchmark..."
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    PYTHONPATH="$PROJECT_ROOT/../mojo-bcrypt:${PYTHONPATH:-}" \
        "$PROJECT_ROOT/nova" --workers 4 > /tmp/nova_bench.log 2>&1 &
    SERVER_PID=$!

    # 4-worker master: same liveness contract as the single-process section.
    if ! wait_for_nova "$SERVER_PID" /tmp/nova_bench.log "Benchmark server"; then
        log_fail "benchmark server startup"
        exit 2
    fi

    # Raw-connect smoke gate. Median-of-3 with a 1000-req warmup filters
    # transient load spikes (benchmark section is load-sensitive: under
    # heavy system load single-shot QPS can drop close to the old 8k bar).
    # Record a baseline in a quiet period (python3 tests/bench.py --baseline)
    # to also enable the relative 30%-drop hard gate.
    if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
       NO_PROXY="" no_proxy="" \
       python3 "$SCRIPT_DIR/bench.py" --requests 10000 --concurrency 100 \
           --min-qps 5000 --samples 5 --warmup 1000; then
        log_pass "benchmark regression"
    else
        log_fail "benchmark regression"
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
else
    log_skip "benchmark regression (--no-api)"
fi

# ---------------------------------------------------------------------------
# 56. OTLP Export (Zero-SDK OTLP/HTTP exporter: payload + mock collector)
# ---------------------------------------------------------------------------
echo ""
echo "--- 56. OTLP Export (zero-SDK OTLP/HTTP exporter) ---"

if nova_run "$SCRIPT_DIR/test_otlp.mojo" 2>&1 | tee /tmp/nova_otlp_test.log; then
    log_pass "otlp-export (OTLP/HTTP+JSON payload + mock collector + async)"
else
    log_fail "otlp-export (OTLP/HTTP+JSON payload + mock collector + async)"
    cat /tmp/nova_otlp_test.log
fi

# ---------------------------------------------------------------------------
# 57. AsyncEngine (asyncpg) — skips when no asyncpg / no reachable PG
# ---------------------------------------------------------------------------
echo ""
echo "--- 57. AsyncEngine (asyncpg-backed async ORM) ---"

if nova_run "$SCRIPT_DIR/test_async_orm.mojo" 2>&1 | tee /tmp/nova_async_orm_test.log; then
    if grep -q "SKIP:" /tmp/nova_async_orm_test.log; then
        log_skip "async-orm (asyncpg or PostgreSQL unavailable)"
    else
        log_pass "async-orm (AsyncEngine CRUD + transactions against real PG)"
    fi
else
    log_fail "async-orm (AsyncEngine CRUD + transactions)"
    cat /tmp/nova_async_orm_test.log
fi

# ---------------------------------------------------------------------------
# 58. Concurrent — blocking-offload thread pool (P0-1)
# ---------------------------------------------------------------------------
echo ""
echo "--- 58. Concurrent (blocking-offload pool) ---"

if nova_run "$SCRIPT_DIR/test_concurrent.mojo" 2>&1 | tee /tmp/nova_concurrent_test.log; then
    log_pass "concurrent (run_blocking pool + cancellation)"
else
    log_fail "concurrent (run_blocking pool + cancellation)"
    cat /tmp/nova_concurrent_test.log
fi

# ---------------------------------------------------------------------------
# 59. Cross-process event bus (P0-2: UDP-multicast fan-out)
# ---------------------------------------------------------------------------
echo ""
echo "--- 59. Cross-Process Event Bus ---"

if nova_run "$SCRIPT_DIR/test_event_bus_cross_process.mojo" 2>&1 | tee /tmp/nova_xbus_test.log; then
    log_pass "cross-process event bus (UDP multicast fan-out)"
else
    log_fail "cross-process event bus (UDP multicast fan-out)"
    cat /tmp/nova_xbus_test.log
fi

# ---------------------------------------------------------------------------
# 60. Cron/interval scheduler (P0-3)
# ---------------------------------------------------------------------------
echo ""
echo "--- 60. Task Scheduler (cron + interval) ---"

if nova_run "$SCRIPT_DIR/test_task_scheduler.mojo" 2>&1 | tee /tmp/nova_sched_test.log; then
    log_pass "task scheduler (cron/interval jobs)"
else
    log_fail "task scheduler (cron/interval jobs)"
    cat /tmp/nova_sched_test.log
fi

# ---------------------------------------------------------------------------
# 61. SSE Last-Event-ID resumption (P1-1)
# ---------------------------------------------------------------------------
echo ""
echo "--- 61. SSE Replay (Last-Event-ID) ---"

if nova_run "$SCRIPT_DIR/test_sse_replay.mojo" 2>&1 | tee /tmp/nova_sse_replay_test.log; then
    log_pass "sse-replay (Last-Event-ID resumption + bounded buffer)"
else
    log_fail "sse-replay (Last-Event-ID resumption + bounded buffer)"
    cat /tmp/nova_sse_replay_test.log
fi

# ---------------------------------------------------------------------------
# 62. WSGI/ASGI gateway (P1-2)
# ---------------------------------------------------------------------------
echo ""
echo "--- 62. WSGI/ASGI Gateway ---"

if nova_run "$SCRIPT_DIR/test_gateway_wsgi_asgi.mojo" 2>&1 | tee /tmp/nova_gateway_test.log; then
    log_pass "wsgi-asgi gateway (PEP 3333 + ASGI 3.0 bridges)"
else
    log_fail "wsgi-asgi gateway (PEP 3333 + ASGI 3.0 bridges)"
    cat /tmp/nova_gateway_test.log
fi

# ---------------------------------------------------------------------------
# 63. SQLite FFI driver (P1-3) — JIT cannot resolve libsqlite3, must build
# ---------------------------------------------------------------------------
echo ""
echo "--- 63. SQLite FFI Driver (pure-Mojo bind loop) ---"

if nova_build "$SCRIPT_DIR/test_sqlite_ffi.mojo" /tmp/nova_sqlite_ffi_test -I /home/rontom/mojo_project/flare/src -Xlinker -lsqlite3 2>&1; then
    if /tmp/nova_sqlite_ffi_test 2>&1 | tee /tmp/nova_sqlite_ffi_test.log; then
        log_pass "sqlite-ffi (CRUD/types/executemany fast path/transactions)"
    else
        log_fail "sqlite-ffi (CRUD/types/executemany fast path/transactions)"
        cat /tmp/nova_sqlite_ffi_test.log
    fi
else
    log_fail "sqlite-ffi build (mojo build -Xlinker -lsqlite3)"
fi

# ---------------------------------------------------------------------------
# 64. Datastar SSE-driven hypermedia (P2) — nova.datastar
# ---------------------------------------------------------------------------
echo ""
echo "--- 64. Datastar SSE-driven hypermedia (patch-elements/patch-signals) ---"

if nova_run "$SCRIPT_DIR/test_datastar.mojo" 2>&1 \
    | tee /tmp/nova_datastar_test.log; then
    log_pass "datastar (frames/multiline/remove/signals/channel)"
else
    log_fail "datastar (frames/multiline/remove/signals/channel)"
    cat /tmp/nova_datastar_test.log
fi

# ---------------------------------------------------------------------------
# 65. HTTP/3 over QUIC (P2-2 — Nova.run(http3=True)) — background-thread
#     QUIC reactor sharing the NovaAppHandler with the TCP listener
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 65. HTTP/3 (QUIC) end-to-end (flare native H3 client) ---"

    # HTTP/3 needs a CA-signed certificate with a SAN: the self-signed
    # throwaway from section 53 cannot be a CA (rustls rejects
    # CaUsedAsEndEntity). Build a throwaway test CA + server cert.
    rm -f /tmp/nova_h3_ca.pem /tmp/nova_h3_cert.pem /tmp/nova_h3_key.pem
    if ! openssl genrsa -out /tmp/nova_h3_ca_key.pem 2048 >/dev/null 2>&1 ||
       ! openssl req -new -key /tmp/nova_h3_ca_key.pem \
           -out /tmp/nova_h3_ca.csr -subj "/CN=nova-h3-test-ca" >/dev/null 2>&1 ||
       ! printf "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n" \
           > /tmp/nova_h3_ca_ext.cnf ||
       ! openssl x509 -req -in /tmp/nova_h3_ca.csr -signkey /tmp/nova_h3_ca_key.pem \
           -days 1 -extfile /tmp/nova_h3_ca_ext.cnf -out /tmp/nova_h3_ca.pem >/dev/null 2>&1 ||
       ! openssl genrsa -out /tmp/nova_h3_key.pem 2048 >/dev/null 2>&1 ||
       ! openssl req -new -key /tmp/nova_h3_key.pem \
           -out /tmp/nova_h3.csr -subj "/CN=127.0.0.1" >/dev/null 2>&1 ||
       ! printf "basicConstraints=CA:FALSE\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n" \
           > /tmp/nova_h3_ext.cnf ||
       ! openssl x509 -req -in /tmp/nova_h3.csr -CA /tmp/nova_h3_ca.pem \
           -CAkey /tmp/nova_h3_ca_key.pem -CAcreateserial -days 1 \
           -extfile /tmp/nova_h3_ext.cnf -out /tmp/nova_h3_cert.pem >/dev/null 2>&1; then
        log_fail "http3 cert generation (openssl CA + SAN)"
    fi

    # Build the dedicated HTTP/3 test server (blocks, so run as a binary).
    # libpython must be linked so the H3 pthread can take the GIL
    # (PyGILState_Ensure) before touching Python objects.
    if ! nova_build "$SCRIPT_DIR/h3_server.mojo" /tmp/nova_h3_test 2>&1; then
        log_fail "http3 server build"
    fi

    # Start it: HTTPS on TCP 8443 + QUIC on UDP 8443, sharing one handler.
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default" \
        /tmp/nova_h3_test > /tmp/nova_h3_server.log 2>&1 &
    SERVER_PID=$!

    # Wait for the TCP/TLS side to be ready (readiness probe).
    for i in $(seq 1 20); do
        if python3 -c "
import http.client, ssl
c = http.client.HTTPSConnection('127.0.0.1', 8443,
    context=ssl._create_unverified_context(), timeout=2)
c.request('GET', '/')
r = c.getresponse()
assert r.status == 200, r.status
c.close()
" 2>/dev/null; then
            echo "HTTP/3 server ready (PID $SERVER_PID)"
            break
        fi
        if [ "$i" -eq 20 ]; then
            echo "ERROR: HTTP/3 server failed to start"
            cat /tmp/nova_h3_server.log
            kill $SERVER_PID 2>/dev/null || true
            log_fail "http3 server startup"
            exit 2
        fi
        sleep 1
    done

    # Run the HTTP/3 integration test: flare's native H3 client with
    # REQUIRED CA verification, plus a TCP/TLS re-check on the shared
    # handler (proving both transports serve through one app handler).
    # -I src required: test imports nova.http (which forwards flare.http).
    if LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
       CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default" \
       nova_run "$SCRIPT_DIR/test_h3.mojo" 2>&1 \
       | tee /tmp/nova_h3_test.log; then
        log_pass "http3 end-to-end (QUIC GET/POST/404 + shared TCP handler)"
    else
        log_fail "http3 end-to-end (QUIC GET/POST/404 + shared TCP handler)"
        cat /tmp/nova_h3_test.log
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
    rm -f /tmp/nova_h3_test /tmp/nova_h3_ca.pem /tmp/nova_h3_cert.pem \
        /tmp/nova_h3_key.pem /tmp/nova_h3_ca_key.pem /tmp/nova_h3_ca.csr \
        /tmp/nova_h3_ca_ext.cnf /tmp/nova_h3.csr /tmp/nova_h3_ext.cnf
else
    log_skip "http3 end-to-end (--no-api)"
fi

# ---------------------------------------------------------------------------
# 66. Redis task-queue broker + dead-letter queue (P2) — needs redis-server
#     from the pixi env; runs on a private port (default 6399) so it never
#     touches a system redis.
# ---------------------------------------------------------------------------
echo ""
echo "--- 66. Redis broker / dead-letter queue (BRPOP + DLQ) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_redis_broker.mojo" 2>&1 \
    | tee /tmp/nova_redis_test.log; then
    log_pass "redis broker (ping/setget/enqueue/consume/FIFO/retry/DLQ/flush)"
else
    log_fail "redis broker (ping/setget/enqueue/consume/FIFO/retry/DLQ/flush)"
    cat /tmp/nova_redis_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 66b. Task execution history (nova.tasks.history) — same private redis-server
#      as 66/67; TaskHistory reuses only plain RedisClient commands, so no
#      RESP extension is exercised here.
# ---------------------------------------------------------------------------
echo ""
echo "--- 66b. Task execution history (TaskHistory records + status query) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_redis_history.mojo" 2>&1 \
    | tee /tmp/nova_redis_history_test.log; then
    log_pass "task history (started/succeeded/failed/query/count/pagination/clear/worker hook)"
else
    log_fail "task history (started/succeeded/failed/query/count/pagination/clear/worker hook)"
    cat /tmp/nova_redis_history_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 66c. Reliable task queue (reserve → ack) — V2-17 additive half. Same
#      private redis-server pattern as 66/66b.
# ---------------------------------------------------------------------------
echo ""
echo "--- 66c. Reliable queue (reserve/ack/visibility timeout/reclaim/DLQ) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_reliable_queue.mojo" 2>&1 \
    | tee /tmp/nova_reliable_queue_test.log; then
    log_pass "reliable queue (reserve/ack/invisible while in flight/reclaim after timeout/DLQ/flush)"
else
    log_fail "reliable queue (reserve/ack/invisible while in flight/reclaim after timeout/DLQ/flush)"
    cat /tmp/nova_reliable_queue_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 66d. Redis-backed cross-worker event bus (RedisBus) — Pub/Sub fan-out.
#      Same private redis-server pattern as 66c.
# ---------------------------------------------------------------------------
echo ""
echo "--- 66d. RedisBus (Pub/Sub fan-out across workers) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_redis_bus.mojo" 2>&1 \
    | tee /tmp/nova_redis_bus_test.log; then
    log_pass "RedisBus (fan-out to every worker / glob topics / off / raising handler / no replay / bounded poll)"
else
    log_fail "RedisBus (fan-out to every worker / glob topics / off / raising handler / no replay / bounded poll)"
    cat /tmp/nova_redis_bus_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi


# 67. Redis distributed response cache (P2) — same private redis-server as
#     section 66; the backend itself is pure Mojo (RESP over a socket FFI),
#     shared across workers/hosts.
# ---------------------------------------------------------------------------
echo ""
echo "--- 67. Redis distributed response cache (CacheMiddleware.redis) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_redis_cache.mojo" 2>&1 \
    | tee /tmp/nova_redis_cache_test.log; then
    log_pass "redis response cache (roundtrip/ttl/invalidate/clear/304/shared)"
else
    log_fail "redis response cache (roundtrip/ttl/invalidate/clear/304/shared)"
    cat /tmp/nova_redis_cache_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
echo ""
echo "--- 68. DevTools (/__nova__/* endpoints + request-log middleware) ---"

if nova_run "$SCRIPT_DIR/test_devtools.mojo" 2>&1 \
    | tee /tmp/nova_devtools_test.log; then
    log_pass "devtools (register_routes endpoints + install middleware + stats)"
else
    log_fail "devtools (register_routes endpoints + install middleware + stats)"
    cat /tmp/nova_devtools_test.log
fi

# ---------------------------------------------------------------------------
# 69. GraphQL over HTTP (nova.graphql.http: GraphQLHandler at POST /graphql)
# ---------------------------------------------------------------------------
echo ""
echo "--- 69. GraphQL over HTTP ---"

if nova_run "$SCRIPT_DIR/test_graphql_http.mojo" 2>&1 \
    | tee /tmp/nova_graphql_http_test.log; then
    log_pass "graphql over http (query/operationName/mutation/400s/introspection)"
else
    log_fail "graphql over http (query/operationName/mutation/400s/introspection)"
    cat /tmp/nova_graphql_http_test.log
fi

# ---------------------------------------------------------------------------
# 70. Graceful shutdown (SIGTERM/SIGINT drain in-flight requests, exit 0)
# ---------------------------------------------------------------------------
echo ""
echo "--- 70. Graceful Shutdown (drain in-flight on SIGTERM, exit 0) ---"

if nova_build "$SCRIPT_DIR/demo_graceful.mojo" /tmp/nova_graceful_test 2>&1; then
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default" \
        /tmp/nova_graceful_test > /tmp/nova_graceful_server.log 2>&1 &
    SERVER_PID=$!

    # Wait for /health (fast route) to answer 200.
    ready=0
    for i in $(seq 1 20); do
        if curl -s --max-time 2 -o /dev/null -w '%{http_code}' \
            http://127.0.0.1:18080/health 2>/dev/null | grep -q '^200$'; then
            ready=1
            break
        fi
        if [ "$i" -eq 20 ]; then
            echo "ERROR: graceful server failed to start"
            cat /tmp/nova_graceful_server.log
            kill $SERVER_PID 2>/dev/null || true
            log_fail "graceful server startup"
            exit 2
        fi
        sleep 1
    done
    [ "$ready" -eq 1 ]

    # Fire a slow (3s handler) request, SIGTERM mid-flight, and require
    # the in-flight request to complete with 200 while the process exits
    # cleanly (code 0 — the drain works, not the 143 signal death).
    curl -s --max-time 10 -o /tmp/nova_graceful_curl.txt -w '%{http_code}' \
        http://127.0.0.1:18080/ > /tmp/nova_graceful_curl_code.txt &
    CURL_PID=$!
    sleep 2
    kill -TERM $SERVER_PID 2>/dev/null || true

    # Wait for the server to exit on its own (drain budget is 10s).
    server_exited=0
    for i in $(seq 1 15); do
        if ! kill -0 $SERVER_PID 2>/dev/null; then
            server_exited=1
            break
        fi
        sleep 1
    done
    if [ "$server_exited" -eq 0 ]; then
        echo "ERROR: graceful server did not exit after SIGTERM"
        kill -KILL $SERVER_PID 2>/dev/null || true
        server_exited=1
    fi
    wait $SERVER_PID 2>/dev/null
    exit_code=$?

    curl_code=$(cat /tmp/nova_graceful_curl_code.txt 2>/dev/null || echo 000)
    if [ "$curl_code" = "200" ] \
       && [ "$exit_code" = "0" ] \
       && grep -q "graceful shutdown requested" /tmp/nova_graceful_server.log \
       && grep -q "exited cleanly" /tmp/nova_graceful_server.log; then
        log_pass "graceful shutdown (drain in-flight + clean exit 0)"
    else
        log_fail "graceful shutdown (curl=$curl_code exit=$exit_code)"
        cat /tmp/nova_graceful_server.log
        cat /tmp/nova_graceful_curl.txt 2>/dev/null || true
    fi
    rm -f /tmp/nova_graceful_test /tmp/nova_graceful_curl.txt \
        /tmp/nova_graceful_curl_code.txt
else
    log_fail "graceful server build"
fi

# ---------------------------------------------------------------------------
# 71. A2A cross-process e2e (real Nova server + A2AClient over HTTP)
# ---------------------------------------------------------------------------
echo ""
echo "--- 71. A2A cross-process e2e (real Nova server on 18090) ---"

# Kill any stale e2e server from a previous (aborted) run.
pkill -f /tmp/nova_a2a_e2e_app 2>/dev/null || true

if nova_build "$SCRIPT_DIR/nova_a2a_app.mojo" /tmp/nova_a2a_e2e_app 2>&1; then
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default" \
        /tmp/nova_a2a_e2e_app > /tmp/nova_a2a_e2e_server.log 2>&1 &
    SERVER_PID=$!

    if nova_run "$SCRIPT_DIR/test_a2a_e2e.mojo" 2>&1 \
        | tee /tmp/nova_a2a_e2e_test.log; then
        log_pass "a2a cross-process e2e (card/tasks/message/stream/404)"
    else
        log_fail "a2a cross-process e2e"
        cat /tmp/nova_a2a_e2e_server.log
        cat /tmp/nova_a2a_e2e_test.log
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null
    rm -f /tmp/nova_a2a_e2e_app /tmp/nova_a2a_e2e_test.log
else
    log_fail "a2a e2e server build"
fi

echo "--- 72. Server-side sessions (signed cookie + memory/Redis stores) ---"

if nova_run "$SCRIPT_DIR/test_session.mojo" 2>&1 \
    | tee /tmp/nova_session_test.log; then
    log_pass "server-side sessions (signed cookie/persist/destroy/rotate/ttl)"
else
    log_fail "server-side sessions"
    cat /tmp/nova_session_test.log
    exit 3
fi
rm -f /tmp/nova_session_test.log

echo "--- 73. i18n (locale negotiation + catalog + interpolation) ---"

if nova_run "$SCRIPT_DIR/test_i18n.mojo" 2>&1 \
    | tee /tmp/nova_i18n_test.log; then
    log_pass "i18n (Accept-Language/query/cookie negotiation + t/translate/context)"
else
    log_fail "i18n"
    cat /tmp/nova_i18n_test.log
    exit 3
fi
rm -f /tmp/nova_i18n_test.log

echo "--- 74. trace sampling (sampler policy + middleware) ---"

if nova_run "$SCRIPT_DIR/test_sampler.mojo" 2>&1 \
    | tee /tmp/nova_sampler_test.log; then
    log_pass "trace sampling (TraceSampler always/never/ratio + parent inheritance + env)"
else
    log_fail "trace sampling"
    cat /tmp/nova_sampler_test.log
    exit 3
fi
rm -f /tmp/nova_sampler_test.log

echo "--- 75. migration scripts (autogenerate + versioned dir) ---"

if nova_run "$SCRIPT_DIR/test_migration_scripts.mojo" 2>&1 \
    | tee /tmp/nova_mig_scripts_test.log; then
    log_pass "migration scripts (autogenerate + migrate_dir + rollback_dir)"
else
    log_fail "migration scripts"
    cat /tmp/nova_mig_scripts_test.log
    exit 3
fi
rm -f /tmp/nova_mig_scripts_test.log

# ---------------------------------------------------------------------------
# 76. Worker process lifecycle (kill -9 -> auto-restart; SIGTERM -> drain)
# ---------------------------------------------------------------------------
echo ""
echo "--- 76. Worker process lifecycle (master restart + graceful drain) ---"

if [ "$RUN_API" -eq 1 ] && [ -x "$PROJECT_ROOT/nova" ]; then
    # Pre-empt stale workers from an earlier aborted run.
    pkill -f -- "$PROJECT_ROOT/nova --worker" 2>/dev/null || true
    pkill -f -- "$PROJECT_ROOT/nova --workers" 2>/dev/null || true

    if bash "$SCRIPT_DIR/worker_lifecycle.sh" "$PROJECT_ROOT/nova" \
        | tee /tmp/nova_worker_lifecycle.log; then
        log_pass "worker lifecycle (kill -9 worker -> restart; SIGTERM master -> drain)"
    else
        log_fail "worker lifecycle"
        cat /tmp/nova_worker_lifecycle.log 2>/dev/null || true
    fi

    pkill -f -- "$PROJECT_ROOT/nova --worker" 2>/dev/null || true
    pkill -f -- "$PROJECT_ROOT/nova --workers" 2>/dev/null || true
elif [ "$RUN_API" -eq 1 ]; then
    log_fail "worker lifecycle (nova binary missing — API build skipped?)"
else
    log_skip "worker lifecycle (--no-api)"
fi
rm -f /tmp/nova_worker_lifecycle.log /tmp/nova_worker_lifecycle_master.log

# Worker helper units (env/arg parsing) — pure, no binary needed.
if NOVA_WORKERS=3 nova_run "$SCRIPT_DIR/test_worker_units.mojo" 2>&1 \
    | tee /tmp/nova_worker_units.log; then
    log_pass "worker arg/env parsing helpers"
else
    log_fail "worker arg/env parsing helpers"
    cat /tmp/nova_worker_units.log
fi
rm -f /tmp/nova_worker_units.log

# ---------------------------------------------------------------------------
# 77. Dockerized PG/MySQL smoke (docker compose external DBs)
# ---------------------------------------------------------------------------
echo ""
echo "--- 77. Dockerized PG/MySQL smoke (async PG ORM + sync drivers) ---"

if bash "$SCRIPT_DIR/../scripts/db_smoke.sh" > /tmp/nova_db_smoke.log 2>&1; then
    if grep -q "SKIP:" /tmp/nova_db_smoke.log; then
        log_skip "docker PG/MySQL smoke (docker/network unavailable)"
        cat /tmp/nova_db_smoke.log
    else
        log_pass "docker PG/MySQL smoke (async PG+MySQL ORM + PG/MySQL sync drivers)"
    fi
else
    log_fail "docker PG/MySQL smoke"
    cat /tmp/nova_db_smoke.log
fi
rm -f /tmp/nova_db_smoke.log

# ---------------------------------------------------------------------------
# 77b. Dockerized PG/MySQL fault injection (same docker prerequisite as the
#      smoke; each fault is a before/after pair on the same statement).
#      Previously an orphan: the script existed but no runner invoked it.
# ---------------------------------------------------------------------------
echo ""
echo "--- 77b. Dockerized PG/MySQL fault injection ---"

if bash "$SCRIPT_DIR/../scripts/db_faults.sh" > /tmp/nova_db_faults.log 2>&1; then
    if grep -q "SKIP:" /tmp/nova_db_faults.log; then
        log_skip "docker PG/MySQL fault injection (docker/network unavailable)"
        cat /tmp/nova_db_faults.log
    else
        log_pass "docker PG/MySQL fault injection (kill/timeout/pool/dead-conn)"
    fi
else
    log_fail "docker PG/MySQL fault injection"
    cat /tmp/nova_db_faults.log
fi
rm -f /tmp/nova_db_faults.log

# ---------------------------------------------------------------------------
# 78. graceful / logging / cli unit basics (A-layer coverage)
# ---------------------------------------------------------------------------
echo ""
echo "--- 78. graceful + logging + cli unit basics ---"

# Run a self-contained .mojo unit test. 这里和其余用例一样走 nova_run:
# 编译产物被缓存,重跑不必再付一次编译。
unit_run() {                         # $1=文件名 $2=标签 $3=日志路径
    local name="$1" label="$2" logf="$3"
    if nova_run "$SCRIPT_DIR/$name" > "$logf" 2>&1; then
        log_pass "$label"
        rm -f "$logf"
    else
        cat "$logf"
        log_fail "$label"
    fi
}

unit_run test_graceful_unit.mojo "graceful serve_graceful(timeout_ms=0) raises" /tmp/nova_graceful_unit.log
unit_run test_logging_unit.mojo "utils/logging level filter (NDJSON file sink)" /tmp/nova_logging_unit.log
unit_run test_request.mojo "NovaRequest.header 大小写回退（ASCII 折叠）" /tmp/nova_request_unit.log
unit_run test_core_io.mojo "core uuid_v4 形状/唯一性 + fsio 往返/追加/元数据" /tmp/nova_core_io_unit.log
unit_run test_cli_runner.mojo "cli Runner 就绪探测/worker 生命周期/退出码规范化" /tmp/nova_cli_runner_unit.log
unit_run test_cli_unit.mojo "cli help paths + scaffold roundtrip" /tmp/nova_cli_unit.log

# ---------------------------------------------------------------------------
# 79. gRPC e2e (nova.grpc — ecosystem-boundary pull-back)
# ---------------------------------------------------------------------------
echo ""
echo "--- 79. gRPC e2e (nova.grpc window: real h2c loopback, unary+health+status) ---"

# The gRPC stack used to be ecosystem-side (Flare-only, no nova module, no
# tests anywhere). tests/grpc_echo_server.mojo + tests/test_grpc.mojo are the
# first regression net over it: composite multi-method handler (app Echo RPC
# + the standard grpc.health.v1.Health) mounted as one GrpcService, driven by
# a real GrpcClient over loopback h2c.
pkill -f /tmp/nova_grpc_e2e_srv 2>/dev/null || true

if nova_build "$SCRIPT_DIR/grpc_echo_server.mojo" /tmp/nova_grpc_e2e_srv 2>&1; then
    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    NOVA_TEST_GRPC_PORT=50053 \
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
    CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default" \
        /tmp/nova_grpc_e2e_srv > /tmp/nova_grpc_e2e_server.log 2>&1 &
    SERVER_PID=$!

    # The client suite retries its first connect for up to 20 s, so the
    # server build/JIT skew needs no separate readiness probe here.
    if NOVA_TEST_GRPC_PORT=50053 nova_run "$SCRIPT_DIR/test_grpc.mojo" 2>&1 | tee /tmp/nova_grpc_e2e_test.log; then
        log_pass "gRPC e2e (nova.grpc unary/health/UNIMPLEMENTED over h2c)"
    else
        log_fail "gRPC e2e (nova.grpc unary/health/UNIMPLEMENTED)"
        cat /tmp/nova_grpc_e2e_server.log
        cat /tmp/nova_grpc_e2e_test.log
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true   # SIGTERM → 143; must not abort under set -e
    rm -f /tmp/nova_grpc_e2e_test.log
else
    log_fail "gRPC e2e server build"
fi
rm -f /tmp/nova_grpc_e2e_srv /tmp/nova_grpc_e2e_server.log

# ---------------------------------------------------------------------------
# 80. AsyncEngine SQLite backend (thread-pool async engine; no docker)
# ---------------------------------------------------------------------------
echo ""
echo "--- 80. AsyncEngine SQLite backend (async_* CRUD / raw SQL / tx) ---"
unit_run test_async_orm_sqlite.mojo "AsyncEngine sqlite backend (async_* CRUD/tx/raw SQL)" /tmp/nova_async_orm_sqlite.log

# ---------------------------------------------------------------------------
# 81. Backpressure (per-route concurrency gates)
# ---------------------------------------------------------------------------
echo ""
echo "--- 81. Backpressure (per-route concurrency gates) ---"
unit_run test_backpressure.mojo "Backpressure (gate admit/shed/release-on-error)" /tmp/nova_backpressure.log

# ---------------------------------------------------------------------------
# 82. Offloaded raw lane (slow endpoints off the reactor)
# ---------------------------------------------------------------------------
echo ""
echo "--- 82. Offloaded raw lane (slow endpoints off the reactor) ---"
unit_run test_offload_lane.mojo "Offloaded raw lane (park/parallel/keep-alive/gate)" /tmp/nova_offload_lane.log

echo ""
echo "--- 83. serve --doctor (pre-flight diagnostics) ---"
unit_run test_serve_doctor.mojo "serve --doctor (JSON pre-flight report)" /tmp/nova_cli_doctor.log

# ---------------------------------------------------------------------------
# 84. Transport-level test client (middleware chain / framing / timeouts)
# ---------------------------------------------------------------------------
echo ""
echo "--- 84. Transport-level test client (real socket) ---"
unit_run test_transport_client.mojo "Transport-level client (wire framing/timeouts/hooks)" /tmp/nova_transport_client.log

# ---------------------------------------------------------------------------
# 85. Credential redaction (logs, traces, debug header summaries)
# ---------------------------------------------------------------------------
echo ""
echo "--- 85. Credential redaction (logs and traces) ---"
unit_run test_credential_redaction.mojo "Credential redaction ([secret, N bytes])" /tmp/nova_credential_redaction.log

# ---------------------------------------------------------------------------
# 86. JSON escaping (one escaper, real-parser gate)
# ---------------------------------------------------------------------------
echo ""
echo "--- 86. JSON escaping (one implementation, parsed by json.loads) ---"
unit_run test_json_escape.mojo "JSON escaping (UTF-8 byte-exact, all call sites agree)" /tmp/nova_json_escape.log

# ---------------------------------------------------------------------------
# 87. RFC 9457 problem details (opt-in error shape)
# ---------------------------------------------------------------------------
echo ""
echo "--- 87. RFC 9457 problem details (opt-in) ---"
unit_run test_problem_details.mojo "RFC 9457 problem details (opt-in middleware)" /tmp/nova_problem_details.log

# ---------------------------------------------------------------------------
# 88. Content negotiation (Accept* parsing, ETags, byte ranges)
# ---------------------------------------------------------------------------
echo ""
echo "--- 88. Content negotiation (headers, ETags, ranges) ---"
unit_run test_content_negotiation.mojo "Content negotiation (Accept*/ETag/Range headers + static answers)" /tmp/nova_content_negotiation.log

# ---------------------------------------------------------------------------
# 89. Same answers read back off the socket (ranges, revalidation, HEAD)
# ---------------------------------------------------------------------------
echo ""
echo "--- 89. Range/HEAD framing on the wire ---"
unit_run test_static_range_wire.mojo "Static ranges, 304/416 and HEAD as the wire sees them" /tmp/nova_static_range_wire.log

# ---------------------------------------------------------------------------
# 90. Compression middleware (what it must not touch)
# ---------------------------------------------------------------------------
echo ""
echo "--- 90. Compression middleware (206/304/204 pass through) ---"
unit_run test_compression.mojo "Compression middleware leaves partial and bodyless answers alone" /tmp/nova_compression.log

# ---------------------------------------------------------------------------
# 91. HTTP dates (the calendar behind Last-Modified / If-Modified-Since)
# ---------------------------------------------------------------------------
echo ""
echo "--- 91. HTTP dates (format, parse, cross-checked against Python) ---"
unit_run test_httpdate.mojo "HTTP dates (IMF-fixdate/RFC 850/asctime, leap years, rejection)" /tmp/nova_httpdate.log

# ---------------------------------------------------------------------------
# 92. Reverse routing (url_for)
# ---------------------------------------------------------------------------
echo ""
echo "--- 92. Reverse routing (url_for) ---"
unit_run test_url_for.mojo "url_for (named routes, encoding, refusals)" /tmp/nova_url_for.log

# ---------------------------------------------------------------------------
# 93. Middleware configuration identity (per-instance config, no shared slot)
# ---------------------------------------------------------------------------
echo ""
echo "--- 93. Middleware config identity (two instances keep their own config) ---"
unit_run test_middleware_config.mojo "middleware config identity (per-instance config)" /tmp/nova_mwconfig.log

# ---------------------------------------------------------------------------
# 94. Server-side WebSocket heartbeat (dead peers are reaped, live ones survive)
# ---------------------------------------------------------------------------
echo ""
echo "--- 94. WS server heartbeat (PING + silence deadline) ---"
unit_run test_ws_heartbeat.mojo "WS heartbeat (policy + dead peer reaped, live peer kept)" /tmp/nova_ws_heartbeat.log

# ---------------------------------------------------------------------------
# 95. SSE event journal (Last-Event-ID replay across a restart)
# ---------------------------------------------------------------------------
echo ""
echo "--- 95. SSE event journal (durable replay) ---"
unit_run test_sse_journal.mojo "SSE journal (restart survival, retention, escaping)" /tmp/nova_sse_journal.log

# ---------------------------------------------------------------------------
# 96. Python-free lanes (only what Nova can prove pure Mojo runs GIL-free)
# ---------------------------------------------------------------------------
echo ""
echo "--- 96. Python-free request lanes (raw route ⇒ no GIL on the H3 thread) ---"
unit_run test_python_free_lane.mojo "python-free lanes (raw-only app, raw hit in a bound app, dispatch agreement)" /tmp/nova_python_free.log

# ---------------------------------------------------------------------------
# 97. Outbound HTTP policy (Timeout / RetryPolicy / Auth + the retry loop)
# ---------------------------------------------------------------------------
echo ""
echo "--- 97. Outbound HTTP policy (budgets, backoff, auth, retry loop) ---"
unit_run test_http_client_policy.mojo "outbound http policy (timeout split, backoff caps, status gate, Retry-After, retry counts)" /tmp/nova_http_client_policy.log

# ---------------------------------------------------------------------------
# 98. HTTP/2 cleartext (h2c) — the fallback when UDP/443 (QUIC) is blocked
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 98. HTTP/2 cleartext (h2c prior knowledge + Upgrade handshake) ---"

    if ! nova_build "$SCRIPT_DIR/h2c_server.mojo" /tmp/nova_h2c_test 2>&1; then
        log_fail "h2c server build"
    fi

    PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
    LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
        /tmp/nova_h2c_test > /tmp/nova_h2c_server.log 2>&1 &
    SERVER_PID=$!

    for i in $(seq 1 20); do
        if python3 -c "
import http.client
c = http.client.HTTPConnection('127.0.0.1', 8099, timeout=2)
c.request('GET', '/')
r = c.getresponse()
assert r.status == 200, r.status
c.close()
" 2>/dev/null; then
            echo "h2c server ready (PID $SERVER_PID)"
            break
        fi
        if [ "$i" -eq 20 ]; then
            echo "ERROR: h2c server failed to start"
            cat /tmp/nova_h2c_server.log
            kill $SERVER_PID 2>/dev/null || true
            log_fail "h2c server startup"
            exit 2
        fi
        sleep 1
    done

    # Skipped (not failed) when the pure-Python h2 package is missing, so a
    # bare checkout still runs green.
    if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
       NO_PROXY="" no_proxy="" \
       python3 -c "import h2" 2>/dev/null; then
        if HTTP_PROXY="" HTTPS_PROXY="" http_proxy="" https_proxy="" ALL_PROXY="" all_proxy="" \
           NO_PROXY="" no_proxy="" \
           python3 "$SCRIPT_DIR/test_h2c.py" 2>&1; then
            log_pass "HTTP/2 cleartext end-to-end (h2c)"
        else
            log_fail "HTTP/2 cleartext end-to-end (h2c)"
        fi
    else
        log_skip "HTTP/2 cleartext end-to-end (python 'h2' package not installed)"
    fi

    kill $SERVER_PID 2>/dev/null || true
    wait $SERVER_PID 2>/dev/null || true
    rm -f /tmp/nova_h2c_test
else
    log_skip "HTTP/2 cleartext end-to-end (--no-api)"
fi

# ---------------------------------------------------------------------------
# 99. Locale fallback policy — the RFC 4647 deviations, pinned
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 99. Locale fallback policy (not RFC 4647) ---"

    if nova_run "$SCRIPT_DIR/test_i18n_fallback.mojo" 2>&1 \
        | tee /tmp/nova_i18n_fallback_test.log; then
        log_pass "locale fallback policy (10 cases, incl. the three divergence pairs)"
    else
        log_fail "locale fallback policy"
        cat /tmp/nova_i18n_fallback_test.log
    fi
else
    log_skip "locale fallback policy (--no-api)"
fi

# ---------------------------------------------------------------------------
# 100. Wire protocol over a real socket (keep-alive / framing / request side)
# ---------------------------------------------------------------------------
if [ "$RUN_API" -eq 1 ]; then
    echo ""
    echo "--- 100. Wire protocol over a real socket ---"

    # Stale children from an aborted run would hold ports 9500-9580.
    pkill -f /tmp/nova_wire_protocol 2>/dev/null || true

    if nova_build "$SCRIPT_DIR/test_wire_protocol.mojo" /tmp/nova_wire_protocol 2>&1; then
        # Written to a file, never piped: the suite forks reactor children that
        # inherit stdout, and a pipe held by one of them would hang `tee`.
        PIXI_LIB="$PROJECT_ROOT/.pixi/envs/default/lib"
        if LD_LIBRARY_PATH="$PIXI_LIB:${LD_LIBRARY_PATH:-}" \
            timeout -s KILL 300 /tmp/nova_wire_protocol \
            > /tmp/nova_wire_protocol.log 2>&1; then
            log_pass "wire protocol (keep-alive / framing / request side + h2c upgrade, 12 cases)"
        else
            log_fail "wire protocol"
        fi
        cat /tmp/nova_wire_protocol.log
        pkill -f /tmp/nova_wire_protocol 2>/dev/null || true
        rm -f /tmp/nova_wire_protocol
    else
        log_fail "wire protocol build"
    fi
else
    log_skip "wire protocol (--no-api)"
fi

# ---------------------------------------------------------------------------
# 101. Sessions over req.scope — Mojo session state + per-install memory store
# ---------------------------------------------------------------------------
echo ""
echo "--- 101. Sessions over req.scope (Mojo API, 1.0 bridge, per-install store) ---"
unit_run test_session_scope.mojo "sessions over req.scope (no CPython on the Mojo path, memory store per install)" /tmp/nova_session_scope.log

# ---------------------------------------------------------------------------
# 102. Metrics over a Mojo registry — no Python per request, process-wide cell
# ---------------------------------------------------------------------------
echo ""
echo "--- 102. Metrics over a Mojo registry (no Python on the request path) ---"
unit_run test_metrics_registry.mojo "metrics over a Mojo registry (frame count, shared process cell, bucket text)" /tmp/nova_metrics_registry.log

echo "--- 103. Known gaps pinned (CSP in production, cookie Secure, JWT nbf) ---"
unit_run test_known_gaps.mojo "known gaps pinned as executable facts (every flipped default has an opt-out)" /tmp/nova_known_gaps.log

echo "--- 104. TLS starvation windows (a silent peer must not stall the HTTPS loop) ---"
unit_run test_tls_timeouts.mojo "TLS handshake/IO windows: silent peer dropped on our clock, socket deadline lands" /tmp/nova_tls_timeouts.log

# ---------------------------------------------------------------------------
# 105. Optional Python dependencies — missing kinds of Python packages must say
#      which one, what for, and how to install it (V2-12)
# ---------------------------------------------------------------------------

echo ""
echo "--- 105. Optional Python deps (missing → instruction, not traceback) ---"
unit_run test_optional_deps.mojo "optional dependency gate: names itself + install hint, present module stays usable" /tmp/nova_optional_deps.log

# ---------------------------------------------------------------------------
# 106. Native bcrypt_pbkdf — SHA-512 + EksBlowfish in pure Mojo, replacing the
#      mojo_bcrypt shim (and with it the Python bcrypt dependency) for new
#      hashes.  Goldens are frozen outputs of the shim; the live comparison
#      against it self-skips when the standalone repo is not on sys.path.
# ---------------------------------------------------------------------------

echo ""
echo "--- 106. Native bcrypt_pbkdf (pure Mojo: SHA-512 + EksBlowfish) ---"
unit_run test_bcrypt_pbkdf.mojo "bcrypt_pbkdf vs hashlib + frozen mojo_bcrypt goldens, hash/verify round-trip" /tmp/nova_bcrypt_pbkdf.log

# ---------------------------------------------------------------------------
# 107. NDJSON field rendering through the CPython C API.  log_info used to
#      compile a Python lambda per field: ~65 us for a field-less record and
#      ~117 us with one field (measured 2026-09-21) before a byte was written.
#      Pins the rendered text of every value kind the classifier must
#      recognise, the bool-before-int ordering, and ensure_ascii=False on both
#      the scalar path and the nested json.dumps fallback.
# ---------------------------------------------------------------------------

echo ""
echo "--- 107. Logger field rendering (CPython C API, no per-field compile) ---"
unit_run test_logger_fields.mojo "every value kind renders as json.dumps would; bool before int; UTF-8 unescaped" /tmp/nova_logger_fields.log

# ---------------------------------------------------------------------------
# 108. RESP reply parsing, fed byte-for-byte through a socketpair (no server).
#      The parser grew "whatever our commands happen to return", which is how
#      RESP2's SUBSCRIBE acknowledgement — ["subscribe", <channel>, :count],
#      an *integer* in the third slot — went unnoticed until pub/sub was
#      attempted and raised instead.  Pins every RESP2 shape, the flat-array
#      flattening, the documented nested-array rejection, and that malformed
#      input raises instead of desyncing the stream.
# ---------------------------------------------------------------------------

echo ""
echo "--- 108. RESP reply parsing (all RESP2 shapes / flattening / malformed) ---"

unit_run test_redis_reply_parsing.mojo "every RESP2 shape decodes; array elements of every scalar kind flatten; nested arrays rejected; malformed input raises" /tmp/nova_resp_parsing.log

# ---------------------------------------------------------------------------
# 109. Cross-worker SSE journal fan-out (SseJournalFanOut over RedisBus).
#      Same private redis-server pattern as 66c/66d.
# ---------------------------------------------------------------------------
echo ""
echo "--- 109. SSE journal fan-out across workers ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

if NOVA_REDIS_PORT="$REDIS_PORT" nova_run "$SCRIPT_DIR/test_sse_journal_fanout.mojo" 2>&1 \
    | tee /tmp/nova_sse_fanout_test.log; then
    log_pass "SSE journal fan-out (mirror across workers / replay after landing elsewhere / no self-duplication / topic isolation / retention / pulled delivery / at-most-once)"
else
    log_fail "SSE journal fan-out (mirror across workers / replay after landing elsewhere / no self-duplication / topic isolation / retention / pulled delivery / at-most-once)"
    cat /tmp/nova_sse_fanout_test.log
fi

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 110. WS room bus (cross-process fan-out for rooms): decoding and filtering,
#      with the pub/sub pushes forged into a socketpair — no redis-server, no
#      hub. Pins that another worker's message lands, that our own echo does
#      not (redis hands a publish back to its sender and say() already
#      delivered it locally, so the echo would double every message), that
#      another room's does not, that a malformed push is dropped rather than
#      raised (a tick runs on a thread with other peers waiting behind it),
#      that order survives filtering, that an idle socket returns instead of
#      blocking, and that one pump is bounded. Also asserts handler_tick_ms
#      exists — the flare >= 0.3 knob whose absence is why this needed an
#      upstream change at all.
# ---------------------------------------------------------------------------

echo ""
echo "--- 110. WS room bus: fan-out decoding, self-filtering, bounded pump ---"

unit_run test_wsroombus.mojo "another worker's message lands; own echo / other rooms / bad payloads dropped; order kept; idle socket returns; pump bounded; handler_tick_ms present; connect raises without redis" /tmp/nova_wsroombus.log

# ---------------------------------------------------------------------------
# 111. WS room bus end to end across two real worker processes — the claim in
#      docs/websockets.md, run live instead of forged. Segment 110 pins the
#      *decoding* of another worker's push through a socketpair (no redis, no
#      hub, no second process); this one forks two hubs, each with its own
#      WsRoomBus (two redis connections each, built after the fork so the two
#      workers cannot end up sharing a CLIENT ID — that would make the origin
#      filter drop their own messages on both sides and nothing would cross),
#      and drives them with real WsClient peers. It pins what 110 cannot:
#      a peer on the idle worker hears the other one (the text can only have
#      come through on_tick → pump — verified by mutation: handler_tick_ms=0
#      makes this segment hang and fail), it hears it exactly once (mutation:
#      dropping the origin filter turns the next frame into a repeat), and
#      MEMBERCOUNT answers 1 per side, i.e. the peers really are in different
#      processes. Needs a redis-server; a throwaway one is started here as in
#      section 109.
# ---------------------------------------------------------------------------

echo ""
echo "--- 111. WS room bus across two workers (idle room hears it, once) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

NOVA_REDIS_PORT="$REDIS_PORT" unit_run test_wsroombus_e2e.mojo "cross-worker room fan-out: idle worker hears the other one, exactly once, member count 1 per side" /tmp/nova_wsroombus_e2e.log

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 112. TaskBroker's reliable switch (V2-17 — closed at 4.0.0).
#      `TaskBroker.connect(...)` now serves enqueue / consume / retry_or_dlq
#      / pending / flush from the reserve→ack path instead of BRPOP: a task
#      survives a killed worker because it comes back when its lease expires,
#      and no caller has to learn a second API. The *default* moving is the
#      breaking half of V2-17, so this segment pins both directions — that a
#      broker built with no argument reserves (red if the default ever slips
#      back), and that `reliable=False` is still the old pop-and-forget
#      broker (red if the opt-out stops working). Mutation-checked: dropping
#      the delegation reds "consume returns the task".
# ---------------------------------------------------------------------------

echo ""
echo "--- 112. TaskBroker reliable switch (plain API, two paths) ---"

REDIS_PORT="${NOVA_REDIS_PORT:-6399}"
REDIS_STARTED=0

if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
    echo "  (reusing existing redis-server on 127.0.0.1:$REDIS_PORT)"
else
    if ! pixi run redis-server --port "$REDIS_PORT" --save '' --appendonly no \
        --daemonize yes --dir /tmp >/tmp/nova_redis_server.log 2>&1; then
        log_fail "redis-server startup"
        cat /tmp/nova_redis_server.log
        exit 2
    fi
    REDIS_STARTED=1
    for i in $(seq 1 10); do
        if pixi run redis-cli -p "$REDIS_PORT" ping >/dev/null 2>&1; then
            break
        fi
        if [ "$i" -eq 10 ]; then
            log_fail "redis-server readiness probe"
            exit 2
        fi
        sleep 0.5
    done
    echo "  (started throwaway redis-server on 127.0.0.1:$REDIS_PORT)"
fi

NOVA_REDIS_PORT="$REDIS_PORT" unit_run test_broker_reliable_switch.mojo "task broker reliable switch: a broker built with no argument reserves (4.0.0 default); reliable=False is still pop-and-forget; the reliable path serves the same names, reclaims the un-acked task, dead-letters through fail_reliable" /tmp/nova_rel_switch.log

if [ "$REDIS_STARTED" -eq 1 ]; then
    pixi run redis-cli -p "$REDIS_PORT" shutdown nosave >/dev/null 2>&1 || true
    echo "  (stopped throwaway redis-server)"
fi

# ---------------------------------------------------------------------------
# 113. Concurrent TLS dispatch (V2-18). The HTTPS loop used to own a
#      connection from accept to close, so one slow — or merely idle —
#      peer stalled every client behind it (measured 2026-09-23: ~1,018
#      QPS at 400 clients against ~32,000 in the clear). With
#      ssl_concurrent=True the loop keeps accept and the handshake and
#      hands each established connection to a thread: same app, same
#      cert, same load generator, 2,938 -> 127,426 QPS.
#
#      This segment pins the behaviour that number comes from, with a
#      control so it cannot be faked: with a peer sitting inside a
#      two-second handler, a second client still gets answered promptly
#      (212 ms), and the identical probe against a *serial* server is
#      blocked (11.6 s) — without that control, "the second client was
#      fast" would also pass if the slow route were not slow. It also
#      pins the gate: an app with an ordinary route cannot turn
#      concurrency on at all, because an ordinary route builds a
#      NovaRequest and a DI scope, and Python interop on a connection
#      thread hangs instead of failing. Mutation-checked both ways:
#      disabling the dispatch reds the blocking assertion, and disabling
#      the gate makes this segment hang (killed by the runner timeout).
# ---------------------------------------------------------------------------

echo ""
echo "--- 113. Concurrent TLS dispatch (raw lane, with serial control) ---"

CERT_TLS=/tmp/nova_tls_cert.pem
KEY_TLS=/tmp/nova_tls_key.pem

if [ ! -f "$CERT_TLS" ] || [ ! -f "$KEY_TLS" ]; then
    if ! openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$KEY_TLS" -out "$CERT_TLS" \
        -days 1 -subj "/CN=127.0.0.1" >/dev/null 2>&1; then
        log_fail "TLS test certificate generation (openssl)"
        exit 2
    fi
    echo "  (generated throwaway self-signed cert for TLS tests)"
fi

unit_run test_tls_concurrent.mojo "concurrent: a peer inside a 2s handler does not block the next client; the same probe against a serial server IS blocked (control); gate refuses ssl_concurrent=True for an app with an ordinary route" /tmp/nova_tls_concurrent.log

# ---------------------------------------------------------------------------
# 114. Worker processes share one port (V2-18's other road: the process
#      model). `nova serve --workers N` spawns N plain ./app processes and
#      nothing told them the port was shared, so every worker after the
#      first died with AddressInUse unless the app passed reuse_port=True
#      by hand — which no third-party app has any reason to do. It looked
#      fine for a long time because src/main.mojo does exactly that for
#      itself, so the demo scaled while everybody else's app could not.
#      Nova.run now asks is_worker_mode() and turns SO_REUSEPORT on, on the
#      HTTPS path too.
#
#      The positive case forks two marked copies of one app and counts how
#      many distinct PIDs answer — /who replies with the PID that served
#      it, so "two processes served this one port" is observed rather than
#      assumed. The control then drops the mark and shows a second copy
#      cannot even bind, without which the positive case would also be
#      satisfied by an app that opts into the reuse port itself.
# ---------------------------------------------------------------------------

echo ""
echo "--- 114. Worker processes share one port (worker mark -> SO_REUSEPORT) ---"

unit_run test_multiworker.mojo "two marked copies of one app both answer on one port (counted by serving PID); unmarked, a second copy cannot bind — the control" /tmp/nova_multiworker.log

# ---------------------------------------------------------------------------
# 115. Live Ollama — ollama_provider against a real local server
#
# Every other vendor factory in nova.llm.extra is asserted field-by-field only
# (base_url / default model / env var) and has never talked to a real endpoint,
# because the ones needing an API key cannot be reached from here. Ollama is
# the exception: no key, runs locally, so this is the one place where "it
# really completes a chat" can be checked at all — content, model echo and
# token usage parsed out of a real response, plus streaming.
#
# Skips (not fails, not passes) when nothing listens on 11434 or none of the
# candidate models is installed: a machine without ollama must not turn this
# red, and must not be handed a green either. The skip contract is that the
# test prints "SKIP:" and exits 0 — verified by pointing a provider at a dead
# port, where the connection failure is catchable rather than fatal.
# ---------------------------------------------------------------------------

echo ""
echo "--- 115. Live Ollama (ollama_provider against a real local server) ---"

if nova_run "$SCRIPT_DIR/test_llm_ollama_live.mojo" > /tmp/nova_ollama_live.log 2>&1; then
    if grep -q "SKIP:" /tmp/nova_ollama_live.log; then
        log_skip "ollama live (no reachable ollama on 11434 / no installed model)"
    else
        log_pass "ollama live (real chat + stream-forced-off + streaming, parsed usage)"
    fi
else
    cat /tmp/nova_ollama_live.log
    log_fail "ollama live (ollama_provider against a real server)"
fi

# ---------------------------------------------------------------------------
# 116. Span lifecycle (closing a span must not walk the store)
#
# trace_span_end used to search the whole span store for the record it was
# closing, and the store keeps every span until something exports it — so the
# cost grew with the process's whole history and every request was slower than
# the last (~36 ms/request after a few thousand spans, against ~1 µs for the
# same request untraced). It now closes the current span through the index that
# span recorded for itself, verified before use, and searches only when the
# span being closed is not the current one.
# ---------------------------------------------------------------------------

echo ""
echo "--- 116. Span lifecycle (indexed close, not a store walk) ---"

if nova_run "$SCRIPT_DIR/test_trace_span.mojo" > /tmp/nova_trace_span.log 2>&1; then
    log_pass "closing a span is indexed: nesting restores the parent, a drained store invalidates the index, out-of-order keeps the context, parentIdx never reaches the export"
else
    cat /tmp/nova_trace_span.log
    log_fail "span lifecycle (trace_span_end must not search the store)"
fi

# ---------------------------------------------------------------------------
# 117. DbValue / Row — the native row values the drivers hand back
#
# Rows cross the driver boundary as Python tuples today, and building the
# tuple is where most of the per-row cost sits. DbValue/Row are what
# replaces them, so they are pinned down directly rather than through the
# ORM: each kind round-trips, widening works, NULL reads as the empty value
# instead of raising, the text fallbacks parse signs/fractions/exponents,
# bool accepts what PostgreSQL ("t"/"f"), SQLite and MySQL (0/1) emit — and
# every bad read raises rather than turning into a silent zero, which is
# exactly what a driver refactor would otherwise produce.
# ---------------------------------------------------------------------------

echo ""
echo "--- 117. DbValue / Row (native row values for DatabaseDriver) ---"

if nova_run "$SCRIPT_DIR/test_rowvalue.mojo" > /tmp/nova_rowvalue.log 2>&1; then
    log_pass "DbValue/Row: kinds round-trip, widening works, NULL reads empty, text fallbacks parse, bad reads raise"
else
    cat /tmp/nova_rowvalue.log
    log_fail "DbValue/Row (native row values for DatabaseDriver)"
fi

# ---------------------------------------------------------------------------
# 118. Test mocks die with the process that spawned them
#
# The Mojo tests start the Python mocks under tests/ with subprocess.Popen.
# Two things must hold or a crashed test wedges the whole suite: the mock
# must not inherit the runner's stderr (run_tests.sh pipes `nova_run ... 2>&1
# | tee`, and a held write end means tee never sees EOF), and it must exit
# when its parent dies — including SIGKILL, where atexit/try-finally never
# run. mock_watchdog.start_parent_watchdog() provides the second; the check
# asserts both by SIGKILLing an intermediate spawner and watching the mock.
# ---------------------------------------------------------------------------

echo ""
echo "--- 118. Test mocks die with their parent (no orphan, no held tee pipe) ---"

if python3 "$SCRIPT_DIR/mock_watchdog_check.py" 2>&1; then
    log_pass "test mocks: no inherited stderr, exit with the spawning process"
else
    log_fail "test mocks die with their parent"
fi

# ---------------------------------------------------------------------------
# 119. Agent toolkit (builtin tools + path/glob/grep confinement)
#
# These two files existed and passed when built by hand, but neither was ever
# registered here — so not one of their cases has ever run in CI. Found while
# auditing hot-path coverage: `--only test_agent_toolkit.mojo` answers
# "FILTER total=117 kept=0", which means "not registered", not "no cases
# matched". Registering them is the fix; a suite that cannot reach a file is
# the same as that file not existing.
# ---------------------------------------------------------------------------

echo ""
echo "--- 119. Agent toolkit (builtin tools, path/glob/grep confinement) ---"

if nova_run "$SCRIPT_DIR/test_agent_toolkit.mojo" 2>&1 | tee /tmp/nova_agent_toolkit_test.log; then
    log_pass "agent-toolkit (builtin specs + io, path/glob/symlink confinement, policy)"
else
    log_fail "agent-toolkit (builtin specs + io, path/glob/symlink confinement, policy)"
    cat /tmp/nova_agent_toolkit_test.log
fi

# ---------------------------------------------------------------------------
# 120. Agent session (build, compaction folds, persistence)
# ---------------------------------------------------------------------------

echo ""
echo "--- 120. Agent session (build, compaction folds, persistence) ---"

if nova_run "$SCRIPT_DIR/test_agent_session.mojo" 2>&1 | tee /tmp/nova_agent_session_test.log; then
    log_pass "agent-session (build, compaction folds, persistence)"
else
    log_fail "agent-session (build, compaction folds, persistence)"
    cat /tmp/nova_agent_session_test.log
fi

# ---------------------------------------------------------------------------
# 121. MCP client over SSE
#
# Sections 121-125 come from the same audit as 119/120: real suites that were
# never registered. Each was built and run by hand before being wired in (all
# green, none reaches the network or needs a service), because registering a
# suite that cannot pass on a cold runner turns a silent gap into a loud
# failure. What stays unregistered is deliberate: the external-DB suites run
# from scripts/db_*.sh, and gpu_smoke / llm_engine_server / probe_* /
# test_main / test_minimal are manual drives and compile probes, not
# regression nets. One delimiter block per section — the filter splits on
# these, so sharing one would glue them together and break `--only`.
# ---------------------------------------------------------------------------

echo ""
echo "--- 121. MCP client over SSE ---"

if nova_run "$SCRIPT_DIR/test_mcp_client_sse.mojo" 2>&1 | tee /tmp/nova_mcp_client_sse_test.log; then
    log_pass "mcp-client-sse (4 cases: transport, streaming, error paths)"
else
    log_fail "mcp-client-sse (4 cases: transport, streaming, error paths)"
    cat /tmp/nova_mcp_client_sse_test.log
fi

# ---------------------------------------------------------------------------
# 122. Cookie jar
# ---------------------------------------------------------------------------

echo ""
echo "--- 122. Cookie jar ---"

if nova_run "$SCRIPT_DIR/test_cookie_jar.mojo" 2>&1 | tee /tmp/nova_cookie_jar_test.log; then
    log_pass "cookie-jar (set_cookie seeds the jar before the first request)"
else
    log_fail "cookie-jar (set_cookie seeds the jar before the first request)"
    cat /tmp/nova_cookie_jar_test.log
fi

# ---------------------------------------------------------------------------
# 123. Typed ORM columns
# ---------------------------------------------------------------------------

echo ""
echo "--- 123. Typed ORM columns ---"

if nova_run "$SCRIPT_DIR/test_typed_columns.mojo" 2>&1 | tee /tmp/nova_typed_columns_test.log; then
    log_pass "typed-columns (typed ORM columns, raw cell path unchanged)"
else
    log_fail "typed-columns (typed ORM columns, raw cell path unchanged)"
    cat /tmp/nova_typed_columns_test.log
fi

# ---------------------------------------------------------------------------
# 124. A2A over HTTP
# ---------------------------------------------------------------------------

echo ""
echo "--- 124. A2A over HTTP ---"

if nova_run "$SCRIPT_DIR/test_a2a_http.mojo" 2>&1 | tee /tmp/nova_a2a_http_test.log; then
    log_pass "a2a-http (card / create / get / message / stream / 404)"
else
    log_fail "a2a-http (card / create / get / message / stream / 404)"
    cat /tmp/nova_a2a_http_test.log
fi

# ---------------------------------------------------------------------------
# 125. LLM structured output
# ---------------------------------------------------------------------------

echo ""
echo "--- 125. LLM structured output ---"

if nova_run "$SCRIPT_DIR/test_llm_structured.mojo" 2>&1 | tee /tmp/nova_llm_structured_test.log; then
    log_pass "llm-structured (15 cases, no network: schema + parse paths)"
else
    log_fail "llm-structured (15 cases, no network: schema + parse paths)"
    cat /tmp/nova_llm_structured_test.log
fi

# ---------------------------------------------------------------------------
# 126. Postgres driver helpers
#
# PostgresDriver needs a live server for its connection path, so it has no
# end-to-end suite. This covers the one helper that is reachable without
# one — hasattr_cursor — which is also the piece just moved off
# Python.evaluate; a rewrite that answers differently would otherwise be
# invisible to both the compiler and a reader.
# ---------------------------------------------------------------------------

echo ""
echo "--- 126. Postgres driver helpers (no server needed) ---"

if nova_run "$SCRIPT_DIR/test_postgres.mojo" 2>&1 | tee /tmp/nova_postgres_test.log; then
    log_pass "postgres-helpers (hasattr_cursor: has / has-not)"
else
    log_fail "postgres-helpers (hasattr_cursor: has / has-not)"
    cat /tmp/nova_postgres_test.log
fi

# ---------------------------------------------------------------------------
# 127. Live vendor LLM factories (DeepSeek / Qwen / Gemini / Mistral)
#
# The four keyed factories in nova.llm.extra were asserted field-by-field only
# and had never talked to their real endpoints. This section live-drives every
# vendor whose API key is in the environment: a real non-streaming completion
# (content / model echo / token usage parsed) plus a real streaming call,
# against each factory's documented default model — deliberately no model
# discovery, so a retired default fails loudly instead of being routed around.
#
# Per-vendor missing keys print lowercase "skip:" and move on; the runner
# visible "SKIP:" is printed only when every vendor was skipped, so a machine
# with one key still counts as a live run. It also caught the first real bug:
# ChatRequest.model used to default to "gpt-4o", which silently overrode every
# vendor default and 400'd at DeepSeek before the model field was blanked.
# ---------------------------------------------------------------------------

echo ""
echo "--- 127. Live vendor LLM factories (keyed vendors with a key in env) ---"

if nova_run "$SCRIPT_DIR/test_llm_extra_live.mojo" 2>&1 | tee /tmp/nova_llm_extra_live.log; then
    if grep -q "SKIP:" /tmp/nova_llm_extra_live.log; then
        log_skip "llm vendor live (no vendor API key in env)"
    else
        log_pass "llm vendor live (real chat + streaming per keyed vendor, parsed usage)"
    fi
else
    log_fail "llm vendor live (vendor factories against real endpoints)"
    cat /tmp/nova_llm_extra_live.log
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "=========================================="
echo "  Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
echo "=========================================="

if [ "$FAIL" -gt 0 ]; then
    echo ""
    echo -e "${RED}*** SOME TESTS FAILED ***${NC}"
    exit 1
fi

echo ""
echo -e "${GREEN}*** ALL TESTS PASSED ***${NC}"
exit 0
