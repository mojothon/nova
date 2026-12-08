#!/usr/bin/env bash
# 校验 DEPENDENCIES.md(SBOM)与 pixi.lock 是否同步。
#
# 为什么需要：DEPENDENCIES.md 是供应链审计入口(见其「CVE 审计流程」段),
# 但它曾是手工重生成 —— flare 0.2.0 / json 0.1.1 落后 lock 的 0.4.2 / 0.2.1
# 两个大版本却无人察觉(2026-12 发现)。此后每次 pixi.lock 变动都必须同步,
# 否则审计入口失效。
#
# 用法:bash scripts/check_sbom_sync.sh   (不同步则退出 1,并打印差异)
set -euo pipefail
cd "$(dirname "$0")/.." || exit 2

if [ ! -f pixi.lock ]; then
  echo "ERROR: pixi.lock not found" >&2
  exit 2
fi
if [ ! -f DEPENDENCIES.md ]; then
  echo "ERROR: DEPENDENCIES.md not found(run bash scripts/gen_sbom.sh)" >&2
  exit 1
fi

# 先复制现有文件到临时路径(gen_sbom.sh 会保留其中的手工维护段,如「## CVE 审计流程」),
# 再用同一逻辑重新生成到临时文件,与原文件比对。这样只比较自动部分,不误报手工段。
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
cp DEPENDENCIES.md "$TMP"
bash scripts/gen_sbom.sh pixi.lock "$TMP" >/dev/null

if diff -u DEPENDENCIES.md "$TMP" >/tmp/sbom_diff.txt 2>&1; then
  echo "SBOM 与 pixi.lock 同步"
  exit 0
fi

echo "ERROR: DEPENDENCIES.md 与 pixi.lock 不同步 —— 请运行 'bash scripts/gen_sbom.sh' 后提交" >&2
echo "差异(左=当前文件, 右=按 lock 重新生成):" >&2
sed 's/^/  /' /tmp/sbom_diff.txt >&2 || true
exit 1
