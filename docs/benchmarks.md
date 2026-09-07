# 公开性能基准报告

本报告记录 Nova 框架的可复现性能基准：在统一硬件上使用 `wrk`（keep-alive）进行极限压力测试的结果、多 Worker 扩展性分析、分层负载解读，以及 CI 中持续守护的性能门禁。

## 执行摘要

- 单 Worker（8 线程 / 400 连接 / 10s，keep-alive）实测 **31,182 QPS**。
- 4 Worker（`--workers 4`，SO_REUSEPORT 内核级连接分发）实测 **117,614 QPS**，平均延迟 3.83ms，扩展比 **3.77x**（近线性）。
- 达成 V0.3 设立的多 Worker **100k+ QPS** 目标，逼近 Go/Rust 生态框架量级。
- 以上为框架热路径（完整中间件链 + 路由匹配穿透）的只读 GET 基准；分层负载（含 SQLite 写入）见「分层基准」。

## 测试环境

| 项目 | 值 |
| :--- | :--- |
| CPU | Intel Core i7-9700K @ 3.60GHz（8 核 / 8 线程，单 socket，L3 12 MiB，睿频上限 4.9 GHz） |
| 内存 | 62 GiB（DDR4） |
| 操作系统 | Linux 6.2.0-34-generic（x86_64，epoll） |
| 负载工具 | `wrk` 4.1.0（debian/4.1.0-3build1，keep-alive 长连接） |
| 压测命令 | `wrk -t8 -c400 -d10s http://127.0.0.1:8080/` |
| 运行模式 | 单 Worker / 4 Worker（SO_REUSEPORT） |
| 请求路径 | `GET /`（完整中间件链 + 路由匹配穿透） |

### 软件版本快照

| 组件 | 版本 |
| :--- | :--- |
| Nova | 0.11.1（根目录 `VERSION`） |
| Mojo / mojo-compiler | 1.0.0 final（conda channel: max） |
| MAX / max-core | 26.5.0 release |
| Python / cpython | 3.14（python 3.14.0 / cpython 3.14.6，conda-forge） |
| pixi | 0.73.0 |
| wrk | 4.1.0（debian/4.1.0-3build1） |
| 运行时库 | libstdcxx 16.1.0 / libgcc 16.1.0（conda-forge） |

版本与依赖的精确锁定以根目录 `VERSION` 与 `pixi.lock` 为准；重新复现基准时请核对上表版本，避免跨版本数据不可比。

## 测试方法

基准聚焦框架吞吐上限，遵循以下约束保证可复现与可比：

1. **keep-alive 长连接**：`wrk` 默认复用连接，测量的是连接建立后的请求处理吞吐，而非 TLS/TCP 握手开销。
2. **完整管线穿透**：压测目标挂载与生产一致的中间件链（Recovery / Logger / Timing / CORS / Auth）与路由匹配，避免只测空回显的虚假成绩。
3. **只读热路径**：`GET /` 不触发数据库写入，隔离框架自身开销（解析 → 路由 → 中间件 → 响应序列化）。
4. **预热**：正式压测前先进行短时低并发预热，避免 JIT/冷启动污染数据。
5. **多 Worker 验证内核分发**：4 Worker 通过 `SO_REUSEPORT` 让内核在多个监听 socket 间分发连接，验证多进程近线性扩展。

## 结果

### 单 Worker 基线

```text
Requests/sec:  31182
```

### 4 Worker 扩展

```text
  1181282 requests in 10.04s
Requests/sec:  117614.20
Latency      3.83ms   (97.30% < 84.71ms)
```

### 扩展性

| Worker 数 | QPS | 扩展比 | 说明 |
| :--- | ---: | ---: | :--- |
| 1 | 31,182 | 1.00x | 单核吞吐基线 |
| 4 | 117,614 | 3.77x | SO_REUSEPORT 内核分发，近线性 |

4 进程扩展比 3.77x 意味着多 Worker 模型没有引入明显锁竞争或分发瓶颈，吞吐随进程数近似线性增长。

## 分层基准

除热路径上限外，`scripts/benchmark.sh` 提供 5 阶段分层压测，用于剖析不同负载特征下的表现：

| 阶段 | 目标 | 解读要点 |
| :--- | :--- | :--- |
| 1. 预热 | 消除冷启动影响 | — |
| 2. GET / | 只读基线，框架吞吐上限 | 热路径天花板 |
| 3. POST /api/v1/users | 单条 INSERT / 请求 | SQLite 单写者瓶颈 |
| 4. POST /api/v1/users/batch | executemany 批量写入 | 批量减少锁竞争 |
| 5. GET /api/v1/users | 读回全部用户 | Python 侧 JSON 转换性能 |

典型解读规则：

- **Phase 4 QPS 显著高于 Phase 3** → 批量 INSERT 有效降低 SQLite 锁竞争。
- **Requests/sec > 5000** → 单节点具备生产可用性。
- **p99 延迟 < 50ms** → 尾部延迟表现优秀。

## CI 性能门禁

性能数据由两层 CI 门禁持续守护（`.github/workflows/ci.yml`，`workflow_dispatch` 手动触发），防止回归：

| 门禁 | 工具 | 参数 | 阈值 |
| :--- | :--- | :--- | :--- |
| Smoke 门禁 | `tests/bench.py` | 5000 请求 / 100 并发（raw-connect） | min 8,000 QPS，错误率 ≤ 5% |
| 扩展性门禁 | `wrk` | 4 Worker / 4 线程 / 200 连接 / 10s（keep-alive） | min 60,000 QPS |

CI 中 Worker 数按 runner 核数缩放（`WORKERS = min(4, nproc)`），8 核 runner 对应 4 Worker 目标 ~118k QPS。

## 复现步骤

一键复现命令链（干净环境 `pixi install` 后执行，覆盖「编译 → 启动 → 分层压测」）：

```bash
# 1. 编译应用（注意：`pixi run build` 是 conda 打包 task，压测复现须用 mojo build 直接编译）
pixi run mojo build -I src src/main.mojo -o nova

# 2. 启动 4-Worker 服务（SO_REUSEPORT 内核分发；单进程基准用 `./nova`）
./nova --workers 4

# 3. 另开终端，运行分层压测（默认 8 线程 / 64 连接 / 10s）
bash scripts/benchmark.sh
```

复现数值（单 Worker 31,182 / 4 Worker 117,614 QPS）须在「测试环境」与「软件版本快照」所列规格下执行方为可比；硬件代际、核心数、内存带宽差异会改变绝对 QPS，扩展比与相对量级更具参考意义。

### 前置条件

```bash
sudo apt-get install -y wrk   # Debian/Ubuntu
brew install wrk               # macOS
```

### 编译并启动

```bash
pixi run mojo build -I src src/main.mojo -o nova
./nova --workers 4
```

### 运行分层压测

```bash
# 默认：8 线程 / 64 连接 / 10s
bash scripts/benchmark.sh

# 自定义参数
THREADS=16 CONNS=128 BATCH_SIZE=100 DURATION=30s bash scripts/benchmark.sh
```

### 运行 smoke 门禁

```bash
python3 tests/bench.py                          # 默认阈值 30,000 QPS
python3 tests/bench.py --min-qps 10000          # 自定义阈值
python3 tests/bench.py --baseline               # 记录当前基线
```

## 参考对比

以下为同量级框架的公开参考数据（不同硬件与负载，仅作量级参考，非严谨横向对比）：

| 框架 | 单核 QPS（极简 JSON） | 多核扩展 |
| :--- | :--- | :--- |
| Nova (Mojo) | ~31,000 | 4 Worker ~117,000+ |
| FastAPI (Python) | ~4,000 - 7,000 | 受 GIL 限制，需自行编排多进程 |

## 解读与限制

1. **本基准衡量的是框架热路径**：`GET /` 只读场景剥离了业务逻辑、数据库 I/O 与序列化成本。真实应用吞吐受业务负载支配，本数据代表框架本身的性能上限。
2. **硬件依赖**：绝对 QPS 随 CPU 代际、核心数、内存带宽变化。扩展比（3.77x）与相对量级更具参考意义。
3. **未覆盖场景**：TLS/HTTP/2 握手吞吐、WebSocket、SSE 流式、静态文件等各有独立基准（见 `tests/run_tests.sh` section 53 HTTPS/H2 门禁），不在本报告范围内。
4. **跨框架横向对比通道**：TechEmpower Framework Benchmarks 已于 2026-03-24 官方退役（GitHub issue #10932，仓库归档只读、不再接受 PR），外部榜单通道关闭；跨语言对比以本报告「第三方可复现基准」一节的独立复现方法学为准绳。

## 数据出处

- 实测数据：README「性能基准测试」章节（单 Worker 31,182 / 4 Worker 117,614）。
- 压测工具：`scripts/benchmark.sh`（分层）、`tests/bench.py`（smoke 门禁）、`.github/workflows/ci.yml`（扩展性门禁）。
- 性能里程碑：CHANGELOG `[0.4.1]`（117,614 QPS 达成，扩展比 3.77x）。

## First-party 属性声明

本报告全部性能数值均为 **first-party 自测**：由本仓库作者在「测试环境」单台 i7-9700K（Linux x86_64）上以 `wrk` 4.1.0 测得，对应「软件版本快照」所列版本（Nova 0.11.1 / Mojo 1.0.0 final / MAX 26.5.0），**尚未经第三方独立复现**。对外引用（文档、对比、评审材料）请同时注明：① first-party 属性；② 软件版本快照；③ 硬件环境（绝对 QPS 不可跨机器直接对比）。两种独立复现路径：源码路径按快照版本 `pixi install` 后 `pixi run mojo build` → `./nova --workers 4` → `bash scripts/benchmark.sh`；**无工具链路径**用 `deploy/bench-repro/`（docker 一键，仅依赖发布的 Nova 包，见下节）。任何第三方复现结果与本文档口径一致时，方可用于跨框架横向对比。

## 第三方可复现基准（2026-09-07）

治理项「TechEmpower 第三方基准（流程/外部项）」的落地：TechEmpower Framework Benchmarks 已于 2026-03-24 官方退役并归档只读（GitHub issue #10932，不再接受 PR，无继任者），外部榜单提交通道关闭。治理动作转型为交付 **`deploy/bench-repro/` 可复现基准包**——第三方在任意联网 Linux 机器上以 docker 一键复现 Nova 的 QPS 数字，无需 Mojo 工具链，也不依赖本仓库源码树：

- `pixi.toml` / `Dockerfile` / `bench_app.mojo` 三件共约百行，供应链可逐行审计：镜像仅装 pixi，并从**已发布的** `mojo`（conda.modular.com/max）与 `nova`（prefix.dev `mojo-force`）包构建，构建期预编译基准应用。
- `run_repro.sh`：构建镜像 → 起服 → `/health` 就绪 → `wrk -t8 -c400 -d10s` 连跑 3 次取中位数。
- 方法学契约与局限（同机相对验证、绝对数不可跨硬件）见 `deploy/bench-repro/README.md`。

当前内核基线（2026-09-07 采集，Nova 1.0.0 内核，`deploy/bench-repro/bench_app.mojo` 裸热路径，无附加中间件）：**4 workers 339,097 QPS、1 worker 92,690 QPS**（同机同负载采集；0.13.1→1.0.0 无热路径代码变更，该基线即为 1.0.0 性能声明快照）。注意与上文 0.11.1 的 31k/117k 基线**方法学不同**（后者带完整中间件链），不可直接比较。
