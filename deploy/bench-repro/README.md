# Nova 可复现基准包(第三方验证目标)

背景:PLAN「治理与验证欠账」列了 *TechEmpower 第三方基准(流程/外部项)*。2026-03-24
TechEmpower 官方宣布退役 Framework Benchmarks(GitHub
[issue #10932](https://github.com/TechEmpower/FrameworkBenchmarks/issues/10932),
仓库归档只读、不再接受 PR,无继任者)——外部榜单通道自此关闭。治理动作随之转型:
不追求「进榜单」,而是交付**第三方可在任意联网 Linux 机器上独立复现 Nova 官方 QPS
数字**的自包含基准包(本目录)。方法学与镜像供应链全程透明、可审计。

## 快速开始(任何机器,无需 Mojo 工具链)

```bash
# 前提:docker(daemon 运行、可访问外网)、wrk
sudo apt-get install -y wrk   # Debian/Ubuntu

bash deploy/bench-repro/run_repro.sh                 # 默认 4 workers
NOVA_WORKERS=1 bash deploy/bench-repro/run_repro.sh  # 单 worker 对比
THREADS=4 CONNS=100 DURATION=30s bash deploy/bench-repro/run_repro.sh  # 自定义负载
```

脚本执行:构建镜像(首次约 10 分钟:下载 Mojo + Nova 发布包)→ 起服 → 就绪轮询 →
三次 `wrk` → 报告中位数 requests/sec。

## 镜像供应链(可审计性)

镜像只依赖**已发布的包**,不含内核源码树:

- `pixi.toml`:依赖 `mojo>=1.0.0`(conda.modular.com/max)、`nova>=0.13.1`
  (prefix.dev `mojo-force`)、`python 3.12-3.14`;与内核 `pixi.toml` 同频道集。
- `Dockerfile`:debian:bookworm-slim → pixi → `pixi install` → 镜像构建期预编译
  `bench_app.mojo`(带 `-lpython3.14` 链接,与内核发布门禁一致)→ `CMD` 激活 pixi
  环境执行二进制。
- `bench_app.mojo`:内核 `src/main.mojo` 的自包含移植(`Nova` facade + `nova.worker`
  多进程模型;路由 `/` 文本热路径 + `/health` JSON 就绪探针),随 Nova 发布包即可
  编译,不引用仓库内任何源码路径。

任何第三方可逐一核对 `pixi.toml`/`Dockerfile`/`bench_app.mojo` 三个小文件后重建,
形成独立验证闭环。

## 方法学(与 docs/benchmarks.md 的复现契约)

- 负载:`wrk -t8 -c400 -d10s`(keep-alive 长连接,8 线程 400 连接)。
- 模式:`Nova` worker 模型;`--workers 4` 经 SO_REUSEPORT 让内核在多监听 socket 间
  分发连接(框架热路径 + 完整路由穿透)。
- 采样:连续 3 次取**中位数**,消除 JIT/冷启动与系统抖动。
- 就绪门:所有采样前 `/health` 返回 200。
- 诚实声明:数值只做**同机相对验证与回归对比**,绝对数不可跨硬件搬运;跨代硬件或
  容器化调度的差异请以方法学为准绳复测,勿直接引用他机数字。

## 参考值(基线采集机,2026-09-07)

| 模式 | wrk 负载 | 中位数 QPS |
| --- | --- | --- |
| 1 worker | -t8 -c400 -d10s | 92,690 |
| 4 workers | -t8 -c400 -d10s | 339,097 |

基线机:Intel i7-9700K(8 核)/ 62 GiB / Linux x86_64 / Nova 0.13.1(内核
`src/main.mojo` 裸热路径,无附加中间件;`docs/benchmarks.md` 中 31k/117k 为 0.11.1
带完整中间件链的旧基线,方法学不同,不可直接比较)。

## TLS 变体(本机对照,不走 docker)

`bench_app_tls.mojo` + `run_repro_tls.sh` 是同一份 harness app 的 HTTPS 版本:
 routes 与 `bench_app.mojo` 逐字相同,只把 `app.run(...)` 换成带
`ssl_certfile` / `ssl_keyfile` 的那条出口。两者跑在同一台机器上、同一支脚本里,
所以它们的**比值**可比,绝对值不可跨机搬。

```bash
bash deploy/bench-repro/run_repro_tls.sh          # 明文 × TLS 矩阵 + 并发扫描
SWEEP=1 bash deploy/bench-repro/run_repro_tls.sh  # 只跑并发扫描(1/10/50/100/400)
```

与 `run_repro.sh` 的两点差别(不是疏漏,是刻意的):

- **不走 docker**:TLS 变体要回答的是「串行 accept 值多少」,需要明文与 TLS 在
  同一进程模型、同一台机器、同一次采集里对照;镜像里只有明文入口,加一层容器
  只会多一个变量。脚本因此用本机 `pixi run mojo build -I src` 编译。
- **端口不同**:明文 harness 硬编码 8080(它是第三方复现资产,不为了本机测量
  去改),TLS 走 8443。

产出(2026-09-23 首采)见 `docs/benchmarks.md`「TLS(HTTPS)并发上限 ——
V2-18 实测」。

## 边界与后续

- 仅覆盖框架热路径(plaintext 型);数据库/模板型负载需另配(见
  `scripts/benchmark.sh` 分层负载与 ORM 驱动冒烟)。
- TLS 变体只结算了**相对形状**:首采时该机还有其它负载(浏览器 / LaTeX 约占 4 核),
  **干净的绝对 TLS 基线待空闲机器重采**。
- 若未来出现活跃的 TFB 继任者/复刻榜单,本目录镜像可直接作为其「Mojo/nova」槽位
  的构建来源(端点 `/` 对齐 plaintext 语义),届时按 PLAN 记录重开外部提交通道。
