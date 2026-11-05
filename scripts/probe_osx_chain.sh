#!/usr/bin/env bash
# probe_osx_chain.sh — osx-arm64 四级链真机探针（json → flare → nova）。
#
# 对应 plinthos 的 scripts/package/probe-platform.sh（P3 跨平台解锁路径），
# 但探的是 nova 侧的链条：plinthos 的 readiness 只看到"缺 nova"，实测链条
# 是 json → flare → nova → plinthos（pixi 解算器证实，见 plinthos
# docs/plan/multi-engine-1-1-prep.md §6.2 / §9）。本脚本把那篇文档里
# "只能在 mac 上回答"的问题逐条落成检查：
#
#   C0 事实     uname / arch / bash 版本（macOS /bin/bash 3.2 —— 本脚本自身
#               刻意只用 bash 3.2 语法，自己就是自己的 L3 测试）
#   C1 工具     --install-mojo 时在临时项目真装 mojo==1.0.0 并验证
#               `mojo --version`（官方通道 osx-arm64 有货，L1 前提）
#   C2 频道     对链条每一级做 osx-arm64 求解探测，产出现状表。自产包
#               (json/flare/nova)只查 mojo-force 频道——conda-forge 有同名
#               异物包，混查全会假绿；上游包(mojo/max)查全频道。
#   C3 lock 门  用 nova 的真实依赖集跑一次 pixi lock：解算器报的第一个缺包
#               就是当前第一张多米诺（Linux 侧实测报 json 缺；mac 侧结论
#               若不同即为新情报）
#   C4 源构建   仅 --build-json 且 json 仓库在场时，真构建一次（S1 彩排；
#               不发布、不覆盖频道）
#   C5 源构建   仅 --build-flare 且 flare 仓库在场时，真构建一次（S2 彩排）；
#               json 产物取 C4 本地 output 当频道——发布前唯一的 osx 来源
#   C6 源构建   仅 --build-nova 且 nova 仓库在场时，真构建一次（S3 前哨）；
#               json+flare 产物取 C4/C5 本地 output 当频道
#
# PENDING 不计通过：工具不可得 / 上游阻塞只是"这次探不到"。报告必须落到
# research/platform-probe/ 并提交，才算证据（与 plinthos 同一规矩）。
#
# 退出码：0 = 探完（结论可以是 blocked/pending）· 1 = 探出可行动问题 ·
#         2 = 用法错误。
#
# 用法：
#   bash scripts/probe_osx_chain.sh [--out <报告>] [--install-mojo]
#                                   [--build-json <json 仓库路径>]
#
# 本机(Linux)验证方式：C0-C3 与平台无关（pixi 按项目 platforms 解算，不按
# 宿主），本机可跑通；C0 的 darwin 分支与 C4 待真机。首次真机运行可能需要
# 补安装步骤——这本身就是探针要产出的情报。
set -u

# ── 参数 ──────────────────────────────────────────────────────────────
OUT=""
INSTALL_MOJO=0
BUILD_JSON_DIR=""
BUILD_FLARE_DIR=""
BUILD_NOVA_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --install-mojo) INSTALL_MOJO=1; shift ;;
    --build-json) BUILD_JSON_DIR="$2"; shift 2 ;;
    --build-flare) BUILD_FLARE_DIR="$2"; shift 2 ;;
    --build-nova) BUILD_NOVA_DIR="$2"; shift 2 ;;
    *) echo "用法: $0 [--out <报告>] [--install-mojo] [--build-json <路径>] [--build-flare <路径>] [--build-nova <路径>]" >&2; exit 2 ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="$(cat "$REPO_ROOT/VERSION" 2>/dev/null || echo unknown)"
TODAY="$(date +%Y-%m-%d 2>/dev/null || date)"
if [ -z "$OUT" ]; then
    OUT="$REPO_ROOT/research/platform-probe/osx-arm64-chain-$TODAY.txt"
fi
mkdir -p "$(dirname "$OUT")" 2>/dev/null

PASS=0
PENDING=0
FAIL=0

# 判据行:一律走这里,保证口径统一(与 plinthos 探针同款)。
say() { echo "$*" | tee -a "$OUT"; }
verdict_pass()    { PASS=$((PASS + 1));     say "PASS    $*"; }
verdict_pending() { PENDING=$((PENDING + 1)); say "PENDING $*"; }
verdict_fail()    { FAIL=$((FAIL + 1));     say "FAIL    $*"; }

say "NOVA OSX-ARM64 CHAIN PROBE — $TODAY"
say "nova 版本: $VERSION"
say ""

# ── C0 平台事实 ──────────────────────────────────────────────────────
say "== C0 平台事实 =="
OS="$(uname -s)"
ARCH="$(uname -m)"
BASHVER="$(bash --version | head -1 | awk '{print $4}' | cut -d. -f1)"
say "uname: $OS / $ARCH / bash $BASHVER"
if [ "$OS" = "Darwin" ] && [ "$ARCH" = "arm64" ]; then
    verdict_pass "C0 darwin/arm64 真机"
elif [ "$OS" = "Linux" ]; then
    verdict_pending "C0 非 darwin(本机演练;C1-C3 仍按 osx-arm64 解算,结论有效)"
else
    verdict_fail "C0 平台不是 darwin/arm64: $OS/$ARCH"
fi
say ""

PIXI_BIN="$(command -v pixi || true)"
if [ -n "$PIXI_BIN" ]; then
    verdict_pass "pixi: $("$PIXI_BIN" --version 2>&1)"
else
    verdict_pending "pixi 不在 PATH(真机首跑需 curl -fsSL https://pixi.sh/install.sh | bash)"
fi
say ""

# 频道表(nova 开发树的频道顺序,与 pixi.toml 一致)
CHANNELS="https://conda.modular.com/max/ conda-forge https://repo.prefix.dev/modular-community https://prefix.dev/mojo-force https://conda.modular.com/max-nightly"
# 自产包只发布在 mojo-force;conda-forge 的同名异物包会造成假绿。
OWN_CHANNEL="https://prefix.dev/mojo-force"

# 生成一个临时 pixi.toml。$1=目录 $2=platform $3=channels(空格分隔) $4=依赖行(可为空)
write_probe_project() {
    _dir="$1"; _plat="$2"; _chan="$3"; _deps="$4"
    _cy=""
    _first=1
    for c in $_chan; do
        if [ "$_first" = "1" ]; then _cy="\"$c\""; _first=0
        else _cy="$_cy, \"$c\""; fi
    done
    {
        echo "[workspace]"
        echo "name = \"nova-chain-probe\""
        echo "channels = [$_cy]"
        echo "platforms = [\"$_plat\"]"
        echo "version = \"0.1.0\""
        echo ""
        if [ -n "$_deps" ]; then
            echo "[dependencies]"
            printf '%s\n' "$_deps"
        fi
    } > "$_dir/pixi.toml"
}

# 在临时项目里跑 pixi search,按精确名判命中(排除同名异物)。$1=包名 $2=channels
# 命中返回 0。
search_exact() {
    _name="$1"; _chan="$2"
    _t="$(mktemp -d)"
    write_probe_project "$_t" "osx-arm64" "$_chan" ""
    _r="$(cd "$_t" && "$PIXI_BIN" search "$_name" 2>&1)"
    rm -rf "$_t"
    echo "$_r" | grep -E "^Name +$_name$" >/dev/null 2>&1
}

# ── C1 mojo 工具链真装 ───────────────────────────────────────────────
say "== C1 mojo 工具链(osx-arm64) =="
MOJO_ENV_BIN=""
if [ "$INSTALL_MOJO" = "1" ] && [ -n "$PIXI_BIN" ]; then
    if [ "$OS" != "Darwin" ]; then
        verdict_pending "C1 仅真机(pixi env 按 host 平台建,非 darwin 宿主装不了 osx-arm64 环境)"
    else
    _mt="$(mktemp -d)"
    write_probe_project "$_mt" "osx-arm64" "$CHANNELS" "mojo = \">=1.0.0,<1.1\""
    if (cd "$_mt" && "$PIXI_BIN" install >/dev/null 2>&1); then
        MOJO_ENV_BIN="$_mt/.pixi/envs/default/bin"
        _mv="$(PATH="$MOJO_ENV_BIN:$PATH" mojo --version 2>&1 | head -1)"
        if [ -n "$_mv" ]; then
            verdict_pass "C1 mojo(osx-arm64) 真装可用: $_mv"
        else
            verdict_fail "C1 mojo 装上了但 --version 无输出(env: $_mt)"
        fi
        say "C1 mojo env 保留于: $_mt/.pixi/envs/default(C4 构建用)"
    else
        verdict_fail "C1 pixi install(mojo>=1.0.0,<1.1 @ osx-arm64) 失败——官方通道在真机上解不出,L1 前提被动摇"
    fi
    fi
else
    verdict_pending "C1 未跑(--install-mojo 未给,或 pixi 不可得)"
fi
say ""

# ── C2 频道现状表 ────────────────────────────────────────────────────
say "== C2 链条各级在 osx-arm64 的可得性 =="
if [ -n "$PIXI_BIN" ]; then
    # 上游包(全频道)
    for pkg in mojo max; do
        if search_exact "$pkg" "$CHANNELS"; then
            verdict_pass "C2 $pkg: osx-arm64 有候选"
        else
            verdict_pending "C2 $pkg: osx-arm64 无候选(与 Linux 侧探测'有货'矛盾——新情报)"
        fi
    done
    # 自产包(仅 mojo-force;conda-forge 的同名异物会造成假绿)
    for pkg in json flare nova; do
        if search_exact "$pkg" "$OWN_CHANNEL"; then
            verdict_pass "C2 $pkg: mojo-force osx-arm64 有候选"
        else
            verdict_pending "C2 $pkg: mojo-force osx-arm64 无候选(已知缺口)"
        fi
    done
else
    verdict_pending "C2 未跑(pixi 不可得)"
fi
say ""

# ── C3 lock 门:nova 依赖集真解一次 ───────────────────────────────────
say "== C3 lock 门(nova 依赖集 @ osx-arm64) =="
if [ -n "$PIXI_BIN" ]; then
    _lt="$(mktemp -d)"
    write_probe_project "$_lt" "osx-arm64" "$CHANNELS" "python = \">=3.10,<=3.14\"
mojo = \">=1.0.0,<1.1,!=1.1.0.dev*\"
max = \">=26.5.0,<27,!=26.6.0.dev*\"
json = \">=0.2.1,<0.3\"
flare = \">=0.4.1,<0.5\""
    _lock_err="$(cd "$_lt" && "$PIXI_BIN" lock 2>&1)"
    _rc=$?
    if [ "$_rc" -eq 0 ]; then
        verdict_pass "C3 nova 依赖集在 osx-arm64 可解——链条已通,可进入 nova 构建发布"
    else
        echo "$_lock_err" | sed 's/^/        /' | tee -a "$OUT" >/dev/null
        _first_miss="$(echo "$_lock_err" | grep -oE "No candidates were found for [A-Za-z0-9_.<>!=,*-]+" | head -1)"
        if [ -n "$_first_miss" ]; then
            verdict_pending "C3 第一张多米诺: $_first_miss"
        else
            verdict_pending "C3 解算失败(报错已录入,人工判读)"
        fi
    fi
    rm -rf "$_lt"
else
    verdict_pending "C3 未跑(pixi 不可得)"
fi
say ""

# ── C4 源构建彩排(仅显式要求且仓库在场) ─────────────────────────────
say "== C4 json 源构建彩排(S1) =="
if [ -n "$BUILD_JSON_DIR" ]; then
    if [ "$OS" != "Darwin" ]; then
        verdict_pending "C4 仅真机(rattler-build 按 host 出包,非 darwin 宿主构不出 osx-arm64 产物)"
    elif [ ! -d "$BUILD_JSON_DIR" ]; then
        verdict_fail "C4 --build-json 指向的目录不存在: $BUILD_JSON_DIR"
    elif [ ! -f "$BUILD_JSON_DIR/src/recipe.yaml" ]; then
        verdict_fail "C4 $BUILD_JSON_DIR 不是 json 仓库布局(缺 src/recipe.yaml)"
    elif ! command -v rattler-build >/dev/null 2>&1; then
        verdict_pending "C4 rattler-build 不在 PATH(pixi global install rattler-build 后重跑)"
    elif [ ! -x "$(command -v mojo)" ] && [ -z "$MOJO_ENV_BIN" ]; then
        verdict_pending "C4 需要 --install-mojo 先行(recipe 的 mojo precompile 步要用 mojo)"
    else
        # S1 彩排:真构建,不发布。
        # ⚠️ env 必须对齐 json recipe 的 build/run pin(mojo>=1.2.0,<2 与
        # max>=26.7.0,<27):mojoc 与编译器版本绑定,1.0.0 预编译的包装进
        # mojo>=1.2 即 older-than-compiler;且 json.gpu eager import max.gpu,
        # precompile 时 lib/mojo 里必须有 max.mojoc。第二轮真机已证。
        _jt="$(mktemp -d)"
        write_probe_project "$_jt" "osx-arm64" "$CHANNELS" "mojo = \">=1.2.0,<2\"
max = \">=26.7.0,<27\""
        if (cd "$_jt" && "$PIXI_BIN" install >/dev/null 2>&1); then
            MOJO_ENV_BIN="$_jt/.pixi/envs/default/bin"
            say "C4 使用 json pin 的 mojo: $(PATH="$MOJO_ENV_BIN:$PATH" mojo --version 2>&1 | head -1)"
        else
            verdict_fail "C4 json pin 的 mojo(>=1.2.0,<2)在 osx-arm64 装不上——上游通道缺口,先于构建问题"
            rm -rf "$_jt"
            _rb_log=""
            FAIL_NOTE="C4 未到构建步"
        fi
        if [ -n "${MOJO_ENV_BIN:-}" ]; then
            say "C4 进入 $BUILD_JSON_DIR/src 构建(rattler-build build)……"
            # rattler-build 的 build/test env 默认只看 conda-forge + 本地
            # output,mojo/max 根本不在 conda-forge——必须显式传频道
            # (第三轮真机实录:No candidates for mojo >=1.2.0,<2)。与 json
            # dev 树 `pixi run build` 的 -c 参数同源。
            _rb_ch=""
            for c in $CHANNELS; do
                _rb_ch="$_rb_ch -c $c"
            done
            _rb_log="$OUT.build.log"
            if (cd "$BUILD_JSON_DIR/src" && PATH="$MOJO_ENV_BIN:$PATH" rattler-build build --recipe recipe.yaml $_rb_ch) > "$_rb_log" 2>&1; then
                verdict_pass "C4 json osx-arm64 构建成功(产物在 output/,未发布)"
            else
                say "C4 完整构建日志: $_rb_log"
                tail -40 "$_rb_log" | sed 's/^/        /' | tee -a "$OUT" >/dev/null
                verdict_fail "C4 构建失败(日志尾部已录入——这就是 S1 的真机卡点)"
            fi
        fi
    fi
else
    verdict_pending "C4 未跑(未给 --build-json;S1 启动时务必带此参数彩排一次)"
fi
say ""

# ── C5 flare 源构建彩排(S2) ──────────────────────────────────────────
# flare 的 mac 卡点在 2026-11-05 已预修三处(recipe: gcc 条件化 / 预编译
# 弃 pixi run / host 加 json——file-scope `from json import` 是预编译期
# 真依赖,旧注释"惰性引用"是错的)。彩排的意义剩:clang+rust 在 mac 上
# 真编 5 个 FFI shim、MODULAR_HOME/-I 在真机的解析行为。json 产物来自
# C4 的本地 output(当频道喂给 rattler-build)——发布前的唯一 osx 来源。
say "== C5 flare 源构建彩排(S2) =="
if [ -z "$BUILD_FLARE_DIR" ]; then
    verdict_pending "C5 未跑(未给 --build-flare;S2 启动时带此参数,且需先给 --build-json)"
elif [ "$OS" != "Darwin" ]; then
    verdict_pending "C5 仅真机(rattler-build 按 host 出包)"
elif [ ! -d "$BUILD_FLARE_DIR" ] || [ ! -f "$BUILD_FLARE_DIR/src/recipe.yaml" ]; then
    verdict_fail "C5 $BUILD_FLARE_DIR 不是 flare 仓库布局(缺 src/recipe.yaml)"
elif ! command -v rattler-build >/dev/null 2>&1; then
    verdict_pending "C5 rattler-build 不在 PATH"
elif [ -z "${MOJO_ENV_BIN:-}" ] || [ -z "$BUILD_JSON_DIR" ]; then
    verdict_pending "C5 需要 C4 先行(--build-json):mojo 构建环境与本地 json 产物都由 C4 产出"
else
    _json_out="$BUILD_JSON_DIR/src/output"
    _json_con="$(ls "$_json_out"/*/*.conda "$_json_out"/*.conda 2>/dev/null | head -1)"
    if [ -z "$_json_con" ]; then
        verdict_pending "C5 缺本地 json 产物(C4 构建失败或 output 为空)——flare 预编译需要 json.mojoc"
    else
        say "C5 使用本地 json 产物: $_json_con"
        say "C5 进入 $BUILD_FLARE_DIR/src 构建(rattler-build build)……"
        _rb_ch=""
        for c in $CHANNELS; do
            _rb_ch="$_rb_ch -c $c"
        done
        _rb_log="$OUT.build5.log"
        if (cd "$BUILD_FLARE_DIR/src" && PATH="$MOJO_ENV_BIN:$PATH" rattler-build build --recipe recipe.yaml $_rb_ch -c "$_json_out") > "$_rb_log" 2>&1; then
            verdict_pass "C5 flare osx-arm64 构建+发布门全绿(S2 彩排完成)"
        else
            say "C5 完整构建日志: $_rb_log"
            tail -40 "$_rb_log" | sed 's/^/        /' | tee -a "$OUT" >/dev/null
            verdict_fail "C5 构建失败(日志尾部已录入——这就是 S2 的真机卡点)"
        fi
    fi
fi
say ""

# ── C6 nova 源构建彩排(S3 前哨) ──────────────────────────────────────
# nova recipe 已是直调 mojo 形态(无 pixi run 坑),但预编译解析 json/flare
# 靠"mojo 与 json/flare 同 env"(发布 CI 的 pixi env 形态)——这里镜像之:
# env 里装 mojo/max/json/flare,json/flare 来自 C4/C5 本地产物频道。
# ⚠️ 已知 S3 前置:nova recipe 的 run pin 全部过期(mojo<1.1 / json<0.2 /
# flare<0.4),与 json 0.2.1 的 mojo>=1.2 冲突,发布前必须 bump 对齐;
# 本彩排只验构建,不受 run pin 影响(无 tests 段)。
say "== C6 nova 源构建彩排(S3 前哨) =="
if [ -z "$BUILD_NOVA_DIR" ]; then
    verdict_pending "C6 未跑(未给 --build-nova;需同时带 --build-json 与 --build-flare)"
elif [ "$OS" != "Darwin" ]; then
    verdict_pending "C6 仅真机(rattler-build 按 host 出包)"
elif [ ! -d "$BUILD_NOVA_DIR" ] || [ ! -f "$BUILD_NOVA_DIR/src/recipe.yaml" ]; then
    verdict_fail "C6 $BUILD_NOVA_DIR 不是 nova 仓库布局(缺 src/recipe.yaml)"
elif ! command -v rattler-build >/dev/null 2>&1; then
    verdict_pending "C6 rattler-build 不在 PATH"
elif [ -z "$BUILD_JSON_DIR" ] || [ -z "$BUILD_FLARE_DIR" ] || [ ! -d "$BUILD_JSON_DIR/src/output" ] || [ ! -d "$BUILD_FLARE_DIR/src/output" ]; then
    verdict_pending "C6 缺 C4/C5 本地产物目录——nova 预编译需要 json+flare 的 osx mojoc"
elif [ ! -x "$(command -v pixi)" ]; then
    verdict_pending "C6 pixi 不在 PATH(起 env 装依赖用)"
else
    _nova_out_json="$BUILD_JSON_DIR/src/output"
    _nova_out_flare="$BUILD_FLARE_DIR/src/output"
    _nt="$(mktemp -d)"
    write_probe_project "$_nt" "osx-arm64" "$CHANNELS $_nova_out_json $_nova_out_flare" "mojo = \">=1.2.0,<2\"
max = \">=26.7.0,<27\"
json = \">=0.2.1,<0.3\"
flare = \">=0.4.1,<0.5\""
    if (cd "$_nt" && pixi install >/dev/null 2>&1); then
        NOVA_ENV_BIN="$_nt/.pixi/envs/default/bin"
        say "C6 env 就绪: $(PATH="$NOVA_ENV_BIN:$PATH" mojo --version 2>&1 | head -1) + json/flare 本地产物"
        say "C6 进入 $BUILD_NOVA_DIR/src 构建(rattler-build build)……"
        _rb_ch=""
        for c in $CHANNELS; do
            _rb_ch="$_rb_ch -c $c"
        done
        _rb_log="$OUT.build6.log"
        if (cd "$BUILD_NOVA_DIR/src" && PATH="$NOVA_ENV_BIN:$PATH" rattler-build build --recipe recipe.yaml $_rb_ch -c "$_nova_out_json" -c "$_nova_out_flare") > "$_rb_log" 2>&1; then
            verdict_pass "C6 nova osx-arm64 构建成功(S3 前哨通过;run pin 过期是发布前必办,见段首注释)"
        else
            say "C6 完整构建日志: $_rb_log"
            tail -40 "$_rb_log" | sed 's/^/        /' | tee -a "$OUT" >/dev/null
            verdict_fail "C6 构建失败(日志尾部已录入——这就是 S3 的真机卡点)"
        fi
        rm -rf "$_nt"
    else
        verdict_pending "C6 env 起不来(mojo/max/json/flare @ osx-arm64 解算失败,日志在 $_nt)"
    fi
fi
say ""

# ── 汇总 ──────────────────────────────────────────────────────────────
say "== 汇总 =="
say "PASS=$PASS PENDING=$PENDING FAIL=$FAIL"
if [ "$FAIL" -gt 0 ]; then
    say "OSX_CHAIN_PROBE_FAIL —— 探出真机可行动问题(见上)"
    exit 1
fi
if [ "$PENDING" -gt 0 ]; then
    say "OSX_CHAIN_PROBE_PENDING —— 探到了,但链条未全通(不计通过)"
    exit 0
fi
say "OSX_CHAIN_PROBE_PASS"
exit 0
