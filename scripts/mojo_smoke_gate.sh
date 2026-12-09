#!/usr/bin/env bash
# ── 辅助 .mojo 编译冒烟 ──────────────────────────────────────────
# scripts/ 与 deploy/ 下的辅助脚本不在任何测试/gates 覆盖里,
# mojo 1.2 迁移时 bench_slowlane.mojo 静默坏了几周(335 轮
# 才在基准复核时发现)。这道门只做 --compile 不运行,秒级。
set -uo pipefail
cd "$(dirname "$0")/.."

export PATH="$PWD/.pixi/envs/default/bin:$PATH"
fail=0
for f in scripts/*.mojo deploy/bench-repro/*.mojo; do
  [ -e "$f" ] || continue
  if ! timeout 300 pixi run mojo build -I src "$f" -o /tmp/_smoke_bin \
      -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 \
      -Xlinker -lsqlite3 \
      >/dev/null 2>&1; then
    echo "[FAIL] $f"
    fail=1
  fi
done
# Complete quickstart snippets are reader-reported: compile the first ```mojo
# fence in README.md and docs/index.md.  docs/index.md's User struct lacked a
# constructor for a long time because no gate ever compiled that page.
for doc in README.md docs/index.md; do
  if ! python3 - "$doc" > /tmp/_doc_snippet.mojo <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r"```mojo\n(.*?)```", text, re.S)
if not match:
    sys.exit(1)
sys.stdout.write(match.group(1))
PY
  then
    echo "[FAIL] $doc has no complete ```mojo snippet"
    fail=1
    continue
  fi
  if ! timeout 300 pixi run mojo build -I src /tmp/_doc_snippet.mojo -o /tmp/_smoke_doc \
      -Xlinker -L.pixi/envs/default/lib -Xlinker -lpython3.14 \
      -Xlinker -lsqlite3 \
      >/dev/null 2>&1; then
    echo "[FAIL] $doc first ```mojo snippet does not compile"
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  echo "[OK] all auxiliary .mojo files and quickstart snippets compile"
fi
exit $fail
