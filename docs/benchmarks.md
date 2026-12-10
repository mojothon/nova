# 公开性能基准报告

本报告记录 Nova 框架的可复现性能基准：在统一硬件上使用 `wrk`（keep-alive）进行极限压力测试的结果、多 Worker 扩展性分析、分层负载解读，以及 CI 中持续守护的性能门禁。

只读最小路由的跨框架对照（Nova / FastAPI / Flask，同机同负载）见[框架对比](comparison.md)；本页的中间件链与 SQLite 写入数字与之口径不同，不可直接比较。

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

## 2026-12 复测快照

0.5.0 的 demo app 迁往独立的 nova-demo 仓库后，
`benchmark.sh` 的 Phase 3-5 对精简后的 `main.mojo` 长期 404。
本次复测以自足目标 `scripts/bench_app.mojo` 恢复负载形态：users 
CRUD 直连 libsqlite3 FFI（WAL + 内存库），**每请求建立连接**
（连接建立计入测量路径），三段写入/读取路由与批量化语义保留。

| Phase | 负载 | Requests/sec | 备注 |
| :--- | :--- | ---: | :--- |
| 2 GET / | 只读基线（keep-alive） | **101,768** | 快于旧 31,182：精简内核 + 版本演进 |
| 3 POST /api/v1/users | 每请求单条 INSERT | **4,870** | 含每请求建连 + CREATE TABLE |
| 4 POST …/batch | 每请求 50 行 executemany | **3,171** | 批量写路径 |
| 5 GET /api/v1/users | 64 行 JSON 列表渲染 | **26,621** | 序列化吞吐（内存构建行） |
| 启动延迟 | first-answer（5 次中位） | **108 ms** | idle RSS 26.9 MiB |

**可比性警告**：本节负载形态与旧「分层基准」不同——旧数据经
连接池与 ORM `save()`，本节为每请求建连 + FFI 直写，**数字
不可直接对比**；跨形态结论以各自节内的相对解读为准。全部
5 个 phase 在本次复测中零 Non-2xx（此前 phase 3-5 为 404）。

## 多 Worker 复测（348 轮，SO_REUSEPORT）

`bench_app.mojo` 已接线 master/worker 三模式（`--workers N` /
`--worker`，`spawn_workers` + `master_monitor`），4 worker
（SO_REUSEPORT 内核级分发）复测结果：

| 配置 | GET / | POST 单条 | POST batch(50) | GET users |
| :--- | ---: | ---: | ---: | ---: |
| 单进程 c64 | **101,768** | 4,870 | 3,171 | 26,621 |
| 单进程 c400 | 82,199 | 4,000 | 2,804 | 26,726 |
| 4-worker c64 | 46,560 | 4,349 | 2,132 | — |
| 4-worker c400 | **62,415** | **4,957** | **3,332** | 26,623 |

**解读**：

* **写入正扩展**：POST batch 3,171→3,332、单条 4,870→4,957——
每 worker 独立内存库，写锁零竞争，4 worker 有效分摊。
* **只读负扩展**：GET / 单进程 101,768 → 4-worker 62,415——
同机压测的 CPU 争用（wrk 8 线程 + master + 4 worker 挤 8 核），
叠加 Mojo 异步运行时单进程已足够吃满核；连接数维度 c64 优于
c400（队列深度甜点）。
* **与旧 117,614/3.77x 不可比**：负载形态不同（旧 demo 连接池
+ ORM），且只读基线的甜点连接数小（c64），扩展比在此形态下无
意义——如实记录，不追平旧数字。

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

## 启动延迟与内存基线 {#startup-baseline}

**框架开销的下界的下界**：最小 app（2 个路由，`tests/bench_server.mojo`）从 `exec()` 到第一个
请求被回答的时间，以及空闲进程的 RSS。复现：`bash scripts/bench_startup.sh 5`。

| 指标 | 数值（5 次取中位） | 日期 |
| --- | --- | --- |
| 启动 → 首次应答 | **379 ms**（范围 249–524） | 2026-11-10 |
| 空闲 RSS | **27.3 MB**（峰值 27.3） | 2026-11-10 |

数字不设门禁（机器相关），但回归会以数倍幅度显现（如某个 import 把 Python 运行时
拖进启动路径）—— 远超运行噪声。首次运行比后续慢约 150 ms（页缓存冷），中位数已消除。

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

## 内存压力基线（流式大 body） {#memory-baseline}

**流式服务器不得跨请求累积内存**：`scripts/bench_memory.sh` 用 64 MiB 文件交替打满量 GET
与 4 MiB ranged GET，每 10 次采样 RSS。复现：`bash scripts/bench_memory.sh 60`。

| 指标 | 数值（2026-11-11） |
| --- | --- |
| 分配器稳态 RSS | ~136 MB（warmup 62 MB，前 ~20 次建立） |
| **后段漂移**（后半程 vs 平台） | **< 100 kB** —— 完全平坦 |
| 峰值 RSS（HWM） | ~201 MB，三次运行差 < 200 kB |

解读：前段增长是 glibc arena 保留 freed 大缓冲的高水位效应（非泄漏——泄漏表现为
后段单调爬升）；64 MiB 块经 mmap 分配、free 时归还 OS，RSS 在平台附近抖动 ±12 MB 属
分配器行为。泄漏信号 = **后段漂移**，脚本 verdict 按此判定（阈值 2 MiB）。

## 慢端点隔离基准（快路径存活率） {#slow-lane-baseline}

上面各节测的是「空负载下能跑多快」。这一节测的是反过来的问题：**一个慢端点能把同一进程里的快端点拖到多慢**——也就是队头阻塞（head-of-line blocking）。

### 方法

`scripts/bench_slowlane.sh` 起一个只有两条 raw 路由的服务，并用两个 `wrk` 同时压 10 秒：

| 路由 | 行为 | 服务位置 |
| :--- | :--- | :--- |
| `/slow` | 纯 Mojo 忙等 60 ms（一个慢查询的量级） | 内联 或 卸载到 worker pthread |
| `/fast` | 立即返回 `ok` | 始终内联在 reactor 上 |

`/slow` 由 2 线程 / 4 连接持续压满，`/fast` 同参数同时压并单独统计 p99。**两条路由都是 raw 路由**（纯 Mojo），因此内联与卸载两组数据只差在「handler 跑在哪个线程上」，不含框架管线差异。

### 结果（2026-09-15，本机 8 核，wrk 2 线程 / 4 连接 / 10s）

| 模式 | Worker 数 | 快路径 req/s | 快路径 p99 | 慢路径 req/s |
| :--- | ---: | ---: | ---: | ---: |
| 内联（handler 在 reactor 上） | 1 | 21.38 | **360.51 ms** | 16.58 |
| 内联 | 4 | 177.92 | 120.21 ms | 66.04 |
| 卸载（`/slow` 停放到 worker pthread） | 1 | 58,725.09 | **5.50 ms** | 65.39 |
| 卸载 | 4 | 95,392.41 | 7.10 ms | 65.18 |

### 解读

- **单进程：快路径 p99 从 360.51 ms 降到 5.50 ms（约 65×）**，吞吐从 21 req/s 升到 58,725 req/s。内联时 4 个 60 ms 慢请求串成一列，快请求必须排完 240 ms 才轮到；卸载后 reactor 只负责接连接，慢请求在 worker pthread 上跑，快请求照常在微秒级返回。
- **慢路径吞吐同步受益**：16.58 → 65.39 req/s（3.9×），已接近 4 并发 ÷ 60 ms ≈ 66.7 req/s 的理论上限——说明 4 个慢请求是真的并行跑完了。
- **多 Worker 能缓解但不能根治**：内联 + 4 Worker 把 p99 从 360 ms 压到 120 ms（损害面降到 1/N，与「多 Worker 模型」一节一致），但仍是卸载方案的 17 倍。多 Worker 靠内核分发把慢请求摊到不同进程，同一个进程内依旧串行。
- **卸载 + 4 Worker 的 p99（7.10 ms）略高于单进程（5.50 ms）**：4 个进程抢 8 个核，正常抖动，不抵消量级差。

### 结论

慢端点隔离的收益不在「让慢请求变快」（60 ms 还是 60 ms），而在**让慢请求不再占用事件循环**。若你的服务里有任何 50 ms 量级的同步端点，卸载车道是唯一能把快路径 p99 拉回微秒级的手段；多 Worker 与并发闸门（`max_concurrent`）是它的补充而非替代。

复现：

```bash
pixi run bash scripts/bench_slowlane.sh
# 只跑单进程、压 20 秒：
WORKERS_LIST=1 DURATION=20s pixi run bash scripts/bench_slowlane.sh
```

## CI 性能门禁

性能数据由两层 CI 门禁持续守护（`.github/workflows/ci.yml`，`workflow_dispatch` 手动触发），防止回归：

| 门禁 | 工具 | 参数 | 阈值 |
| :--- | :--- | :--- | :--- |
| Smoke 门禁 | `tests/bench.py` | 5000 请求 / 100 并发（raw-connect） | min 8,000 QPS，错误率 ≤ 5% |
| 扩展性门禁 | `wrk` | 4 Worker / 4 线程 / 200 连接 / 10s（keep-alive） | min 60,000 QPS |

CI 中 Worker 数按 runner 核数缩放（`WORKERS = min(4, nproc)`），8 核 runner 对应 4 Worker 目标 ~117.6k QPS（即实测的 117,614；此处不写 118k —— 那比实测值高，够不到）。

## 复现步骤

一键复现命令链（干净环境 `pixi install` 后执行，覆盖「编译 → 启动 → 分层压测」）：

```bash
# 1. 编译应用（注意：`pixi run build` 是 conda 打包 task，压测复现须用 mojo build 直接编译）
#    -L 用 $PWD/.pixi/envs/default/lib：bash 会在 pixi 激活前展开 $CONDA_PREFIX，
#    那样会拿到系统 python 的 lib 目录，找不到 libpython3.14。
pixi run mojo build -I src src/main.mojo -o nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3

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
pixi run mojo build -I src src/main.mojo -o nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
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
3. **未覆盖场景**：WebSocket、SSE 流式、静态文件等各有独立基准，不在本报告范围内。TLS 的并发吞吐已单列一节（见下「TLS（HTTPS）并发上限 —— 实测」），HTTP/2 只有互通测试（`tests/run_tests.sh` section 53 的 ALPN `h2` 门禁），没有吞吐数字。
4. **跨框架横向对比通道**：TechEmpower Framework Benchmarks 已于 2026-03-24 官方退役（GitHub issue #10932，仓库归档只读、不再接受 PR），外部榜单通道关闭；跨语言对比以本报告「第三方可复现基准」一节的独立复现方法学为准绳。

## 数据出处

- 实测数据：README「性能基准测试」章节（单 Worker 31,182 / 4 Worker 117,614）。
- 压测工具：`scripts/benchmark.sh`（分层）、`tests/bench.py`（smoke 门禁）、`.github/workflows/ci.yml`（扩展性门禁）。
- 性能里程碑：CHANGELOG `[0.4.1]`（117,614 QPS 达成，扩展比 3.77x）。

## First-party 属性声明

本报告全部性能数值均为 **first-party 自测**：由本仓库作者在「测试环境」单台 i7-9700K（Linux x86_64）上以 `wrk` 4.1.0 测得，对应「软件版本快照」所列版本（Nova 0.11.1 / Mojo 1.0.0 final / MAX 26.5.0），**尚未经第三方独立复现**。对外引用（文档、对比、评审材料）请同时注明：① first-party 属性；② 软件版本快照；③ 硬件环境（绝对 QPS 不可跨机器直接对比）。两种独立复现路径：源码路径按快照版本 `pixi install` 后 `mojo build`（须带 `-lpython3.14 -lsqlite3`，同[部署指南](deployment.md)）→ `./nova --workers 4` → `bash scripts/benchmark.sh`；**无工具链路径**用 `deploy/bench-repro/`（docker 一键，仅依赖发布的 Nova 包，见下节）。任何第三方复现结果与本文档口径一致时，方可用于跨框架横向对比。

## 第三方可复现基准（2026-09-07）

治理项「TechEmpower 第三方基准（流程/外部项）」的落地：TechEmpower Framework Benchmarks 已于 2026-03-24 官方退役并归档只读（GitHub issue #10932，不再接受 PR，无继任者），外部榜单提交通道关闭。治理动作转型为交付 **`deploy/bench-repro/` 可复现基准包**——第三方在任意联网 Linux 机器上以 docker 一键复现 Nova 的 QPS 数字，无需 Mojo 工具链，也不依赖本仓库源码树：

- `pixi.toml` / `Dockerfile` / `bench_app.mojo` 三件共约百行，供应链可逐行审计：镜像仅装 pixi，并从**已发布的** `mojo`（conda.modular.com/max）与 `nova`（prefix.dev `mojo-force`）包构建，构建期预编译基准应用。
- `run_repro.sh`：构建镜像 → 起服 → `/health` 就绪 → `wrk -t8 -c400 -d10s` 连跑 3 次取中位数。
- 方法学契约与局限（同机相对验证、绝对数不可跨硬件）见 `deploy/bench-repro/README.md`。

当前内核基线（2026-09-07 采集，Nova 1.0.0 内核，`deploy/bench-repro/bench_app.mojo` 裸热路径，无附加中间件）：**4 workers 339,097 QPS、1 worker 92,690 QPS**（同机同负载采集；0.13.1→1.0.0 无热路径代码变更，该基线即为 1.0.0 性能声明快照）。注意与上文 0.11.1 的 31k/117k 基线**方法学不同**（后者带完整中间件链），不可直接比较。

> **两套基线怎么读**：31k / 117k 是 0.11.1 的**带中间件链**数字（`scripts/benchmark.sh`，README 表格引用的就是它）；92,690 / 339,097 是 1.0.0 的**裸热路径**数字（`deploy/bench-repro/`）。同一份文档里两个量级都是对的，差的是中间件链，不是内核退步——引用时必须带上方法学。

## TLS（HTTPS）并发上限 —— 实测（2026-09-23）

`serve_tls` 是一个串行 accept 循环（一次只推进一条连接），而此前所有已发布吞吐都是明文路径的数字——README 曾直白写着 TLS 下的并发能力「从未测量」。本节就是那次测量：同一份 harness app（`GET /` → `Hello, Nova!`）分别跑在明文与 TLS 上，同一台机器、同一支压测脚本、同一组 wrk 参数。

采集方式：`bash deploy/bench-repro/run_repro_tls.sh`（本日新增，与 `run_repro.sh` 同一方法学——`wrk` keep-alive、每次连跑 3 轮取中位数、自签 RSA-2048）。

**表 1 · 固定负载（`-t8 -c400 -d10s`，中位数）**

| 配置 | 明文 | TLS | TLS / 明文 |
| :--- | ---: | ---: | ---: |
| 1 worker | 38,603 | 1,073 | 1 / 36 |
| 4 workers（SO_REUSEPORT） | 102,237 | 2,893 | 1 / 35 |

**表 2 · 并发扫描（1 worker，中位数）**

| 并发连接 | 明文 | TLS |
| ---: | ---: | ---: |
| 1 | 20,855 | 20,516 |
| 10 | 36,574 | 12,492 |
| 50 | 45,027 | 4,707 |
| 100 | 48,484 | 3,011 |
| 400 | 31,864 | 1,018 |

三条结论，都只依赖这两张表的**形状**（明文与 TLS 在同一次采集里对照，干扰对两边同等作用）：

1. **单连接时 TLS 几乎不花钱**：20,516 vs 20,855 QPS（差 2%）。握手一次、之后长连接复用，加上回环网络上记录加解密的成本本就不高——所以「TLS 慢」不是这层的故事。
2. **TLS 随并发反向缩放**：明文从 20.9k 升到 48.5k 再因排队回落，TLS 从 20.5k **单调跌到 1.0k**。这正是串行 accept 的签名——循环一次只服务一条连接，其余连接排在内核 accept 队列里饿着；并发越高，队伍越长，吞吐反而越低。到 400 并发时只剩明文的 1/32。
3. **多进程救不回来**：4 workers 给 TLS 的扩展比（2.7×）与给明文的（2.65×）几乎相同，说明 SO_REUSEPORT 照常把连接分到各进程；但每个进程内部仍只有一条串行循环，绝对吞吐依旧被它卡住（1/35）。

**方法学与局限（读数字前必看）**：

- 客户端（wrk）与服务端跑在同一台机器上，**这些绝对值不是服务器上限**，只用于同条件下的相对比较。
- 采集当时该机还有其它负载（浏览器 / LaTeX 编译合计约占 4 个核），因此这次的明文对照值（38.6k / 102.2k）**明显低于**上面的发布基线（92,690 / 339,097）——差的是采集条件，不是内核退步。**干净的绝对 TLS 基线仍待空闲机器重采**，本次只结算相对形状。
- TLS 侧两个可调窗口（`handshake_timeout_ms` / `io_timeout_ms`）保持默认 5s / 10s；调它们会移动这条曲线，但不会改变它向下走的形状。
- 证书是自签 RSA-2048，握手是全流程真实握手（不是 session 复用）。

### 3.3.0 之后：并发派发（2026-09-24）

上面那条向下走的曲线是**串行 accept**的形状。3.3.0 给 `serve_tls` 加了 `concurrent=True`：accept 与握手留在循环里（握手短、已经有超时兜底，也保证共享的 OpenSSL 上下文仍只被一条线程碰到），**已建立的连接交给线程**。同一支 `wrk`、同一张证书、同一台机器上，raw lane 的 app：

| raw-lane app（1 worker，`-t8 -c400 -d10s`，中位数） | QPS |
| :--- | ---: |
| 串行（默认） | 2,938 |
| `ssl_concurrent=True` | **127,426** |

慢客户端不再互相阻塞的直接证据（`tests/run_tests.sh` section 113，同一探针跑两遍）：一个 peer 卡在 2 秒的 handler 里时，第二个客户端 **212 ms** 拿到应答；同一个探针打在串行服务器上要 **11,659 ms**。

**读这个数字前请注意三件事**，否则会把它读成「TLS 从 1k 修到了 127k」——那不是它说的：

1. **不是同一份 app。** 表 1 / 表 2 用的是普通路由的 harness app（`GET /` → `Hello, Nova!`，普通路由要构造 `NovaRequest` 与 DI scope）；这一节用的是 **raw lane** app（`app.raw_get`）。lane 本身就快：同样的串行循环，raw app 是 2,938，普通路由 app 是 1,073。所以 43× 是「raw lane 内 并发 vs 串行」，不是「修好了表 1 那个 app」。
2. **普通路由 app 拿不到这个数字**，而且是被显式拒绝的：普通路由要构造 `NovaRequest` 与 DI scope，两者都会进 Python，而 Mojo 线程里碰 Python 是**挂死**而不是报错。所以 `ssl_concurrent=True` 只放行「全部路由都是 raw + 没有中间件 / hook / 静态挂载 / 异常处理器」的 app，否则直接抛错——实测过：去掉这道闸门，服务不是变慢，是永远不应答。（4.1.0 给了一个出口：`ssl_concurrent_python=True`，代价是处理串行在 GIL 上。它对应下一节表格里的 python 行，**不是这里的 127k**。）
3. **表 2 的形状结论依然成立**：并发没有改变「TLS 单连接几乎不花钱」这个观察，它改变的是「并发越高吞吐越低」那一段——那条曲线的成因（一条连接占住整个循环）正是被移除的东西。表 1 / 表 2 是 3.3.0 之前的采集，未重采。

局限照旧：客户端与服务端同机 ⇒ 绝对值不是服务器上限；127,426 与明文的差距里仍含 TLS 记录加解密与客户端侧开销。

### 4.1.0：普通路由也能离开串行循环（2026-09-24）

上一节那句「普通路由拿不到并发派发」在 4.1.0 有了出口：`ssl_concurrent_python=True` —— accept 循环在派发前 `PyEval_SaveThread()` 放手 GIL，连接线程各自 `PyGILState_Ensure` 取用。于是该问的是**它值多少**：同一支 wrk、同一张证书、同一台机器、`GET /hit` 返回同样的 body，只有派发方式不同（`scripts/bench_tls_lane.{mojo,sh}`）：

| lane（1 worker，`-t4 -d10s`，keep-alive） | 100 并发 QPS | p99 | 400 并发 QPS | p99 |
| :--- | ---: | ---: | ---: | ---: |
| 串行（普通路由） | 8,767 | 264us | 6,344 | 328us |
| `ssl_concurrent_python=True`（普通路由） | **27,066** | 89us | **24,704** | 114us |
| `ssl_concurrent=True`（raw 路由） | 141,559 | 6.40ms | 95,149 | 12.62ms |

1. **反向缩放被消掉了** —— 这是最要紧的一条。串行还在走那条老曲线：8.8k → 6.3k（-28%，并发越高越慢）；开了 python lane 之后 27.1k → 24.7k（-9%，基本持平）。它治的是**形状**，不是绝对高度。
2. **收益 3.1×（100 并发）/ 3.9×（400 并发）**，p99 也跟着降（264us → 89us）：队不排了，好转的不止是吞吐。
3. **离 raw lane 还差 5.2×**，这个差就是「普通路由会进 Python」的价格 —— 线程取到了 GIL，处理仍要串行在它上面。所以这个开关该读成「把串行 accept 换成并发派发」，不是「把普通路由变成 raw」。

方法学与局限（同前）：客户端（wrk 4.1.0）与服务端同机，**绝对值不是服务器上限**，只用于同条件下的相对比较；两组都是 10s、keep-alive、自签 RSA-2048 全握手，采集时无 Socket errors 与非 2xx（复现时请照 `bench_tls_lane.sh` 末尾的提示自己核一遍）。同日按同一脚本复跑一次（100 并发）：9,710 / 27,642 / 130,345 —— 与上表的差在 ±10% 内，是同机采集的波动量级，**三条结论不变**。另：`raw` 那行的 p99 高于 `python`，是因为它跑在 5 倍吞吐上、排队性质不同，**不要读成「raw 更慢」**。

### 4.1.2：多进程 × 并发派发（2026-09-25）

上一节的三行都是**一个进程**。进程模型那一半（里「得走多进程」的那条路）此前只在理论上是通的：`nova serve --workers N` 拉起的 N 个子进程共享同一个端口需要 `SO_REUSEPORT`，而这个开关只能由 app 自己传 —— `src/main.mojo` 一直是自己传的，**所以 demo 能扩、别人家的 app 第二个进程直接 `AddressInUse`**。4.1.2 起由 `Nova.run` 替每个 app 判断（`is_worker_mode()`），于是「多进程能扩几分」才变成一个可以量的问题。同一支 wrk、同一张证书、同一台机器、同一份 harness（`WORKERS=N pixi run bash scripts/bench_tls_lane.sh`，100 并发 / `-t4 -d10s` / keep-alive）：

| lane | workers | QPS | p99 | 相对 1 worker |
| :--- | ---: | ---: | ---: | ---: |
| 串行（普通路由） | 1 | 3,612 | 2.30ms | — |
| 串行（普通路由） | 2 | 5,069 | 1.63ms | 1.40× |
| 串行（普通路由） | 4 | 7,636 | 324us | **2.11×** |
| `ssl_concurrent_python=True` | 1 | 18,104 | 507us | — |
| `ssl_concurrent_python=True` | 2 | 18,183 | 433us | 1.00× |
| `ssl_concurrent_python=True` | 4 | 25,589 | 104us | **1.41×** |
| `ssl_concurrent=True`（raw） | 1 | 101,857 | 11.92ms | — |
| `ssl_concurrent=True`（raw） | 2 | 102,601 | 11.03ms | 1.01× |
| `ssl_concurrent=True`（raw） | 4 | 86,045 | 14.09ms | 0.84× |

1. **多进程确实能扩，但远不是线性的** —— 串行 2.11×、python lane 1.41×（4 workers）。两个固有损耗：连接线程仍要过 GIL（python lane），以及 8 核机器上服务端与 wrk 客户端本身就在抢核。
2. **python lane 1→2 workers 几乎没涨**（18.1k → 18.2k）值得单独看：一个进程足够吃满当时可用的核，第二个进程上来是分 CPU 而不是加 CPU。核数增加才看得见收益。
3. **raw lane 加进程反而降**（101k → 86k）：单进程已经把这条 lane 跑满，多进程只是互相争抢。raw lane 不需要进程模型。
4. ⚠️ **这批绝对值不可引用**：采集时同机 load average 冲到 17.45（8 核），除服务端与 wrk 外还有常驻负载。同样的 python lane 单行在较低负载的日子测得 27,066（见上一节），本次单 worker 只有 18,104 —— **差的就是噪声**。上表的用途是**相对形状**（同一轮内横向比 workers），不是服务器上限；干净的绝对 TLS 基线仍待空闲机器重采（将在空闲机器上重采）。
