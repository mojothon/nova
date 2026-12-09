#!/usr/bin/env bash
# ── nova create 生成工程的编译冒烟 ────────────────────────────────────
# test_cli_unit 只断言生成文本（[workspace]/platforms/nova pin/...）。
# 模板如果引用了已经改名或删除的 API，字符串断言照样绿，读者却编译不过。
# 这里走一遍真实路径：源码编 CLI → create → 用仓库源码包编生成的 app。
# 不 `pixi install`，因此无网络依赖；只验证工程源码与当前 nova 源码兼容。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

tmp=$(mktemp -d "${TMPDIR:-/tmp}/nova-scaffold-smoke.XXXXXX") || exit 2
trap 'rm -rf "$tmp"' EXIT

lib_flags=(
  -Xlinker -L"$PWD/.pixi/envs/default/lib"
  -Xlinker -lpython3.14
  -Xlinker -lsqlite3
)

echo "[1/3] build CLI from source"
if ! timeout 600 pixi run mojo build -I src src/main_cli.mojo -o "$tmp/nova-cli" \
    "${lib_flags[@]}" >"$tmp/cli.log" 2>&1; then
  echo "[FAIL] CLI build"
  tail -20 "$tmp/cli.log"
  exit 1
fi

echo "[2/3] nova create smoke_app"
if ! (cd "$tmp" && timeout 120 ./nova-cli create smoke_app) >"$tmp/create.log" 2>&1; then
  echo "[FAIL] nova create"
  tail -20 "$tmp/create.log"
  exit 1
fi

echo "[3/3] compile generated app against working tree"
if ! timeout 600 pixi run mojo build "$tmp/smoke_app/src/main.mojo" \
    -I src -I "$tmp/smoke_app/src" -o "$tmp/app" \
    "${lib_flags[@]}" >"$tmp/app.log" 2>&1; then
  echo "[FAIL] generated app does not compile against current nova"
  tail -30 "$tmp/app.log"
  exit 1
fi

if [ ! -x "$tmp/app" ]; then
  echo "[FAIL] generated app binary missing"
  exit 1
fi

echo "[OK] nova create output compiles against the working tree"
