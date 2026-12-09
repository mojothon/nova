#!/usr/bin/env bash
# ── nova create 生成代码的编译冒烟 ────────────────────────────────────
# test_cli_unit 只断言生成文本（[workspace]/platforms/nova pin/...）。
# 模板如果引用了已经改名或删除的 API，字符串断言照样绿，读者却编译不过。
# 这里走一遍真实路径：源码编 CLI → create → 用仓库源码包编译生成代码。
# 不 `pixi install`，因此无网络依赖；只验证工程源码与当前 nova 源码兼容。
#
# 两种模式：
#   默认       编译 create 生成的 app（~19s，fast 档/pre-push）
#   --model    编译 make:model 生成的模型驱动（~90s，只放 full 档）
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

mode="app"
case "${1:-}" in
  "") ;;
  --model) mode="model" ;;
  -h | --help)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    echo "未知参数：$1（只接受 --model）" >&2
    exit 2
    ;;
esac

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

if [ "$mode" = "model" ]; then
  echo "[3/3] nova make:model + compile generated model"
  if ! (cd "$tmp/smoke_app" && timeout 120 ../nova-cli make:model Probe title:String) \
      >"$tmp/model.log" 2>&1; then
    echo "[FAIL] nova make:model"
    tail -20 "$tmp/model.log"
    exit 1
  fi

  # The generated model has no main; a tiny driver exercises its constructor,
  # values(), columns() and table_name() against the current ORM API.
  cat > "$tmp/smoke_app/src/model_probe.mojo" <<'EOF'
from app.probe_model import Probe

def main() raises:
    var p = Probe()
    _ = p.values()
    _ = Probe.columns()
    print(Probe.table_name())
EOF

  if ! timeout 600 pixi run mojo build "$tmp/smoke_app/src/model_probe.mojo" \
      -I src -I "$tmp/smoke_app/src" -o "$tmp/model_probe" \
      "${lib_flags[@]}" >"$tmp/model_build.log" 2>&1; then
    echo "[FAIL] generated model does not compile against current nova"
    tail -30 "$tmp/model_build.log"
    exit 1
  fi
  if [ ! -x "$tmp/model_probe" ]; then
    echo "[FAIL] generated model binary missing"
    exit 1
  fi
  echo "[OK] make:model output compiles against the working tree"
else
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
fi
