#!/usr/bin/env bash
# Nova Zero-Deprecation-Warning Gate
#
# 编译应用入口(拉全 src 依赖闭包)与全部测试文件,把 stderr 中出现的
# Mojo 弃用警告(deprecated)视为失败。弃用警告是机械性回归信号:
# 一旦出现,先清理再合入(见 CONTRIBUTING.md「零警告门禁」)。
#
# Usage:
#   scripts/zero_warning_gate.sh
#
# Exit codes:
#   0 — 无弃用警告
#   1 — 发现弃用警告(或编译失败)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

export LD_LIBRARY_PATH="$PROJECT_ROOT/.pixi/envs/default/lib:$PROJECT_ROOT/src/build:${LD_LIBRARY_PATH:-}"
export CONDA_PREFIX="$PROJECT_ROOT/.pixi/envs/default"
export PYTHONPATH="$PROJECT_ROOT/../mojo-bcrypt"

LOG="$(mktemp)"
TEST_LOG_DIR="$(mktemp -d)"
trap 'rm -f "$LOG"; rm -rf "$TEST_LOG_DIR"' EXIT

# 测试文件的编译并行度。139 个文件串行要 448 s(热缓存,8 核实测 2026-11-04),
# 是整道门禁里最贵的一段;8 路并行 114 s、139/139 全绿且警告零丢失。
# 默认按核数,封顶 8:每个 mojo 编译进程峰值内存不小,核多的机器上开满反而会换页。
# 想复现串行行为(排查并行相关的假绿)用 GATE_JOBS=1。
GATE_JOBS="${GATE_JOBS:-$(nproc)}"
[ "$GATE_JOBS" -gt 8 ] && GATE_JOBS=8
[ "$GATE_JOBS" -lt 1 ] && GATE_JOBS=1

# recipe source 形状校验:rattler-build 把目录 path「内容平铺」到 work 根,
# 若 source 收窄成 `- path: nova`,work/ 将丢失 nova/ 包目录,打包脚本里的
# `mojo precompile nova` 直接失败。0.13.0 期该收窄提交(22960e0)从未真跑
# 打包,发布时才暴露(af9ccc7 回退为 `- path: .`)。此处静态校验:至少一个
# 目录 path 自带 nova/ 子目录(等价于 src 整体平铺),CI 每次合入前兜住同类
# 回归,无需联网真打包。
echo "--- Checking recipe.yaml source keeps nova/ package dir ---"
RECIPE_SHAPE_OK=0
while IFS= read -r p; do
    if [ -d "src/$p/nova" ]; then
        RECIPE_SHAPE_OK=1
    fi
done < <(awk '/^source:/{f=1;next} /^build:/{f=0} f&&/- path:/{sub(/^[[:space:]]*- path:[[:space:]]*/,"");print}' src/recipe.yaml)
if [ "$RECIPE_SHAPE_OK" -ne 1 ]; then
    echo "FAIL: recipe.yaml source 目录 path 平铺后 work/ 无 nova/ 包目录"
    echo "      (打包时 mojo precompile nova 将失败)。请保持 '- path: .'"
    echo "      (src 整体),详见 src/recipe.yaml source 段注释(0.13.0 教训)。"
    exit 1
fi
echo "  recipe source shape OK (nova/ package dir survives rattler flatten)"

# external_call 签名一致性:同一个 libc 符号被两份不同签名的 external_call
# 绑住时,只有在两处同时落进一个编译单元时才会炸(conflicting signature +
# failed to legalize),而单独编任何一个单元都绿 —— 所以不能用「编译通过」来
# 兜住它,只能静态比。nova 的 mmap 就是这样躲了很久(trace/cache 的 arena 写作
# Int64、graceful 写作指针测试全绿,app.run() 一同时触及两边就失败)。
echo "--- Checking external_call signatures agree per C symbol ---"
if ! OUT=$(python3 scripts/check_external_call_signatures.py); then
    echo "FAIL: conflicting external_call declarations"
    echo "$OUT"
    exit 1
fi
echo "  $OUT"

echo "--- Compiling application entry (full src dependency closure) ---"
pixi run mojo build -I src src/main.mojo -o /tmp/nova_gate_bin \
    -Xlinker -L"$PROJECT_ROOT/.pixi/envs/default/lib" -Xlinker -lpython3.14 >>"$LOG" 2>&1

# 全包预编译:覆盖 src 下所有顶层包(flare/json 均已独立发布,
# 经 pixi 依赖从其 flare.mojoc / json.mojoc 解析),比入口闭包更全。
# 注意:precompile 只做类型检查,不实例化方法体——方法体内的弃用警告
# (如 Pointer.__add__)只在实例化时触发,由下方 gate 探针编译覆盖。
echo "--- Precompiling nova package (flare/json via pixi deps) ---"
(cd src && pixi run mojo precompile nova) >>"$LOG" 2>&1

# Gate 探针:强制实例化 tests/src/nova 零引用的底层模块方法体
# (flare.udp.batch / flare.udp.socket / flare.net.socket / json.streaming /
# json.gpu),堵住惰性实例化导致的弃用警告盲区。新增底层模块时在
# scripts/gate_probe.mojo 补锚点。
echo "--- Compiling gate probe (instantiates zero-reference method bodies) ---"
if ! pixi run mojo build -I src scripts/gate_probe.mojo -o /tmp/nova_gate_probe >>"$LOG" 2>&1; then
    echo "FAIL: gate probe failed to compile"
    grep -E "error" "$LOG" | tail -20
    exit 1
fi
rm -f /tmp/nova_gate_probe

echo "--- Compiling all test files ($GATE_JOBS 路并行) ---"

# 单个测试文件的编译:一次一个,由下面那个 pixi 会话批量拉起来。
# test_sqlite_ffi instantiates SQLiteFFIDriver bodies (-lsqlite3) and any
# test that pulls in nova.app instantiates the HTTP/3 thread entry
# (-lpython3.14 for PyGILState).  Harmless when a test needs neither.
#
# 失败写 .fail 标记而不是靠退出码:并行下父进程只 wait -n 收一个,
# 逐个对账容易漏。产物落在本次运行的临时目录里(而不是固定的 /tmp/nova_gate_test_bin),
# 因为并行时同一个输出路径会被多个 mojo 进程抢着写。
cat > "$TEST_LOG_DIR/worker.sh" <<'WORKER'
#!/usr/bin/env bash
set -uo pipefail
f="$1"; logdir="$2"; libdir="$3"
b="$(basename "$f" .mojo)"
if mojo build -I src "$f" -o "$logdir/$b.bin" \
        -Xlinker -L"$libdir" -Xlinker -lpython3.14 -Xlinker -lsqlite3 \
        >"$logdir/$b.log" 2>&1; then
    rm -f "$logdir/$b.bin"
    exit 0
fi
rm -f "$logdir/$b.bin"
: >"$logdir/$b.fail"
exit 1
WORKER

# 整段放进「一次」pixi run:并发的是 mojo 而不是 pixi ——
# 多个 pixi run 同时激活同一个环境会互相抢锁,而且每个都带一份启动开销。
# 编译缓存(share/max/cache)由并发进程共享,这与 tests/run_tests.sh 的
# 并行预编译是同一个前提;实测 8 路 139/139 全绿。
pixi run bash -c '
set -uo pipefail
worker="$1"; logdir="$2"; libdir="$3"; jobs="$4"; shift 4
running=0
for f in "$@"; do
    bash "$worker" "$f" "$logdir" "$libdir" &
    running=$((running + 1))
    if [ "$running" -ge "$jobs" ]; then wait -n || true; running=$((running - 1)); fi
done
wait || true
' _ "$TEST_LOG_DIR/worker.sh" "$TEST_LOG_DIR" "$PROJECT_ROOT/.pixi/envs/default/lib" \
    "$GATE_JOBS" tests/test_*.mojo

FAILED_TESTS=0
for m in "$TEST_LOG_DIR"/*.fail; do
    [ -e "$m" ] || continue
    echo "  [FAIL] compile tests/$(basename "$m" .fail).mojo"
    FAILED_TESTS=$((FAILED_TESTS + 1))
done

# 逐文件日志汇总再扫:并行写同一个文件会让行互相穿插甚至截断,
# 弃用警告就在那堆输出里,丢一行就是一次假绿。
cat "$TEST_LOG_DIR"/*.log >>"$LOG" 2>/dev/null || true
rm -f /tmp/nova_gate_bin

if [ "$FAILED_TESTS" -gt 0 ]; then
    echo "FAIL: $FAILED_TESTS test file(s) failed to compile"
    grep -E "error" "$LOG" | head -20 || true
    exit 1
fi

# 弃用警告特征词。src/ 路径的警告必失败;测试路径的弃用警告同样计为失败。
# 例外:flare 源码树(本分支用 env 内源码遮蔽 flare.mojoc 验证 1.2 迁移)自身
# 的弃用警告会混进 LOG —— 0.4.2 正式发包(mojoc)后不存在这些输出,过滤掉。
DEPRECATED=$(grep -iE "deprecat" "$LOG" | grep -av "lib/mojo/flare/" || true)
if [ -n "$DEPRECATED" ]; then
    echo "FAIL: deprecation warnings found:"
    echo "$DEPRECATED" | head -20
    exit 1
fi

# 弃用之外的一切警告同样致命 —— CONTRIBUTING 的「零警告门禁」本来就写着「lint 0」,
# 只是这道门过去只 grep 了 deprecat,于是另外 48 条告警在仓里躺了很久:no-op `transfer`、
# 走不到的 except、从未被读的初始化,以及三处**文档与签名失配**(参数没写进 Args、
# Args 顺序与签名相反、comptime 参数写进了 Args)。它们都是「写了但没作用」或「文档在说谎」,
# 修法确定 —— 与弃用警告同属一个抽屉,没有道理只拦其中一类。
#
# 唯一会咬人的是 docstring 散文规则:编译器只认 ASCII 的 `.` `!` `?` 与反引号,
# 中文句号 `。` 会让一句完全正常的中文摘要报错;摘要以标识符开头时,编译器看的是第一个
# **字母**(包个反引号才过)。这两条已写进 CONTRIBUTING,存量在 2026-11-04 清零。
WARNINGS=$(grep -a "warning:" "$LOG" | grep -av "lib/mojo/flare/" | grep -av '^$' || true)
if [ -n "$WARNINGS" ]; then
    echo "FAIL: non-deprecation warnings found:"
    printf '%s\n' "$WARNINGS" | head -20
    exit 1
fi

echo "PASS: zero warnings (deprecation + everything else), src + tests"
