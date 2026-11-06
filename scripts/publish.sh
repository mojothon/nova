#!/bin/bash
# Publish the NEWEST built conda package under output/ to the Prefix
# `mojo-force` channel. Requires:
#   - PREFIX_API_KEY exported (token from https://prefix.dev)
#   - built artifacts present (run `make build` first)
#
# Only the highest version is uploaded, not everything in output/: that
# directory keeps every artifact ever built (0.7.0 …), and prefix.dev
# refuses to overwrite an existing version. Uploading them in glob order
# therefore fails on the first stale one — and under `set -e` the release
# never reaches the new package at all (3.1.0 was blocked exactly this
# way by 1.0.0). Old artifacts stay on disk as a build record; they are
# not ours to re-publish.
#
# Fails loudly on missing key / missing artifacts instead of silently
# swallowing upload errors (the old `|| true` hid failures and made CI
# report success while the channel was never updated).

set -euo pipefail

cd "$(dirname "$0")/.."

if [ "${PUBLISH_DRY_RUN:-0}" != "1" ] && [ -z "${PREFIX_API_KEY:-}" ]; then
    echo "ERROR: PREFIX_API_KEY is not set. Refusing to publish." >&2
    echo "  Obtain a token from https://prefix.dev, then:" >&2
    echo "    export PREFIX_API_KEY=<token>" >&2
    exit 1
fi

# ── 选出版本最高的那份 ────────────────────────────────────────────────
# 文件名形如 <pkg>-<version>-<build>.conda,版本号永远在倒数第二段。
# 目录本身不存在时先说人话,否则 find 会先往 stderr 甩一句 "No such file or
# directory",底下再报一遍「没找到产物」—— 两条消息讲同一件事,还更难读。
if [ ! -d output ]; then
    echo "ERROR: no output/ directory — run 'make build' first." >&2
    exit 1
fi

mapfile -t ALL < <(find output -name '*.conda' -type f | sort)

if [ "${#ALL[@]}" -eq 0 ]; then
    echo "ERROR: no .conda artifacts found under output/ — run 'make build' first." >&2
    exit 1
fi

LATEST_VER="$(printf '%s\n' "${ALL[@]##*/}" \
    | sed -E 's/^.*-([0-9]+\.[0-9]+\.[0-9]+)-[^-]+\.conda$/\1/' \
    | sort -V | tail -1)"

# 解析不出来就别猜:sort -V 会把没换掉的文件名原样排上来,tail 拿到的
# 就不是版本号,照它去筛会静默传错包(或者一个都选不中,伪装成成功)。
if ! printf '%s' "$LATEST_VER" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "ERROR: cannot parse a version out of the artifacts under output/ (got" \
         "'$LATEST_VER'); refusing to guess which one to publish." >&2
    exit 1
fi

# 同一版本可能有多个平台子目录(linux-64 / noarch)⇒ 按平台分组上传;但同一
# 版本也可能重发过多个 build(_0 / _1 —— prefix.dev 同版本同 build 不可覆盖,
# 重发只能抬 build 号,0.12.0_1 / 4.1.3_1 / 5.0.1_1 都是这么发的),旧 build 的
# 产物仍躺在 output/ 里。原先 `*-<ver>-*.conda` 通配会把 _0 一起收进来,而服务端
# 拒绝覆盖已存在的 build ⇒ set -e 让整次发布死在第一份旧产物上(与 3.1.0 被
# 1.0.0 挡住的 bug 同源,只是这次发生在同版本内部)。所以每组只取 build 号最大
# 的那一份:文件名形如 <pkg>-<ver>-<build>.conda,sort -V 对 build 段成立。
TARGETS=()
declare -A BEST
for file in "${ALL[@]}"; do
    case "$(basename "$file")" in
        *-"${LATEST_VER}"-*.conda) ;;
        *) continue ;;
    esac
    dir="$(dirname "$file")"
    prev="${BEST[$dir]:-}"
    if [ -z "$prev" ] \
        || [ "$(printf '%s\n%s\n' "$(basename "$prev")" "$(basename "$file")" \
              | sort -V | tail -1)" = "$(basename "$file")" ]; then
        BEST[$dir]="$file"
    fi
done
for dir in "${!BEST[@]}"; do TARGETS+=("${BEST[$dir]}"); done

SKIPPED=$(( ${#ALL[@]} - ${#TARGETS[@]} ))
if [ "$SKIPPED" -gt 0 ]; then
    echo "Skipping $SKIPPED older artifact(s) under output/ (channel versions are" \
         "immutable); publishing version $LATEST_VER only."
fi

# 预览要传什么而不动频道:`PUBLISH_DRY_RUN=1`。重发 build 时尤其值得先看一眼
# —— 选错产物(比如收了旧 build)在这里只是打印,不会变成一次失败的发布。
if [ "${PUBLISH_DRY_RUN:-0}" = "1" ]; then
    printf 'DRY RUN — would upload (%d):\n' "${#TARGETS[@]}"
    printf '  %s\n' "${TARGETS[@]}"
    exit 0
fi

for file in "${TARGETS[@]}"; do
    echo "Uploading $file ..."
    # 已存在 ⇒ 服务端拒绝。说清「为什么不重传」,别让 set -e 只留下一个裸错误码。
    pixi run rattler-build upload prefix -c "mojo-force" "$file" || {
        echo "ERROR: upload failed for $file. A version already on the channel" >&2
        echo "  cannot be overwritten — bump VERSION (or the build number in" >&2
        echo "  src/recipe.yaml) and rebuild, or upload the artifact by hand if" >&2
        echo "  this is a deliberate re-publish." >&2
        exit 1
    }
done

echo "Publish complete: version $LATEST_VER."
