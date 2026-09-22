#!/usr/bin/env bash
# V2-11 deprecation-ledger gate — 让「deprecated 面必须记账」这件事有机器会说话。
#
# 规则来源 docs/plans/roadmap-v2.md 的 V2-11：一处被标记为 deprecated 的面，
# 必须同时出现在三个地方，少一处本 gate 就红：
#
#   ① 源码：`@deprecated <符号>: <理由>`（docstring 一行，可 grep）
#   ② CHANGELOG：`### Deprecated` 区有一条
#   ③ roadmap V2-11 的账本表：写明「哪个 MAJOR 删除」
#
# 反向也查：账本里记着的符号若源码里已无标记（删了、或标记被摘了），同样红 ——
# 账本只装**还活着**的待删清单，任一边单独留着都是过期信息。
#
# 只有①②的约定之所以不够：那时没有任何东西会因为漏写③而变红，于是「漏电」
# 只能靠人记得。本 gate 补的就是这条链的机器部分。
#
# 用法：pixi run gate-deprecation
# 退出码：0 = 全部对齐；1 = 有未记账 / 有过期账

set -uo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"

SRC_DIR="src"
ROADMAP="docs/plans/roadmap-v2.md"
CHANGELOG="CHANGELOG.md"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

failures=()

# ── ① 源码里的 @deprecated 标记 ───────────────────────────────────────────
# 形态：`@deprecated <符号>: <理由>`；符号取紧跟其后的那个 token —— 切到第
# 一个 `:`/`,`/`;` 为止（理由里可以有中文、也可以不带空格），再去掉调用括号
# 与行尾引号（`foo()` → `foo`）。形态不合时不猜，直接报给作者。
marker_symbols=()
raw_markers=$(grep -rn "@deprecated " "$SRC_DIR" 2>/dev/null || true)
if [ -n "$raw_markers" ]; then
    while IFS= read -r line; do
        sym=$(printf '%s' "$line" \
            | sed -n 's/.*@deprecated  *//p' \
            | sed 's/[:,;].*$//' \
            | sed 's/()$//; s/"*$//')
        if [ -z "$sym" ]; then
            failures+=("有一处 @deprecated 后面没有符号 —— 必须写成 \`@deprecated <符号>: <理由>\`")
            continue
        fi
        if printf '%s' "$sym" | grep -q '[^A-Za-z0-9_.]'; then
            failures+=("源码里的 @deprecated 标记不合形态：\`$sym\` —— 必须写成 \`@deprecated <符号>: <理由>\`（符号只用字母数字下划线与点，理由随后）")
            continue
        fi
        marker_symbols+=("$sym")
    done <<< "$raw_markers"
fi

# ── ③ roadmap 账本表（机器可读区间） ──────────────────────────────────────
ledger_symbols=()
if [ -f "$ROADMAP" ]; then
    in_ledger=0
    while IFS= read -r line; do
        case "$line" in
            *"<!-- deprecation-ledger:start -->"*) in_ledger=1; continue ;;
            *"<!-- deprecation-ledger:end -->"*)   in_ledger=0; continue ;;
        esac
        [ "$in_ledger" -eq 1 ] || continue
        case "$line" in
            '|'*)
                # 跳过分隔行与表头
                case "$line" in
                    *'---'*) continue ;;
                    *'符号 |'*) continue ;;
                esac
                sym=$(printf '%s' "$line" \
                    | awk -F'|' '{print $2}' \
                    | sed 's/`//g; s/^[ \t]*//; s/[ \t]*$//')
                if [ -n "$sym" ]; then
                    ledger_symbols+=("$sym")
                fi
                ;;
        esac
    done < "$ROADMAP"
fi

# ── ② CHANGELOG 的 Deprecated 区（取该小节正文） ──────────────────────────
changelog_deprecated=""
if [ -f "$CHANGELOG" ]; then
    changelog_deprecated=$(awk '
        /^### Deprecated/ { inside = 1; next }
        /^### |^## /      { if (inside) exit }
        inside            { print }
    ' "$CHANGELOG")
fi

for sym in "${marker_symbols[@]:-}"; do
    [ -n "$sym" ] || continue
    # ③ 账本
    if ! printf '%s\n' "${ledger_symbols[@]:-}" | grep -qxF "$sym"; then
        failures+=("标记了 \`$sym\` 但 roadmap V2-11 的账本表里没有 —— 补一行（写明删除版本），或摘掉源码里的 @deprecated")
    fi
    # ② CHANGELOG
    if [ -z "$changelog_deprecated" ]; then
        failures+=("标记了 \`$sym\` 但 CHANGELOG 没有 \`### Deprecated\` 区 —— 在 [Unreleased] 下补这一节")
    elif ! printf '%s\n' "$changelog_deprecated" | grep -qF "$sym"; then
        failures+=("标记了 \`$sym\` 但 CHANGELOG 的 Deprecated 区没有它 —— 该区要让按 1.x 版本号搜索的人搜得到它")
    fi
done

for sym in "${ledger_symbols[@]:-}"; do
    [ -n "$sym" ] || continue
    if ! printf '%s\n' "${marker_symbols[@]:-}" | grep -qxF "$sym"; then
        failures+=("账本记着 \`$sym\` 但源码里已无 @deprecated 标记 —— 删掉了就把它从账本划掉，账本不是历史摘要")
    fi
done

echo "--- V2-11 deprecation ledger gate ---"
echo "  src 里的 @deprecated 标记: ${#marker_symbols[@]} 处"
echo "  roadmap 账本条目:        ${#ledger_symbols[@]} 条"

if [ "${#failures[@]}" -gt 0 ]; then
    echo ""
    echo -e "${RED}FAIL${NC}: deprecated 面与账本对不上 ——"
    for f in "${failures[@]}"; do
        echo "  - $f"
    done
    echo ""
    echo "  三处要合成一条链：源码 @deprecated / CHANGELOG 的 ### Deprecated / roadmap V2-11 账本。"
    exit 1
fi

echo ""
if [ "${#marker_symbols[@]}" -eq 0 ]; then
    echo -e "${GREEN}PASS${NC}: nothing pending — 1.x 至今零 deprecated 面，账本为空"
else
    echo -e "${GREEN}PASS${NC}: every marked surface is registered in CHANGELOG + the V2-11 ledger"
fi
exit 0
