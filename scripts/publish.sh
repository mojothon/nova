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

if [ -z "${PREFIX_API_KEY:-}" ]; then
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

TARGETS=()
for file in "${ALL[@]}"; do
    # 同一版本可能有多个平台子目录(linux-64 / noarch)⇒ 全部上传,按平台而非
    # 按「一个文件」理解「最新产物」。
    case "$(basename "$file")" in
        *-"${LATEST_VER}"-*.conda) TARGETS+=("$file") ;;
    esac
done

SKIPPED=$(( ${#ALL[@]} - ${#TARGETS[@]} ))
if [ "$SKIPPED" -gt 0 ]; then
    echo "Skipping $SKIPPED older artifact(s) under output/ (channel versions are" \
         "immutable); publishing version $LATEST_VER only."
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
