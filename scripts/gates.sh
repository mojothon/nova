#!/usr/bin/env bash
# ── 门禁单一入口 ──────────────────────────────────────────────────────
#
# 为什么要有这个脚本：门禁本身是可用的，但**没有人负责跑全**。2026-10-19
# 到 11-03 期间 `gate-no-bare-assert` 一直是红的（它 10-12 就挂进了 ci.yml），
# 两周无人发现 —— 不是门禁失效，是没有一个「一次跑完、红了一眼看见」的入口。
#
# 两种模式：
#   bash scripts/gates.sh          # fast：静态门禁 + 冒烟，分钟级，挂在 pre-push 上
#   bash scripts/gates.sh --full   # full：fast + 零警告 + 文档 + 全量测试，CI 跑这一档
#
# 410 轮：全量测试 (pixi run test) 进 --full 档。此前它只在 ci.yml 的
# test-full job 里跑，本地 gating 看不见 —— 2026-12-07 的 graphql
# / agent-toolkit 两个红就是本地全量才抓到、gates 全程沉默。CI 的
# test-full job 保留作独立兜底（并行 job，wall clock 不增加）。
#
# 实测（2026-11-03，本机 8 核，且同时有一个 CI 作业在抢核）：
#   fast  4.5 s（bare-assert 0.1 / ffi 0.1 / hotpath 2.5 / deprecation 0.05 / version 0.06）
#   full  644 s（+ zero-warning 621 s / doc-snippets 21 s）
# 零警告要真编，是 full 档的全部成本 —— 也是它必须待在 CI 而不在 pre-push 的原因：
# 推送前卡十分钟的钩子，第二天就会被 `--no-verify` 掉。
#
# 一处定义，两处使用：CI 调 `pixi run gates-full`，钩子调 `bash scripts/gates.sh`。
# 谁都不再手写第二份门禁清单 —— 2026-11-03 之前 CI 里那 5 个 step 和开发者
# 本地跑的从来不是同一组，正是「红了没人知道」的一半原因。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2

MODE="fast"
case "${1:-}" in
  "") ;;
  --full) MODE="full" ;;
  -h | --help)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    echo "未知参数：$1（只接受 --full）" >&2
    exit 2
    ;;
esac

# 单道门禁的默认上限。静态门禁是秒级，1800 s 对它们只是「卡死兜底」。
GATE_TIMEOUT="${GATE_TIMEOUT:-1800}"

# 零警告单独给更宽的预算，因为它的成本取决于缓存冷热而不是代码规模：
#   热缓存（.pixi/envs/default/share/max/cache 还在）  621 s
#   冷缓存（actions/checkout 的 git clean -ffdx 把 .pixi 删了，148 个测试全量重编）>1800 s
# 2026-11-03 的 CI 就是这样超时红了一次 —— 红的是超时，不是警告。两个都修：
# 这里给足预算，ci.yml 那边让 .pixi 活过 checkout（clean: false），恢复热缓存。
ZERO_WARNING_TIMEOUT="${ZERO_WARNING_TIMEOUT:-3600}"

keys=()
names=()
cmds=()
budgets=()
add() {
  keys+=("$1")
  names+=("$2")
  cmds+=("$3")
  budgets+=("${4:-$GATE_TIMEOUT}")
}

# ── fast：纯静态，不编译 ───────────────────────────────────────────────
add "bare-assert" "裸 assert" "python3 scripts/check_no_bare_assert.py"
add "ffi-signature" "external_call 签名" "python3 scripts/check_external_call_signatures.py"
add "hotpath" "热路径 evaluate" "bash scripts/hotpath_evaluate_gate.sh"
add "deprecation" "弃用账本" "bash scripts/deprecation_ledger_gate.sh"
add "version-sync" "版本号同步" "bash scripts/check_version_sync.sh"
# 版本号同步只管「精确字符串」（badge/label/version.mojo）；文档里 pixi.toml
# 片段的**依赖约束**是另一回事：`nova = ">=1.0.0,<1.1"` 不含 "5.0.2"
# 这个字符串，上面的门禁看不见，但读者照抄 pixi install 直接解算失败
# （2026-12-08 两份教程实测）。这条门禁读 VERSION 检查约束区间是否覆盖它，
# 扫描面除 docs 外还包括 nova create 模板、CI downstream manifest、仓库 pixi.toml。
add "doc-version" "文档版本约束" "python3 scripts/check_doc_version.py --selftest && python3 scripts/check_doc_version.py"
add "bench-docs" "基准文档同步" "python3 scripts/check_benchmark_docs.py"
# 教程示例用 ORM/SQLite：JIT 的 mojo run 补不上 sqlite3/PyGIL 符号，必须
# build 时带双库链接参数。tutorial_smoke 用 -I src 编译，看不见这条路径。
add "example-tasks" "示例任务链接" "python3 scripts/check_example_tasks.py"
# CLI 预检：wrapper 必须 exit(run_cli()) 传退出码，doctor 必须走 pixi run
# （发布包不提供 nova 可执行文件，直接跑二进制还会让 compiler 项误报）
add "cli-docs" "CLI 预检文档" "python3 scripts/check_cli_docs.py"
# nova create 生成的 manifest 曾装不上（[project]/无 platforms/缺 nova 依赖/
# mojo>=24.5/裸 JIT），单测已断言生成内容，但 CI 没有 test-cli task。
add "cli-unit" "CLI 脚手架单测" "bash tests/run_tests.sh --only test_cli_unit.mojo"
# 单测只断言生成文本；模板引用改名/删除的 API 时仍会绿。这里真编译一遍
# CLI + 生成工程（不 pixi install，无网络），19s 热缓存。
add "scaffold-smoke" "生成工程编译冒烟" "bash scripts/scaffold_smoke_gate.sh" "${SCAFFOLD_SMOKE_TIMEOUT:-900}"
# starter 模板是「复制即用」路径，README/pixi.toml 的提示语也必须真能跑。
add "starter-smoke" "starter 模板编译冒烟" "bash scripts/starter_smoke_gate.sh" "${STARTER_SMOKE_TIMEOUT:-900}"
add "sbom-sync" "SBOM 与 lock 同步" "bash scripts/check_sbom_sync.sh"
add "orm-smoke" "ORM 集成冒烟" "bash tests/run_tests.sh --only test_orm.mojo"
add "http-policy" "出站 HTTP 策略+池断言" "bash tests/run_tests.sh --only test_http_client_policy.mojo"
add "mojo-smoke" "辅助 mojo 编译冒烟" "bash scripts/mojo_smoke_gate.sh" "${MOJO_SMOKE_TIMEOUT:-1800}"
add "python-sdk" "Python SDK 单测" "python3 sdk/python/test_nova_agent.py"
add "pypi-cli" "PyPI starter CLI 单测" "python3 packaging/nova-cli/test_cli.py"

# ── full：多出来的几道都要过编译器/全量 ────────────────────────────────
if [ "$MODE" = "full" ]; then
  add "zero-warning" "零警告" "bash scripts/zero_warning_gate.sh" "$ZERO_WARNING_TIMEOUT"
  add "doc-snippets" "文档片段" "bash scripts/docs_snippet_smoke.sh"
  add "doc-refs" "文档引用" "python3 scripts/docs_ref_check.py"
  add "seo-docs" "SEO 教程与 sitemap" "python3 scripts/check_seo_docs.py"
  add "showcase-docs" "社区案例模板与入口" "python3 scripts/check_showcase_docs.py"
  # make:model 生成的模型 API 漂移字符串断言看不见；编译驱动是分钟级，
  # 比 create 入口冒烟（秒级，已在 fast 档）贵得多，因此只放 full。
  add "model-smoke" "生成模型编译冒烟" \
    "bash scripts/scaffold_smoke_gate.sh --model" "${MODEL_SMOKE_TIMEOUT:-900}"
  # 本地热缓存实测 ~12 min（冷缓存翻倍）——必须走 pixi task，裸 bash
  # 调 run_tests.sh 时 MOJO_BIN 会落到没有 stdlib 的 mojo（ci.yml 同坑）。
  add "full-suite" "全量测试" "pixi run test" "${FULL_SUITE_TIMEOUT:-2700}"
fi

echo "门禁（$MODE）：${#names[@]} 道"
echo

fail=0
results=()
durations=()

for i in "${!names[@]}"; do
  key="${keys[$i]}"
  label="${names[$i]}"
  budget="${budgets[$i]}"
  start=$(date +%s%N)
  out=$(timeout "$budget" bash -c "${cmds[$i]}" 2>&1)
  rc=$?
  elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
  durations+=("$elapsed")

  if [ $rc -eq 0 ]; then
    printf '  ✅ %-14s %6d ms   %s\n' "$key" "$elapsed" "$label"
    results+=("pass")
  else
    fail=1
    if [ $rc -eq 124 ]; then
      printf '  ⏱️  %-14s %6d ms   %s（超时 >%ss）\n' "$key" "$elapsed" "$label" "$budget"
      results+=("timeout")
    else
      printf '  ❌ %-14s %6d ms   %s\n' "$key" "$elapsed" "$label"
      results+=("fail")
    fi
    # 只留尾部：编译器报错的关键行在最后，全量刷屏会把下一道门禁挤没
    printf '%s\n' "$out" | tail -n 25 | sed 's/^/     │ /'
    echo
  fi
done

total=0
for d in "${durations[@]}"; do total=$((total + d)); done

echo
if [ $fail -eq 0 ]; then
  echo "全部通过（$MODE，${#names[@]} 道，${total} ms）"
else
  echo "有门禁未通过 —— 先修再推（$MODE，${#names[@]} 道，${total} ms）"
fi

# GitHub Actions 的作业摘要：红灯在运行页首屏就能看见，不用翻日志
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### 门禁（$MODE）"
    echo
    echo "| 门禁 | 结果 | 耗时 |"
    echo "| :--- | :--- | ---: |"
    for i in "${!names[@]}"; do
      case "${results[$i]}" in
        pass) mark="✅" ;;
        timeout) mark="⏱️ 超时" ;;
        *) mark="❌" ;;
      esac
      echo "| ${keys[$i]}（${names[$i]}） | $mark | ${durations[$i]} ms |"
    done
    echo
    echo "合计 ${total} ms"
  } >>"$GITHUB_STEP_SUMMARY"
fi

exit $fail
