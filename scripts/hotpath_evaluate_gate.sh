#!/usr/bin/env bash
# Nova 热路径 Python.evaluate 门禁
#
# ``Python.evaluate`` 每次调用都要现场编译源码串。实测(2026-09-21,本机):
#   Python.evaluate            ~12–19 µs / 次
#   启动期缓存一次的 lambda     ~200 ns / 次(约 70–90×)
#   libpython C API            <50 ns / 次(>300×)
# 31k QPS 下单进程一个请求的预算约 32 µs —— 热路径上出现一次 evaluate,
# 代价就吃掉整个请求还多。冷路径(启动、注册、CLI)用它完全无害,本门禁
# 只卡"会不会被每请求/每 chunk/每行触发"的那部分。
#
# 两级:
#   1) 硬零:最内层请求路径 core/ 与 routing/(今天就是 0),加上已经整体
#      改为 C API 的 observability/logger.mojo。这些位置新增
#      Python.evaluate 直接失败——没有"先记一笔以后再清"的口子。
#   2) 棘轮:src/nova 下其余文件按 scripts/hotpath_evaluate_baseline.txt
#      的上限卡住。要新增,必须在同一次提交里降低该文件的上限,把
#      "无意识漂移"变成"显式决定"。
#
# 计数忽略注释行与 """ 文档字符串(logger 的 fields_of 示例里带着
# Python.evaluate,但那是文档,不是代码)。
#
# Usage:
#   bash scripts/hotpath_evaluate_gate.sh            # 检查
#   bash scripts/hotpath_evaluate_gate.sh --update    # 重生成基线
#
# Exit codes:
#   0 — 通过
#   1 — 硬零区出现 evaluate,或某文件超过基线上限,或文件未登记

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

BASELINE="$SCRIPT_DIR/hotpath_evaluate_baseline.txt"
UPDATE=0
if [ "${1:-}" = "--update" ]; then
    UPDATE=1
fi

# 逐文件计数:跳过注释行,跳过 """ ... """ 文档字符串内部。
COUNT_AWK='
BEGIN { indoc = 0 }
{
    line = $0
    if (indoc == 0) {
        s = line
        sub(/^[ \t]+/, "", s)
        if (s !~ /^#/) {
            rest = line
            while (match(rest, /Python\.evaluate/)) {
                n++
                rest = substr(rest, RSTART + RLENGTH)
            }
        }
    }
    q = gsub(/"""/, "&", line)
    if (q % 2 == 1) { indoc = 1 - indoc }
}
END { print n + 0 }
'

count_file() {
    awk "$COUNT_AWK" "$1"
}

# ── 硬零区 ────────────────────────────────────────────────────────
HARD_ZERO_DIRS="src/nova/core src/nova/routing"
HARD_ZERO_FILES="src/nova/observability/logger.mojo"

echo "--- 硬零区(core/ routing/ logger.mojo)---"
FAILED=0
for d in $HARD_ZERO_DIRS; do
    while IFS= read -r f; do
        c=$(count_file "$f")
        if [ "$c" -gt 0 ]; then
            echo "  [FAIL] $f 有 $c 处 Python.evaluate"
            FAILED=$((FAILED + 1))
        fi
    done < <(find "$d" -name '*.mojo' | sort)
done
for f in $HARD_ZERO_FILES; do
    if [ ! -f "$f" ]; then
        echo "  [FAIL] 硬零文件不存在:$f"
        FAILED=$((FAILED + 1))
        continue
    fi
    c=$(count_file "$f")
    if [ "$c" -gt 0 ]; then
        echo "  [FAIL] $f 有 $c 处 Python.evaluate"
        FAILED=$((FAILED + 1))
    fi
done
if [ "$FAILED" -eq 0 ]; then
    echo "  OK(硬零区无 Python.evaluate)"
fi

# ── 棘轮:其余文件 ─────────────────────────────────────────────────
echo "--- 棘轮(其余文件按基线卡上限)---"

if [ "$UPDATE" -eq 1 ]; then
    : >"$BASELINE"
    while IFS= read -r f; do
        c=$(count_file "$f")
        printf '%s %s\n' "$f" "$c" >>"$BASELINE"
    done < <(find src/nova -name '*.mojo' | sort)
    echo "  基线已重生成:$BASELINE"
    echo "  请用 git diff 复核每一行——新增的 evaluate 不该被静默接受。"
    exit 0
fi

if [ ! -f "$BASELINE" ]; then
    echo "FAIL: 缺少基线 $BASELINE,先跑 --update"
    exit 1
fi

TOTAL=0
OVER=0
MISSING=0
while IFS= read -r f; do
    c=$(count_file "$f")
    TOTAL=$((TOTAL + c))
    ceil=$(awk -v p="$f" '$1 == p { print $2; exit }' "$BASELINE")
    if [ -z "$ceil" ]; then
        echo "  [FAIL] $f 未登记在基线($c 处),请跑 --update 并复核"
        MISSING=$((MISSING + 1))
        continue
    fi
    if [ "$c" -gt "$ceil" ]; then
        echo "  [FAIL] $f: $c 处 > 上限 $ceil"
        OVER=$((OVER + 1))
    fi
done < <(find src/nova -name '*.mojo' | sort)

echo "  src/nova 合计 $TOTAL 处 Python.evaluate"

if [ "$FAILED" -gt 0 ] || [ "$OVER" -gt 0 ] || [ "$MISSING" -gt 0 ]; then
    echo "FAIL: 硬零 $FAILED / 超限 $OVER / 未登记 $MISSING"
    exit 1
fi

echo "PASS: 热路径 Python.evaluate 在基线内(合计 $TOTAL 处)"
