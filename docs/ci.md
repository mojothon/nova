# CI 与自托管 Runner

这一页回答一个具体问题：**nova 的门禁究竟在哪里被执行过？** 答案曾长期是「只在 maintainer 本机」，
而这件事本身一度没有第二个人能发现 —— 因为 CI 的红灯在本地是看不见的。

## 一、现状：hosted runner 仍起不来，已改走自托管

`.github/workflows/ci.yml` 有 8 个 job（编译门禁、文档严格构建、core / protocol / agent 三组测试、
教程 smoke、性能回归、夜间下游验证），`docs-pages.yml` 还有 1 个。它们**每次 push 都会被触发**。

**2026-09-29 及之前：每一次都起不来。** 全部是 `0s` / `not started`，四到六秒内结束。
失败原因不在配置里，GitHub 给出的 annotation 是：

> The job was not started because recent account payments have failed or your spending limit needs to be increased.

即**账号侧的账单/支出限额问题**，GitHub 因此拒绝启动 hosted runner。那段时间意味着：

- 仓库里的门禁写得再严，**没有一处被执行过**；
- 「项目是否健康」这件事的真相只有一个副本 —— maintainer 的本机；
- 而这类沉默失败很难被发现：push 不会变红，`gh run list` 才会显示 `failure`。

**2026-10-09 起：job 已经被真正执行。** 装了自托管 runner（`nova-ci-1`，见第三节）后，问题从
「起不来」变成了「起来了但在跑」。账单问题**本身仍未解决** —— hosted runner 依旧被拒，只是自托管
不消耗 Actions 计费分钟，绕得过去。

**2026-10-09 晚：第一次完整跑绿（run 37875138677）。** 8 个 job 中 **6 个 success、2 个 skipped**
（`downstream-verify` 仅 nightly/manual、`benchmark` 仅 manual）。`Compile gate` 七步全绿，包括最慢的
`Zero-deprecation-warning gate`（本地冷跑 >10min —— 它要预编译 nova 包并把所有测试文件逐个编一遍）。
⇒ **门禁闭环至此已被一次成功的 CI 运行证明**；先前「自托管只解决起得来、不解决会不会过」的判断已被推翻。

⇒ 账单仍是唯一干净的出路：修好后删掉 `CI_RUNNER` 变量即可回到 hosted runner，那才是真正的第二个执行点。

ℹ️ 那 2 个 skipped job 后来也被 `workflow_dispatch` 手动触发过一次（run 37887964422），**两个都是红的**
—— 都是「从未被执行过」那一类 bug，见第六节。修好后同一天的 run **37894874333** 里
**8 个 job 全部 success**：这是第一次 8 个 job 都被执行且通过，也是第一次一次 skipped 都没有。

**2026-10-09 晚：第一个绿灯出现。** `Docs build gate (mkdocs --strict)` 连续两次 `success`
（run 37820477272、37867269389）—— 本仓库 CI 史上第一个真正跑完且通过的 job，也说明文档自身在
`--strict` 下是干净的。同一批里 `Compile gate` 仍失败，但**性质已经变了**：不再是「起不来」，
而是 `actions/checkout` 的 `git fetch` 连不上 github.com（`GnuTLS recv error (-110)` /
`Failed to connect to github.com port 443`，重试三次均超时）。即**卡在本机出网，不是卡在配置**。

## 二、三条路（按推荐顺序）

| # | 做法 | 是不是「不在这台开发机上」 | 代价 |
|---|---|---|---|
| ① | 修账单 / 调高支出限额 | ✅ GitHub 自己的机器 | 去 Settings → Billing 处理即可，无需改任何配置 |
| ② | 在**另一台**机器上装自托管 runner | ✅ | 需要一台常开的机器（云主机、旧台式机、NAS 都行） |
| ③ | 在**开发本机**上装自托管 runner | ❌ 仍是同一台机器 | 零成本，但价值见下 |

**自托管 runner 不消耗 Actions 计费分钟**，所以账单问题挡不住它 —— 这是它在当下唯一能立刻生效的原因。

⚠️ 先说清 ③ 的边界：装在本机的 runner **不是**第二个执行点，同一台机器上的绿灯无法证明「换台机器也能过」。
但它仍值得装，因为它把门禁从「我记得跑一下」变成「push 就跑」，而且每次都是**全新 checkout** ——
本地工作区里那些没提交的文件、改了一半的依赖，都进不了这次运行。它能挡住的是「忘了跑」和「脏工作区」，
挡不住的是「只有我的机器能过」。

## 三、装一台自托管 runner

在一台**你自己控制**的 Linux x64 机器上执行（下面命令里的版本号可以换成最新版，第二条命令会取到它）。

⚠️ **先确认目录里没有别人的 runner。** `~/actions-runner` 在这台机器上**已被另一个项目占用**
（`nostos` 的 `nostos-dev`，GitHub 上在册 offline）。照旧命令装会**覆盖掉它**，而 `config.sh` 不拦你。
nova 因此用独立目录 `~/actions-runner-nova`：**一个仓库一个目录，别共用。**
（判断方法：目标目录里若有 `.runner`，看一眼里面的 `gitHubUrl` 指向哪个仓库。）

⚠️ **单连接下载极慢。** GitHub release 实测只有 **~26 KB/s**（217 MB 要两个多小时）。改用 **16 路
`curl --range` 分段并行**可到 ~500 KB/s（约 7 分钟），快约 20 倍：按字节区间切成 16 段并发下载，
文件名零填充（`p00`…`p15`）后 `cat p*` 顺序合并，合完先 `tar tzf` 校验再解包。

```bash
# 1) 取最新 runner 版本号(只读命令,可安全执行)
RUNNER_VER=$(gh api repos/actions/runner/releases/latest --jq .tag_name)
RUNNER_VER=${RUNNER_VER#v}

# 2) 下载并解包 —— 目录用本项目专属的(别用 ~/actions-runner,见上方警告)
mkdir -p ~/actions-runner-nova && cd ~/actions-runner-nova
curl -o runner.tar.gz -L \
  "https://github.com/actions/runner/releases/download/v${RUNNER_VER}/actions-runner-linux-x64-${RUNNER_VER}.tar.gz"
tar xzf runner.tar.gz

# 3) 取注册 token(一小时内有效;换成你的仓库)
TOKEN=$(gh api -X POST repos/mojothon/nova/actions/runners/registration-token --jq .token)

# 4) 配置 —— --labels 里的 nova-ci 是自定义标签,下面设 CI_RUNNER 时要用到它
./config.sh --url https://github.com/mojothon/nova --token "$TOKEN" \
  --labels nova-ci --name nova-ci-1 --unattended

# 5) 装成服务,开机自启
sudo ./svc.sh install && sudo ./svc.sh start
```

装服务需要 `sudo`。**若 `sudo` 要密码**（非交互环境拿不到），直接前台跑即可 —— 效果一样，
而且天然以普通用户身份运行，正是第五节的安全要求，不是妥协：

```bash
nohup ./run.sh > /tmp/runner.log 2>&1 &
```

⚠️ 代价是**开机不自启**：`nohup` 起来的进程，机器重启或它自己崩掉之后不会回来（对策见下面「保活」）。
确认是否上线：

```bash
gh api repos/mojothon/nova/actions/runners --jq '.runners[] | "\(.name) | status=\(.status)"'
# 看到 nova-ci-1 | status=online 即可
```

### 保活：让 runner 在重启 / 崩溃后自己回来

前台 `nohup` 唯一的洞是**停了没人知道** —— push 不会变红，只有 `gh run list` 才看得出夜跑断了
（正是第一节里那种沉默失败）。补一条 cron 就够了：每 10 分钟查一次，没在跑就拉起，
**重启与崩溃两种情况都覆盖**（不写 `@reboot` 是为了避免开机时两条同时触发、互相抢着启动）。

```bash
crontab -e    # 加这一行，目录换成你自己的 runner 目录
*/10 * * * * /usr/bin/pgrep -f 'Runner[.]Listener' >/dev/null || (cd $HOME/actions-runner-nova && nohup ./run.sh >> /tmp/runner-cron.log 2>&1 &)
```

⚠️ **模式别写成 `Runner.Listener`。** `pgrep -f` 会连 cron 自己那条 `sh -c` 一起匹配上 ⇒ 判定永远是
「已在跑」，保活**永不触发**。实测对照：错写法会匹配到 `sh -c pgrep -af 'Runner.Listener'` 自身。
用 `Runner[.]Listener` 这种字符类写法规避 —— 正则只匹配真进程，不匹配命令行里那段字面文本。

实测（2026-10-10，nova 这台机器）：`pkill -f 'actions-runner-nova/bin/Runner[.]Listener'` 杀掉后
GitHub 侧转为 `offline`，**5.5 分钟后**被 cron 拉起并 `√ Connected to GitHub`。中断上限就是一个
cron 周期（10 分钟），且只在这台机器上验过。

ℹ️ 这条 cron 只保证「进程在」，不保证「job 能过」—— 后者仍然靠 run 变红来暴露。

`./config.sh` 的注册 token 也能在 GitHub 网页上拿到：Settings → Actions → Runners → New self-hosted runner。

## 四、让 workflow 用上它

所有 job 的 `runs-on` 都写成了：

```yaml
runs-on: ${{ vars.CI_RUNNER || 'ubuntu-latest' }}
```

**不设 `CI_RUNNER` 时行为与改动前完全一致**（GitHub-hosted），设了才切到自托管。设成上一步的标签：

```bash
gh variable set CI_RUNNER --body "nova-ci"
```

（或仓库 Settings → Secrets and variables → Actions → Variables 里新建。）

设好之后推送一次，确认绿灯真的来自那台机器：

```bash
gh run watch          # 或 gh run list --limit 5
```

## 五、安全提醒

自托管 runner 会**执行仓库里的任意代码**，并持有该仓库的写权限 token。因此：

- 只装在你自己控制的机器上，不要装在常有人登录的共享机器；
- 本仓库是私有的，风险主要来自能推送的人 —— 但这条不该被当作「所以无所谓」；
- 若机器上是 root 跑的 runner，一次恶意 workflow 就是一次整机失守。建议用专用低权限用户跑上文的 `svc.sh`。

## 六、已经验证的 / 仍然没验证的

✅ **`vars.CI_RUNNER` 已实跑验证可用**（2026-10-09，run 37816868292）：设了 `CI_RUNNER=nova-ci` 之后，
Compile gate、Docs build gate、Downstream package verify 三个 job 的 `runner_name` 都确实是 `nova-ci-1`。
即 `runs-on` 里可以用 `vars` context —— GitHub 在 `runs-on` 中限制的是 `env`，不是 `vars`。

✅ **绿灯已证明**（2026-10-09，run `37875138677`，细节见第一节）：8 个 job 中 6 success / 2 skipped，
`Compile gate` 七步全绿。

### 那两个「平时 skipped」的 job：首次 dispatch 就各揪出 bug

用 `gh workflow run ci.yml`（run 37887964422）把 `downstream-verify` 与 `benchmark` 拉起来跑了一次 ——
这是它们**历史上第一次真正执行**，双双失败，且失败原因都不是网络：

**`downstream-verify`**
1. **lock 校验表达式抓空 ⇒ job 必然 FAIL。** `pixi.lock` 里 nova 那一行实际是
   `- conda: https://prefix.dev/mojo-force/linux-64/nova-5.0.0-hb0f4dca_0.conda`，而 ci.yml 找的是
   `url: "https://repo.prefix.dev/mojo-force/..."` —— 宿主少了 `repo.`、字段是 `conda:` 而非 `url:`。
   装包一直是对的（那次就正确锁到了 nova-5.0.0，与 `VERSION` 一致），错的只是这条校验。已改成不依赖
   宿主前缀与字段名的写法。
2. **mojo 没带上界 ⇒ smoke 编译必崩。** 干净下游解析到 `mojo 1.1.0-release`，而 nova 5.0.0 是拿
   `mojo 1.0.0` 预编译的 ⇒ `Mojo precompiled file is incompatible with the current version of the Mojo
   compiler`。根因是 nova recipe 的约束是 `mojo >=1.0.0,<2,!=1.1.0.dev*` —— 排得掉 `1.1.0.dev*`，却排不掉 1.1.0 final —— ⚠️ **真实用户 `pixi add nova`
   也会踩到**，只能靠文档教的 `mojo>=1.0.0,<1.1` 自救。已在 gate 生成的 `pixi.toml` 里按文档的写法钉住
   （recipe 上界不动）。

**`benchmark`**
3. **`sudo apt-get install -y wrk` 无条件执行。** GitHub-hosted 有免密 sudo，自托管这台 **sudo 要密码**
   ⇒ `sudo: a password is required` 直接 exit 1 —— 而本机 `wrk` 早就装在 `/usr/bin/wrk`。已改成
   「先 `command -v wrk`；没有且能 `sudo -n` 才装」。

⋆ 三个同属一类：**CI 没跑到过的步骤，其正确性为零。** 修完后先在本地照抄 ci.yml 的 `run` 原文复跑，
再用 dispatch 在真实 runner 上复验（run 37894874333）—— **两个 job 均已转绿**：

| 门槛 | CI 实测（run 37894874333） | 本地复跑（同一台机器、交互式负载下） |
|---|---|---|
| downstream：锁定 + smoke | 锁到 `nova-5.0.0`（mojo 解析为 1.0.0）、`nova smoke test: ok` | 同 |
| benchmark raw-connect ≥ 5,000 | **11,506 QPS** | 9,058 QPS |
| benchmark wrk keep-alive ≥ 60,000 | **283,119 QPS** | 156,222 QPS |

⚠️ 两列**不可互比**：同一台机器不同时刻的负载差异很大（跑 wrk 时本机还有桌面与其他进程），
各自只用来说明「过了门槛」，不能拿来算差距。

✅ **2026-10-09 夜间：`downstream-verify` 首次无人值守自动执行即通过**（run `37918721211`，由 cron
`17 3 * * *` 的 `schedule` 触发，该 run 7 success / 1 skipped）：干净下游 `pixi install` 后锁到
`nova-5.0.0-hb0f4dca`（来自 `prefix.dev/mojo-force`），smoke 输出 `nova smoke test: ok`，全程 58 秒
—— 快是因为 pixi 包缓存命中，验证本身一步没少。⇒ 这个 job 现在**两种触发方式各绿一次**
（dispatch + nightly）。

⚠️ **定时不定点**：cron 写的是 UTC 03:17，但已观察到的三次 `schedule` 运行实际启动于 UTC 10:18–10:38
（GitHub 侧延迟约 7 小时）。`gh run list --event schedule` 显示的是实际时间，**别按 cron 时间去等**。

⚠️ 至此**只剩 `benchmark` 一个 job 从未在定时路上跑过** —— 它的 `if` 只认 `workflow_dispatch`，
nightly 里必然 skipped。它只被手动执行过一次且已绿，所以「它是对的」的证据至今只有一次。

📌 **2026-10-10 决定：保持手动，不挂进 nightly。** 理由：schedule 实际触发时间是本地 18:18–18:38
（cron 写 UTC 03:17，GitHub 侧延迟约 7 小时），正是机器上有人的时段；拿忙时负载去撞固定的 QPS 门槛
（raw-connect ≥ 5,000、wrk ≥ 60,000），等于给夜跑埋一个偶发红灯。要复验就 `gh workflow run ci.yml`。

### 另一个 workflow：`docs-pages.yml` 也已执行过一次

✅ **2026-10-10，run `38011902684`（手动 dispatch）**：`Build docs` 那步绿，停在 `configure-pages`
报 `Get Pages site failed` / `HttpError: Not Found` —— 即 **Pages 未启用**，与该文件头部列出的
第 2 条前提一致，**不是 workflow 写错**（「暂不公开发布」的决定不变）。

它第一次跑就揪出一个真 bug：**`mkdocs build --site-url` 这个选项根本不存在**（mkdocs 1.6.1 实测
`No such option '--site-url'. Did you mean '--site-dir'?`，exit 2）。原写法从未被执行过，所以一直
没暴露 —— 启用 Pages 那天就是它第一次运行时，届时第一步就红。已改为生成一份只多出 `site_url` 的
覆盖配置（mkdocs.yml 里没有 `site_url`：站点地址还没定，不想先写死一个不存在的）。

⋆ 同一类：**没跑到过的步骤，正确性为零** —— 这次是第 7 个同类 bug。

⚠️ **本机限制**：自托管 runner 没有免密 sudo ⇒ 任何依赖 `sudo` 的步骤在 self-hosted 上都会失败，
且表象伪装成「ci.yml 写错了」。写 workflow 时不能假定两种 runner 能力一致。

若 `vars.CI_RUNNER` 在你的环境里不生效，把 `vars.CI_RUNNER || 'ubuntu-latest'` 直接替换成固定标签即可，
其余步骤不受影响。

**顺带修掉了 `ci.yml` 里三个从没被执行过、所以从没暴露的 bug**（前两个在第一次真跑时现形，第三个
是本地照抄 ci.yml 的命令行实跑才逼出来的；细节见 CHANGELOG）：

1. `uses: prefix-dev/setup-pixi@v0.8` —— **该版本不存在**（实际有 `v0.8.1`…`v0.8.14`、`v0.11.0`），
   除 `docs-build`（唯一不用 setup-pixi 的 job）外 7 个 job 全部在 `Set up job` 阶段失败。已改 `v0.8.14`。
2. setup-pixi 默认装到 `~/.pixi/bin/pixi`，而 runner 与开发机同机、那里已经有了一个 ⇒
   `Destination file path ... already exists`。已加 `pixi-bin-path` 指向 runner 专属临时目录，
   并设 `post-cleanup: false`（默认清理会删 `~/.cache/rattler` 上万文件，触发本机批量删除保护并报错）。
   ✅ **验证到了一半**：加完之后 pixi 确实下载到了新路径（run 37869575357，`_work/_temp/pixi-bin`
   一路长到 41MB），但随后在 ~26KB/s 的网络下 `aborted`、重试 `ETIMEDOUT` —— **路径修对了，
   下载本身扛不住**。对策见下。
3. ⭐ **`Compile gate` 的 `mojo build` 少了必需的链接参数** ⇒ `undefined reference to
   PyGILState_Ensure'`、`failed to link executable`。**这个 job 从来就没有通过的可能。**
   CI 从未跑到这一步，所以只有本地照抄命令行才揪得出来（不带这三个参数 = 必失败，带上 = 16s 编出
   1.9M 产物）。已给三处 `mojo build` 补上 `-Xlinker -L"$PWD/.pixi/envs/default/lib"
   -lpython3.14 -lsqlite3`（配方同 `scripts/zero_warning_gate.sh:63`）；representative tests 另补
   `-o /tmp/...`，原先不带 `-o` 时产物会掉在工作区根目录（实测生成 `./test_router`）。

**针对第 2 项的对策：自托管不再走 setup-pixi。** 它内部是 `downloadTool(dest)` —— dest 存在就报错，
不存在就一定把 ~33MB 二进制重下一次。故 7 个 job 各加一步：设了 `vars.CI_RUNNER` 时把
`~/.pixi/bin` 放进 PATH、跳过 setup-pixi；没设（GitHub-hosted）时行为与改动前完全一致。
⚠️ 本机 pixi 曾在回收站里躺着（`~/.local/share/Trash/files/pixi`），于 2026-10-09 恢复到
`~/.pixi/bin/pixi`（0.81.0）—— 它若再次消失，CI 会用 `::error` 明说，不会退化成莫名的
`command not found`。自托管 runner 一次只跑一个 job，所以 `Downstream verify` 这类耗下载的 job
会把后续 job 堵在 queued。

## 七、红灯怎么被发现（2026-11-03，起因是一次两周的红灯）

**事故**：`gate-no-bare-assert` 从 10-19 起一直是红的（它 10-12 就挂进了 `ci.yml`），到 11-03
才被发现；`docs-snippet-smoke` 更久 —— 它压根不在 CI 里。两个门禁本身都是对的，坏的是**流程**：
「跑哪些门禁」散落在五个 step 和开发者各自的命令行里（本地跑的那组和 CI 跑的那组从来不是同一组），
而红灯只出现在一个没有人会主动打开的地方。

**现在的三处改动**

1. **一份定义**：`scripts/gates.sh` 是唯一门禁清单，`pixi run gates`（5 道静态）/ `pixi run gates-full`
   （+ 零警告 + 文档片段）。CI 调 `gates-full`，本地钩子调 fast 档 —— 同一份定义，不再各写一套。
   中途某道红不会中断其余门禁（一轮就能看到所有问题），退出码非零，逐道结果同时写进
   `$GITHUB_STEP_SUMMARY`，红灯在运行页首屏可见。

2. **推送前先红**：`bash scripts/install_hooks.sh` 把 `.githooks/pre-push` 复制进 `.git/hooks/`
   （**不写 `core.hooksPath`** —— 改 git config 是隐式的、会影响所有分支和工具；复制是显式的，
   `ls .git/hooks/pre-push` 一眼可见）。钩子只跑 fast 档，实测 4.5 s；`git push --no-verify`
   或 `NOVA_SKIP_GATES=1 git push` 可绕过。

   > 为什么钩子只跑静态门禁：零警告在抢核时实测 621 s（并行化后 203–284 s，仍够卡住一次 push）。推送前卡十分钟的检查，第二天就会被
   > `--no-verify` 掉，而一个被习惯性绕过的钩子比没有钩子更糟 —— 它让人以为自己有保护。

3. **CI 一步**：build job 原来那五个独立 step 合成一步 `pixi run gates-full`。少了个 step 的
   失败粒度，但换到「CI 与本地跑的是同一组」和一张摘要表 —— 这一权衡在 11-03 的红灯里被证明值得。

**实测（2026-11-03，本机 8 核，同时有一个 CI 作业在抢核）**

| 档 | 门禁 | 耗时 |
| :--- | :--- | ---: |
| fast | bare-assert / ffi-signature / hotpath / deprecation / version-sync | 4.5 s |
| full | 以上 5 道 | 23 s |
| full | zero-warning | 621 s |
| full | doc-snippets | 21 s |

单道超时 `GATE_TIMEOUT` 默认 1800 s。按「机器永远空闲」设 900 s 的话，这次 621 s 已经贴着上限 ——
紧凑的超时只会换来假红。

**同一天的第二盏红灯：超时，而不是警告**。`gates-full` 第一次真跑进 CI 就超时（1800 s 用尽），
但日志里没有一条弃用警告 —— 冷热缓存差了三倍：本机跑到 621 s 靠的是 `.pixi/envs/default/share/max/cache`
里的 Mojo 编译缓存，而 `actions/checkout` 默认 `clean: true`（= `git clean -ffdx`）会在每次运行开始时
把整个 `.pixi` 删掉，于是 148 个测试文件全量冷编译，>1800 s 也编不完。两处都修：

1. **让缓存活过 checkout**：`ci.yml` 里 9 处 `actions/checkout` 全部 `clean: false`。runner 与开发机同机，
   工作区目录在两次运行之间是同一个，`.pixi`、`.cache/nova-tests/` 这些未跟踪产物因此能复用；
   已跟踪文件的删除/改动仍由 `git checkout --force` 处理，不受影响。
2. **给编译型门禁单独预算**：`ZERO_WARNING_TIMEOUT` 默认 3600 s（静态门禁仍用 `GATE_TIMEOUT`）。
   零警告的成本取决于缓存冷热，不取决于代码规模 —— 一个预算套所有门禁，红的是超时，不是问题本身。

> 教训：门禁的**超时**和门禁的**断言**要分开报。那天 CI 给的是「zero-warning ⏱️ 1800004 ms」，
> 单看摘要格式很像一条真红；不翻日志根本看不出它一直在编译、一条警告都没有。

**2026-11-03 晚：把最贵的那一段从串行改成并行（621 s → 175 s）。** 零警告要逐个编译 139 个测试文件，
串行时 448 s 全在等编译器，8 核机器只用满 1 核。现在整段包在**一次** `pixi run bash -c` 里，由它并发
拉起 `mojo build`：测试段 448 s → 114 s，加上入口编译 + `mojo precompile` + 探针，整道门禁 CI 里
**174 673 ms**（run 41621502881）、本地空闲 203 s、有作业抢核 284 s（`user` 9m28s —— CPU 总量没变，
只是叠起来了）。默认并行度 `GATE_JOBS=$(nproc)`、封顶 8（每个编译进程峰值内存不小，核多的机器开满
反而会换页），`GATE_JOBS=1` 复现串行行为。

两个细节不做就会换来假绿：

1. **并发的是 mojo，不是 pixi**：多个 `pixi run` 同时激活同一个 env 会抢锁，所以是「pixi 里跑并行编译
   子进程」，不是「并行跑 pixi」。
2. **逐文件日志，最后 `cat` 汇总再扫警告**：并行写同一个日志文件会让行互相穿插甚至截断，而弃用警告
   就在那堆输出里 —— 丢一行就是一次假绿。同理编译产物 `-o` 指向本次运行的临时目录，不能再共用一个
   `/tmp/nova_gate_test_bin`（并行时多个进程会抢着写同一路径）。

验证（热缓存、故意破坏确认会红）：一个能编译通过但用了 `init_pointee_copy` + 位置索引 `p[0]` 的测试
文件 ⇒ 报出两条弃用警告、退出 1；一个语法错误的文件 ⇒ `[FAIL] compile tests/…`；删掉后 139 个并行全绿。

**2026-11-04：从「零弃用」扩成「零告警」。** CONTRIBUTING 一直写着「lint 0」，而这道门只 grep 了
`deprecat` —— 两者之间躺着 48 条告警：no-op 的 `transfer`（`return f()^`）、包住没有 `raises` 的调用的
`except`（永远走不到）、try/except 双分支都覆盖的初始化（值从不被读），以及三处**文档与签名失配**
（`app.any` 的 `python_free` 没写进 Args、`McpClient.__init__` 的 Args 顺序与签名相反、
`schema_json_fragment` 把 comptime 参数 `T` 放进 `Args:`）。存货当天清零（tests 32 条 + src 11 条），
门禁随之把 `grep -iE deprecat` 换成「任何 `warning:` 都失败」。

刻意没有给 docstring **散文**规则开口子（曾考虑过「这类只通报不拦」）：`。` 那一类确实是排版问题，
但门禁的用处在于**规则只有一条**——「编译器说了 warning，就修」。分成两类之后，下一个人要判断
「这条算散文还是算契约」，而判错的代价是又一批告警静默入库。代价写进 CONTRIBUTING 了：中文摘要
以 ASCII 句号收尾、标识符开头的摘要要包反引号。

验证（同一支 gate、故意破坏确认会红）：一个只触发散文规则的文件（摘要以 `。` 结尾）⇒ FAIL；
一个 no-op `transfer` 的文件 ⇒ FAIL，两条同时在场时一次报全；删掉后 139 个并行全绿、
`PASS: zero warnings (deprecation + everything else)`。

**仍然没解决的（写在这里，不假装解决）**

- **自托管 runner 是单点**：机器关着，定时任务就不会跑，红灯连「存在」都没有。这是本项目
  最大的流程风险，不是代码问题。
- 钩子只保护**本机当前工作区**，且可被 `--no-verify` 绕过；它把红灯提前，不替代 CI。
- 私有仓库、单作者：外部通道只剩 GitHub 的失败邮件通知。**如果你 fork 了这个仓库，第一件事是
  确认自己的通知没被关掉。**

## 八、h2 互通块：一个「静默吞异常」把 bug 藏了多久（2026-11-05）

`tests/run_tests.sh` 节 53 里除了 Python `h2` 的 25 项断言，另外挂了三家第三方客户端
（curl / nghttp 参考客户端 / 同端口 HTTP/1.1 回退），理由是：**服务端测试和客户端测试同一个
作者写，就会共享同一个对 RFC 的误读**——两边都错的时候，套件全绿。

接上 nghttp 的第一个小时就抓到一条：

- `nghttp https://…/echo -d -`（带 body 的 POST）**挂住**，客户端超时 0 字节，服务端日志一片安静。
- 二分：同一份合法 HPACK 块，只给 HEADERS 帧加 PRIORITY 标志（0x20 + 5 字节前缀）⇒ 必挂；
  不加 ⇒ 200。
- 根因：**已发布的 flare 0.3.1 包**把 PRIORITY 前缀当 HPACK 块解，解出 `hpack: index 0`；
  flare 的源码树里这段是对的 ⇒ 依赖发包与源码树不一致，等 re-release。
- 为什么排查这么慢：`_serve_one` 里 h2 分支写着 `except: pass`。**客户端看到挂起、服务端什么
  都不记**，两侧都没有证据。现在会打一行 `[nova] h2 connection error: …`——这行日志的价值不在
  于修复，而在于下一次有人在两侧都找不到线索时，至少有一侧会说话。

用例的处理方式也是刻意的：**既不打红也不假装跳过**。这个用例会照常跑，失败时打印
`SKIP ... known gap — flare 0.3.1 decodes the PRIORITY prefix as HPACK`；等依赖修好，它会自己
变成 PASS，不需要谁记得回来删 skip。
