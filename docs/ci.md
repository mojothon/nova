# CI 与自托管 Runner

这一页回答一个具体问题：**nova 的门禁究竟在哪里被执行过？** 答案曾长期是「只在 maintainer 本机」，
而这件事本身一度没有第二个人能发现 —— 因为 CI 的红灯在本地是看不见的。

## 一、现状：CI 会触发，但 job 起不来

`.github/workflows/ci.yml` 有 8 个 job（编译门禁、文档严格构建、core / protocol / agent 三组测试、
教程 smoke、性能回归、夜间下游验证），`docs-pages.yml` 还有 1 个。它们**每次 push 都会被触发**，
但截至 2026-09-29，每一次都是 `0s` / `not started`，四到六秒内结束。

失败原因不在配置里。GitHub 给出的 annotation 是：

> The job was not started because recent account payments have failed or your spending limit needs to be increased.

即**账号侧的账单/支出限额问题**，GitHub 因此拒绝启动 hosted runner。这意味着：

- 仓库里的门禁写得再严，**没有一处被执行过**；
- 「项目是否健康」这件事的真相只有一个副本 —— maintainer 的本机；
- 而这类沉默失败很难被发现：push 不会变红，`gh run list` 才会显示 `failure`。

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

在一台**你自己控制**的 Linux x64 机器上执行（下面命令里的 `v2.337.0` 可以换成最新版，第二条命令会取到它）：

```bash
# 1) 取最新 runner 版本号(只读命令,可安全执行)
RUNNER_VER=$(gh api repos/actions/runner/releases/latest --jq .tag_name)
RUNNER_VER=${RUNNER_VER#v}

# 2) 下载并解包
mkdir -p ~/actions-runner && cd ~/actions-runner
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

## 六、尚未验证的部分

⚠️ `runs-on` 里的 `vars.CI_RUNNER` 表达式**没有经过实跑验证** —— 写下它时，CI 因第一节的账单问题
根本无法启动任何 job。GitHub 在 `runs-on` 中限制的是 `env` context，`vars` 应当可用，但请以第一次
实际运行为准。若它不生效，把 `vars.CI_RUNNER || 'ubuntu-latest'` 直接替换成固定标签即可，其余步骤不受影响。
