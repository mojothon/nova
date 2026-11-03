#!/usr/bin/env bash
# ── 安装 pre-push 门禁钩子 ────────────────────────────────────────────
#
# 做法是「把 .githooks/pre-push 复制进 .git/hooks」，**不写 core.hooksPath**：
# 改 git config 会影响整个仓库的所有分支与工具，且是隐式的；复制是显式的，
# 装没装一眼可见（ls .git/hooks/pre-push）。代价是 .githooks 改了要重跑一次。
#
# 用法：bash scripts/install_hooks.sh
set -euo pipefail

cd "$(dirname "$0")/.." || exit 2

src=".githooks/pre-push"
dst=".git/hooks/pre-push"

if [ ! -f "$src" ]; then
  echo "找不到 $src" >&2
  exit 1
fi

if [ ! -d .git/hooks ]; then
  echo ".git/hooks 不存在 —— 这里不是 git 仓库？" >&2
  exit 1
fi

if [ -f "$dst" ] && ! cmp -s "$src" "$dst"; then
  cp "$dst" "$dst.bak"
  echo "已备份旧钩子到 $dst.bak"
fi

cp "$src" "$dst"
chmod +x "$dst"
echo "已安装 $dst（推送前跑 5 道静态门禁，~7s）"
echo "绕过方式：git push --no-verify"
