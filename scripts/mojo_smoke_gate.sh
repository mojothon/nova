#!/usr/bin/env bash
# ── 辅助 .mojo 编译冒烟 ──────────────────────────────────────────
# scripts/ 与 deploy/ 下的辅助脚本不在任何测试/gates 覆盖里,
# mojo 1.2 迁移时 bench_slowlane.mojo 静默坏了几周(335 轮
# 才在基准复核时发现)。这道门只做 --compile 不运行,秒级。
set -uo pipefail
cd "$(dirname "$0")/.."

export PATH="$PWD/.pixi/envs/default/bin:$PATH"
fail=0
for f in scripts/*.mojo deploy/bench-repro/*.mojo \
         packaging/downstream-verify/*.mojo; do
  [ -e "$f" ] || continue
  if ! timeout 300 pixi run mojo build -I src "$f" -o /tmp/_smoke_bin \
      -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 \
      -Xlinker -lsqlite3 \
      >/dev/null 2>&1; then
    echo "[FAIL] $f"
    fail=1
  fi
done
if [ "$fail" -eq 0 ]; then
  echo "[OK] all auxiliary .mojo files compile"
fi
exit $fail
