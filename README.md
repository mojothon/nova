<div align="center">
  <h1>🚀 Nova Web Framework</h1>
  <p><b>A High-Performance, FastAPI-Inspired Web Framework for Mojo 🔥</b></p>
</div>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/Mojo-1.0.0%20final-FF4B4B.svg?style=flat-square&logo=mojo" alt="Mojo Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Version-5.0.1-blue.svg?style=flat-square" alt="Nova Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Engine-Flare-blue.svg?style=flat-square" alt="Engine"></a>
  <a href="docs/benchmarks.md"><img src="https://img.shields.io/badge/Performance-117.6k%20QPS%20%C2%B7%204%20workers%20%C2%B7%20plaintext%20%C2%B7%20with%20middleware%20chain-brightgreen.svg?style=flat-square" alt="Performance: 117.6k QPS · 4 workers · 明文 · 带完整中间件链（裸热路径另有一套 339k 基线，方法学不同，不可互比）"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-gray.svg?style=flat-square" alt="License"></a>
</p>

## 📖 简介 (Introduction)

**Nova** 是一个基于 [Mojo 🔥](https://www.modular.com/mojo) 语言构建的下一代高性能 Web 框架，已完整运行于 **Mojo 1.2.0**（编译 0 error、全库 0 弃用警告；发行包同样以 1.2.0 预编译，见下文 Install 段）。它旨在打破传统 Web 开发中"开发效率"与"运行性能"的二元对立。

借助 Mojo 的系统级性能（零成本抽象、内存安全）与极佳的 Python 互操作性，Nova 提供了类似 **FastAPI** 的优雅开发者体验，同时在单核性能上实现了对传统 Python 框架的降维打击。除 Web 框架本体外，Nova 还内置了 ORM、GraphQL、WebSocket、可观测性、安全套件与一整套 **AI Agent 栈**（MCP / A2A / LLM Provider / Agent 编排）。

**对外定位 (Positioning)**: Nova 是 **Mojo 1.0.0 稳定 API 上最完整的 agent + web 一体化框架**——Mojo 1.0（2026-08-12 发布）编译器已 Apache 2.0 开源、Python interop 提速约 12x、interior origins 防悬垂指针对长驻 agent 进程友好。Nova 完整跑在 1.0.0 final（编译 0 error、全库 0 弃用警告），而 bellows 的 b2 代码仍处于迁移窗口内，这是 Nova 当前独有的生态身位。

## 🧭 版本与兼容性承诺 (Versioning & Backward Compatibility)

自 **0.4.0** 起，Nova 正式启用 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)（SemVer）：

- **主版本号 (MAJOR)**：存在不兼容的 API 变更时递增；迁移指南将随发布说明提供。
- **次版本号 (MINOR)**：以向后兼容的方式新增功能时递增。
- **修订号 (PATCH)**：向后兼容的缺陷修复时递增。
- 版本号单一来源为根目录 `VERSION` 文件，`pixi.toml` 与文档同步维护。
- 在 `1.0.0` 之前（0.x 阶段），任何 0.x.y → 0.x.z 升级都视为可包含不兼容变更的版本，但在 **同一次版本号内**（例如 0.4.0 → 0.4.1）保证不引入破坏性变更。
- **自 1.0.0（2026-09-07）起**：不兼容变更只在 MAJOR 递增时引入，MINOR 与 PATCH 严格向后兼容（API 与行为双承诺）。公共 API 冻结范围以 `nova` 包顶层导出面为准；0.x 阶段全部破坏性变更（含 1.0.0 收口的最后两处）已封存于 [迁移指南](docs/migration-guide.md)。
- 变更明细始终记录于 [CHANGELOG.md](CHANGELOG.md)，遵循 Keep a Changelog 规范。
- ⚠️ **5.0.0 已发布（当前 5.0.1），其中含两处破坏性变更 —— 从 4.x 升级前先看这两条**。
  cache 改造删掉了两个名字，影响面其实**很小**（删掉的 `get()` 在仓库内只有测试用，`CacheEntry` 至今零调用点），
  但**冻结面的形状确实变了** —— 按 1.0.0 起自己写下的承诺，那就只能走 MAJOR，不能因为「用的人少」降成 MINOR。
  从 4.x 升级前请先看这两条（5.0.0 的两处破坏）：
  1. **`ResponseCache.get()` 删除**（原返回 Python dict 或 None，碰 CPython）⇒ 读缓存改用纯 Mojo 的
     `lookup()`，返回 `Optional[CacheEntryData]`：判命中从「`store.get(k)` 是否为 None」改成
     「`store.lookup(k)` 的真假」；取字段从 `store.get(k)["etag"]` 改成 `store.lookup(k).value().etag`
     （另有 `body` / `status` / `content_type` / `ttl_s`）。⚠️ `lookup()` 和 `set()` 一样是 **`mut`** 方法
     （命中会刷新「最近用过」的顺序）⇒ 需要一个**具名变量**，`ResponseCache().lookup(k)` 这种对临时值的调用不合法。
  2. **导出类型 `CacheEntry` 删除**（零调用点，且和真正的条目类型 `CacheEntryData` 只差一个后缀）⇒
     **无代码可迁**；若你确实持有它，改用 `CacheEntryData`，也就是 `lookup()` 返回的那个。
  - **不受影响**：`RedisResponseCache.get()` 原样保留 —— 跨进程取条目本来就要碰 Python。
  - 完整对照表与背景见 [迁移指南 5.0.0](docs/migration-guide.md)，逐条明细见
    [CHANGELOG.md](CHANGELOG.md) 顶部的 `### Breaking Changes` 块。
- 发布决策规则与端到端发布流程见 [docs/release.md](docs/release.md)。当前分发渠道：**Prefix conda channel（`mojo-force`）**——`pixi add nova -c https://prefix.dev/mojo-force` 安装，自 0.5.0 起持续分发（0.12.0 起含任务执行历史 / i18n 管线 / trace 采样 / 迁移工具增强四项内核能力；0.11.1 起含服务端会话 + H3 GIL 修复；MCP/A2A 全栈随 0.10.0 build 4 补传）。源码仓库 `mojothon/nova` 保持私有，不提供 GitHub Releases 源码分发。
- **0.5.0（2026-08-19）**：零 SDK 的 OTLP/HTTP 导出、异步 ORM（`AsyncEngine`，asyncpg）、公开性能基准报告与贡献者治理资产（CONTRIBUTING / SECURITY / CODE_OF_CONDUCT / issue&PR 模板）；无已知破坏性变更。

## ✨ 核心特性 (Key Features)

- ⚡ **极致性能 (Blazing Fast)**: 基于 Flare 异步 I/O 引擎 + SO_REUSEPORT 内核级分发，单 Worker 实测 **31,182 QPS**，4 Worker 扩展至 **117,614 QPS**（近线性 3.77x），达成 100k+ 目标，逼近 Go/Rust 级别性能。
  ⚠️ **这两个数字的车道是「明文 + 带完整中间件链 + 单机 wrk + keep-alive + 极小 JSON + 无数据库」**——它是框架开销的下界，不是生产吞吐；**裸热路径**另有一套 4 workers 339,097 QPS 的基线，**方法学不同，不可与上两行直接比较**（两套基线的读法见 [docs/benchmarks.md](docs/benchmarks.md)）。
- 🧵 **多 Worker 进程模型 (3 Modes)**: `nova worker.mojo` 提供单进程（默认）、`--worker` 从属、`--workers N` 主从监督三种运行时模式；master 每 500ms 监控、崩溃自动重启，优雅停机（SIGTERM → 10s → SIGKILL）。
- 🌳 **高性能路由 (Radix Tree Routing)**: 底层采用 **Arena-based Segment Trie**（基于内存池的基数树），支持动态路径参数、路由组（`RouterGroup`）、版本化路由（`VersionedGroup`），$O(K)$ 级极速匹配。
- 🧅 **洋葱模型中间件 (Onion Architecture)**: 内置 `RequestID`、`Recovery`（异常恢复）、`Logger`、`CORS`、`RateLimit`、`Compression`、`ProblemDetails`（改写 RFC 9457 错误体）、`LegacyErrors`（回退 1.x 错误体）中间件，支持上下文状态传递与自定义中间件。
- 🌐 **HTTP/1.1 + HTTP/2 + HTTP/3 + TLS + 流式 (Protocol)**: 基于 Flare sans-I/O 的 HTTP/2（TLS 上走 ALPN h2；明文端口另支持 RFC 7540 §3.2 的 `Upgrade: h2c`，回 `101 Switching Protocols` 后在同一条连接上说 HTTP/2 —— 2026-09-28 在发布包上实测）与 HTTP/3（QUIC, `run(http3=True)`,后台线程共享同一 app handler）,TLS 阻塞握手、HTTP/1.1 keep-alive、SSE / NDJSON / 流式响应与后台任务。⚠️ 发 `Upgrade: h2c` 时务必附带**合法的** `HTTP2-Settings`：它是 SETTINGS 帧去掉 9 字节帧头之后的 payload 再 base64url —— 留空等于没有提供，服务端会依法忽略这次升级、照常回 `200`（这正是「明明发了 Upgrade 却仍停在 HTTP/1.1」最常见的原因；同一服务端实测：空值回 `200`，换成合法 payload 立刻回 `101`）。
- 🗄️ **ORM 全家桶 (Data Layer)**: 同步 ORM 支持 SQLite / PostgreSQL / MySQL，含连接池、关系、Migration v2；**异步 ORM**（`AsyncEngine` 统一 API + 三后端：PostgreSQL=asyncpg 事件循环池、SQLite/MySQL=后台线程池）解除高并发下同步 ORM 阻塞事件循环的问题。另有 `ETag/304` 与 `ResponseCache` 缓存层，支持 **Redis 分布式后端**（`CacheMiddleware.redis()`，跨 worker/跨进程共享缓存）。
- 📈 **可观测性 (Observability)**: metrics / health（liveness + readiness）/ 结构化日志轮转 / W3C 分布式追踪，以及 **零 SDK 的 OTLP/HTTP 导出**（对接 OpenTelemetry Collector / Grafana Tempo / Jaeger）。
- 🛡️ **安全套件 (Security)**: JWT、bcrypt 风格哈希、CSRF、Security Headers、请求校验（Schema → 422）、API 版本化。
- 🤖 **AI Agent 栈 (AI Stack)**: MCP Server/Client（tools / resources / prompts 全量）、A2A（Agent Card / Task / 持久化）、LLM 多厂商 Provider（OpenAI / Anthropic 零 SDK 原生客户端 + Fallback + CostLedger）、ReAct Agent 编排 / HITL / SSE / 多智能体（`MultiAgentOrchestrator`）。
- 🧰 **开箱即用的 Agent 工具 (Agent Toolset)**: 内置原生工具集（`Tool` trait 编译期静态分发：read_file / write_file / glob / grep / bash / web_fetch）让 agent 开箱即用；三层权限模型（read-only / workspace-write / full）+ 工具黑名单 + pre/post hooks 保障生产安全；SQLite 会话持久化 + token 预算压缩（FireClaw `/compact` 同思路本地实现）；Python SDK（`src/nova_sdk`，零依赖 HTTP 客户端）。
- 🕸️ **实时与扩展 (Realtime & Extensions)**: WebSocket 房间（单/多核）、纯 Mojo 递归下降 GraphQL 引擎、DI 容器、事件总线、后台任务、OpenAPI 派生。
- 🧩 **SSE 超媒体 (Datastar)**: `nova.datastar` 直接生成 Datastar 1.0 协议的 `datastar-patch-elements` / `datastar-patch-signals` 事件（复用 SSE 续传与 `SseChannel`），一行代码把服务端渲染片段/信号推送进页面。
- 🥇 **Redis 任务队列 (Task Queue)**: 纯 Mojo RESP 客户端（libc socket FFI，零 Python 热路径）+ `TaskBroker`/`QueueWorker`，LPUSH/BRPOP 实现跨进程/多 worker 分布式队列，失败自动重试、超限进死信队列（DLQ），含 pending/dlq_size/peek_dlq/flush 运维 API。另有**可靠路径** `enqueue_reliable`/`reserve`/`ack` + `ReliableQueueWorker`（可见性超时 + 超时回收，worker 被杀不丢任务，见 [docs/redis.md](docs/redis.md)）。
- 🔬 **DevTools 运行时自省 (DevTools)**: `DevTools.register_routes(app)` 一行挂载 `/__nova__/*` JSON 端点（status / routes / requests / orm / middleware 耗时聚合），`dev.install()` 请求日志中间件自动记录 method/path/status/duration 与中间件时间线（`set_max_logs` 裁剪），供外部 UI/调试工具消费。
- 🐍 **无缝 Python 生态 (Python Interop)**: 零成本调用 Python 标准库与第三方包（sqlite3 / asyncpg / MAX Engine），`nova.llm` 提供 MAX Engine 推理集成（CPU 实测端到端可用）。
- 🛠️ **企业级工程化 (Enterprise Ready)**: MVC 风格路由组、会话管理、依赖注入；CI 双层性能门禁 + 全库零警告门禁，保证回归安全。

## 🏗️ 架构设计 (Architecture)

Nova 采用严格的四层架构设计，确保了底层的高性能与上层的易用性：

```mermaid
graph TD
    subgraph Layer 4: Application & Ergonomics
        C[Controllers / Handlers]
        DI[Context & State Management]
        PY[Python Interop: SQLite/asyncpg/MAX]
    end

    subgraph Layer 3: Service & Routing
        M1[Recovery Middleware] --> M2[CORS Middleware]
        M2 --> M3[Auth Middleware]
        M3 --> R[Arena-based Segment Trie Router]
    end

    subgraph Layer 2: Protocol
        P[Zero-copy HTTP Parser / H2]
        REQ[NovaRequest] --- RES[Response]
    end

    subgraph Layer 1: Async I/O Runtime
        F[Flare Event Loop / Reactor]
    end

    Client((Client)) <-->|HTTP/1.1 / HTTP/2| F
    F <--> P
    P <--> M1
    R <--> C
    C <--> PY
```

在 Layer 1 之上，`worker.mojo` 通过 SO_REUSEPORT 让多个进程共享同一监听端口，由内核完成连接级负载分发——这是 4 Worker 近线性扩展到 117k+ QPS 的关键。完整的协议、中间件与路由文档见 [docs/architecture.md](docs/architecture.md)。

## 🗺️ 生态模块地图 (Module Map)

```text
nova/
├── core/          请求、中间件管道、异常处理、生命周期钩子
├── app.mojo       Nova facade: 路由/中间件/静态挂载/metrics/health/run()
├── datastar.mojo  Datastar SSE 超媒体事件（patch-elements / patch-signals）
├── http/          HTTP/1.1 + HTTP/2 + HTTP/3(QUIC) + TLS、responses、StaticFiles、模板、SSE/NDJSON、流式
├── routing/       Segment Trie、RouterGroup、RouteRecord、版本化路由 + validation/ 校验
├── middlewares/   RequestID / Recovery / Logger / CORS / RateLimit / Compression / ProblemDetails / LegacyErrors
├── observability/ metrics、health、NDJSON 结构化日志（W3C trace）、OTLP/HTTP 导出
├── security/      JWT、bcrypt 风格、CSRF、SecurityHeaders
├── cache/         ETag + 304、ResponseCache + Redis 分布式后端
├── devtools/      /__nova__/* JSON 端点（routes/requests/orm/middleware）+ 请求日志中间件
├── orm/           同步 ORM（SQLite/PG/MySQL、连接池、关系、Migration v2）+ 异步 AsyncEngine
├── serialization/ 原生序列化 ·  di/ DI 容器 ·  tasks/ 后台任务 + Redis 队列/DLQ ·  events/ 事件总线
├── graphql/       纯 Mojo 递归下降引擎 ·  ws/ WebSocket 房间
├── mcp/           MCP Server（tools|resources|prompts）+ Client
├── a2a/           Agent Card / Task / SQLite 持久化
├── llm/           多厂商 Provider（OpenAI/Anthropic）、Fallback、CostLedger、MAX Engine
└── agent/         ReAct 循环、HITL、SSE、AgentPipeline、MultiAgentOrchestrator、SQLite store
```

## 📊 性能基准测试 (Benchmarks)

在相同的硬件环境下，Nova 展现出了惊人的吞吐量与多进程扩展性。以下是使用 `wrk`（keep-alive 长连接）进行的极限压力测试结果（挂载完整中间件链与路由匹配）。

**测试环境:** 8 核 | 中间件链穿透 | `wrk -t8 -c400 -d10s http://127.0.0.1:8080/`

```text
— 单 Worker —
Requests/sec:  31182

— 4 Worker (--workers 4, SO_REUSEPORT 内核分发) —
  1181282 requests in 10.04s
Requests/sec:  117614.20
Latency      3.83ms   (97.30% < 84.71ms)
```

> 扩展比 3.77x（4 进程近线性扩展），达成 100k+ QPS 目标。完整可复现的压测脚本见 `tests/bench.py`（raw-connect smoke 门禁）与 `.github/workflows/ci.yml`（wrk 扩展性门禁，min 60k）。详细的公开性能基准报告（环境、方法、分层负载、复现步骤、解读与限制）见 [docs/benchmarks.md](docs/benchmarks.md)。上述数值为 **first-party 自测**（Nova 0.11.1 / Mojo 1.0.0 final / MAX 26.5.0，i7-9700K 快照），未经第三方独立复现——版本与硬件口径及独立复现步骤见 [docs/benchmarks.md](docs/benchmarks.md)「软件版本快照 / 复现步骤 / First-party 属性声明」。

### ⚔️ Nova vs FastAPI

| 维度 | Nova (Mojo) | FastAPI (Python) |
| :--- | :--- | :--- |
| **单核 QPS (极简 JSON)** | **~31,000** | ~4,000 - 7,000 |
| **多核 QPS (4 Worker)** | **~117,000+** | 受 GIL 限制，多进程需自行编排 |
| **底层运行时** | Flare (epoll/kqueue) | Uvicorn / asyncio |
| **路由算法** | Arena Segment Trie | 正则表达式匹配 |
| **类型系统** | 严格编译期检查 | 运行时 Pydantic 校验 |
| **数据库集成** | 原生 ORM（同步 + 异步 AsyncEngine：PG/SQLite/MySQL 三后端） | SQLAlchemy / asyncpg |
| **AI 生态** | 内置 MCP / A2A / LLM / Agent | 需自行组装 |

## 🚀 快速开始 (Quick Start)

### 1. 环境与安装

需要 [Mojo 1.2.0](https://www.modular.com/mojo)（1.2.x 系列）与 [pixi](https://pixi.sh)：

```bash
# 先把 mojo-force 频道加进项目（`pixi add -c` 在新版 pixi 已被移除）
pixi workspace channel add https://prefix.dev/mojo-force

# 安装 nova；同时把 mojo 锁到 1.2+ —— 当前发布的 nova 预编译产物是
# Mojo 1.2.0 编的（与 json 0.2.1 / flare 0.4.2 的 mojo>=1.2 成套），编译器
# 比 mojoc 旧会直接拒绝加载：'precompiled file ... is incompatible with the
# current version'。这条约束不写，装完就是编译不过。
# ✅ 2026-11-06 已重发 5.0.1 build _1：此前的 _0 文件被原地替换成 1.2 构建、
# repodata 却还是旧 pin（mojo <1.1 / json <0.2 / flare <0.4），解算必炸；
# _1 的 repodata 与文件一致（mojo >=1.2.0 / json >=0.2.1 / flare >=0.4.2），
# 解算器默认就取它。透明环境实测 `pixi install` + 包内编译冒烟通过。
pixi add nova "mojo>=1.2.0,<2"

# 验证安装：mojo 没有 -e / -c 之类的即时执行入口（`mojo run` 只接受文件，
# 否则只有 repl），所以这一步确认 mojo 与 nova 的预编译包都到位即可 ——
# 真正端到端的确认是下面第 2、3 节那个跑起来并能应答的 app。
pixi run mojo --version
ls "$(pixi run printenv CONDA_PREFIX)/lib/mojo/nova.mojoc"
```

### 2. 编写你的第一个 API

```mojo
# main.mojo
from nova import Nova, NovaRequest, Response, text
from nova.http.responses import json

def hello(req: NovaRequest) raises -> Response:
    return text("Hello, Nova!")

def health(req: NovaRequest) raises -> Response:
    return json('{"status": "ok"}')

def main() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.get("/health", health)
    app.run(port=8080)
```

如需 Python 生态互操作，可直接 `Python.import_module("sqlite3")` 等，零成本调用。

### 3. 启动服务器

```bash
pixi run mojo run main.mojo
```

```text
Nova Framework is running!
Listening on http://0.0.0.0:8080
Powered by Nova Team.
```

访问 `http://127.0.0.1:8080/hello` 得到 `Hello, Nova!`，`/health` 得到 `{"status": "ok"}`。以上命令与这段输出都在干净环境实测过（发布包 + `pixi run`，无额外链接参数）。更完整的入门教程见 [docs/getting-started.md](docs/getting-started.md) 与 [docs/tutorial.md](docs/tutorial.md)。

⚠️ **不要写成 `mojo run -I src main.mojo`** —— 那是 nova **源码树内部**的写法，在你的项目里 `src/` 并不存在；而在 nova 仓库根目录对自己的 `.mojo` 加 `-I src`，会让 Mojo 编译器直接段错误（`Segmentation fault` 可稳定复现）。要从源码树跑仓库自带的 demo，见 [docs/getting-started.md](docs/getting-started.md)。

### 4. 多 Worker 扩展

```bash
pixi run mojo run main.mojo --workers 4   # master 监督 4 个 worker（SO_REUSEPORT 内核分发）
```

运行时模式、监控与优雅停机细节见 [docs/worker.md](docs/worker.md)。

## 🧪 测试与质量保障 (Testing & Quality)

- **全量测试**：`pixi run test` 整跑通过 —— 覆盖 HTTPS/TLS、HTTP/2、HTTP/3、AsyncORM、grpc e2e、卸载车道、传输层客户端、凭据脱敏、JSON 转义、RFC 9457 错误体等；`tests/` 下 **164** 个 Mojo 测试文件（2026-11-10 清点）。⚠️ 通过的计数**只在下面那张表里维护一处**：同一份 README 里写两份迟早一份过期 —— 这里曾是 `109 passed`（2026-09-17），与表里的 `129 passed`（4.1.3）并存了很久都无人察觉。
- **零弃用警告门禁**：`scripts/zero_warning_gate.sh` 已挂接 CI，覆盖 `mojo build` 入口闭包 + `mojo precompile` 全包（flare/json 走独立发布的 pixi 依赖）；当前 src + tests 全库 0 警告。
- **门禁单一入口**：`pixi run gates`（5 道静态）/ `pixi run gates-full`（+ 零警告 + 文档片段编译 + 文档引用存在性，约 12 min，CI 跑这一档）。`bash scripts/install_hooks.sh` 装上 pre-push 钩子后，红灯在推送那一刻就被挡住 —— 起因是 `gate-no-bare-assert` 曾在 CI 里红了两周无人发现（见 [docs/ci.md](docs/ci.md) 第七节）。
- **CI**：`.github/workflows/ci.yml` 含构建、门禁聚合入口、全量测试与双层性能门禁（smoke min 8k + wrk 扩展性 min 60k）。
- **转义与 JSON 生成类模块**必须经 `from json import loads` 真实解析断言（禁止纯子串匹配），否则发现不了根未闭合/错层/转义缺失；详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## ⚠️ 诚实的局限性 (Honest Limitations)

前面的章节讲的是 Nova **能**做什么。这一节讲它**不能**做什么、什么**没被验证过**，以及我们是怎么知道的。对已经发布 1.0.0 的项目，这比再多一个特性更能说明可信度——**发现本节与实现不符，请直接报 issue**。

### ✅ 已验证（命令可复现）

| 项目 | 状态 | 怎么复现 |
| --- | --- | --- |
| 全量测试 | 161 passed / 0 failed / 2 skipped（2026-11-10；2 skipped 是 docker 依赖的 PG/MySQL 冒烟与故障注入，本机无 docker 时合法跳过） | `pixi run test` |
| 零弃用警告 | src + tests 全库 0 警告 | `bash scripts/zero_warning_gate.sh` |
| 单 worker 吞吐 | 31k+ QPS（wrk, loopback, keep-alive，**带完整中间件链**，0.11.1 基线） | 见 [docs/benchmarks.md](docs/benchmarks.md) |
| 4 worker 吞吐 | 117k+ QPS（SO_REUSEPORT 分发，同上方法学） | 同上（另有一套**裸热路径**基线 92,690 / 339,097，方法学不同，不可与上两行直接比较） |
| 慢端点隔离 | 快路径 p99 360.51 ms → 5.50 ms | 同上（卸载车道） |
| 平台 | Linux x86-64（Ubuntu）+ Mojo 1.0.0 final | — |

### ❌ 未验证（请勿当作已支持）

- **只有 Linux**。macOS / Windows 从未编译或运行过；`--workers` 依赖读取 `/proc/self/cmdline`，Windows 上必然不可用。
- **性能数字只来自单机 wrk**：回环网络 + keep-alive + 极小 JSON，无 TLS、无数据库、无跨机。117k 是上界，不是生产吞吐——真实业务请把这些数字当成"框架开销的下界"。
- **没有第三方安全审计**。JWT / 密码哈希 / CSRF 是自有实现，未经密码学审计；默认配置不等于合规结论。
  2026-10-12 补了一轮**内部自查** —— 自查不是审计，也不能替代审计，它只能说明「我们查过这几项、结论是这样」：
  - **JWT**：不读 token 自带的 `alg`，始终按 HS256 重算 HMAC 后比对 ⇒ `alg: none` 与算法混淆都不成立；签名比对是常量时间（先比长度、再逐字节 XOR 累加，无提前退出）；**缺 `exp` 直接拒绝**（不存在「永不过期」的令牌）；`nbf` 默认校验。没做的是 `aud` / `iss` 校验 —— 两者是可选声明，多服务互发令牌时请自己校验。
  - **CSRF**：`CsrfConfig.constant_time` 默认开，比对走逐字节 XOR 累加；长度比较刻意留在循环外（长度不是秘密）。
  - **密码哈希**：`$nova-bcrypt$` 自有 KDF（50 rounds）比对走 `constant_time_compare`；legacy `$2a$/$2b$/$2y$` 委托 Python `bcrypt.checkpw`。
  - ⚠️ 自查**发现并修掉一处**：签发与验证此前都不拒绝空 `secret` —— 空 HMAC 密钥不是弱密钥而是没有密钥，任何知道算法的人都能伪造出会被接受的令牌。现在两侧都直接抛错（`jwt_create` / `jwt_verify`）。**≥32 字节仍是建议而非强制**（RFC 7518 对 HS256 的要求）：强制会打断现有部署，短密钥的风险请自行评估。
- **PostgreSQL / MySQL 只跑过 docker 冒烟**（`deploy/` 下的 compose + `db_smoke.sh`）；**故障注入 2026-10-12 起有了**（`scripts/db_faults.sh` + `tests/test_db_faults.mojo`，两者一起进了 CI 新 job `external-db` —— 此前 CI 里**没有任何外部数据库的 job**，连 happy path 都只在本地跑过）。8 条故障，每条都是**同一条语句的前后对照**（先必须成功、再必须抛错）：少了前半，「它抛错了」与「服务压根没起来」在观测上无法区分，那不是故障注入而只是连通性检查。
  - **PG**：`pg_terminate_backend` 杀掉后端后下一条语句抛错、且服务仍可用；`statement_timeout` 触发后连接未被污染；事务中途被杀不留半提交；端口不可达抛错而非崩溃；池到 `max_size` 后 `acquire()` 抛错而非超发；租借期间死掉的连接不会被池再发出来。
  - **MySQL**：`KILL CONNECTION` 后抛错、且服务仍可用；端口不可达抛错而非崩溃。
  - ⚠️ 故障注入**发现并修掉一处**：`ConnectionPool.release()` 归还一个「租借期间被杀掉」的 PG 连接时会**抛异常** —— `_release_postgres` 无条件 `conn.rollback()`，而死后端上任何语句都必然失败。后果是请求已经熬过了故障，却在归还连接这一步 500，且错误信息指向 `release()` 而不是故障本身。现在 rollback 失败即视为连接已死：丢弃它、以 `close=True` 归还，下次借出新建。
  - **长时间与高并发同一天也补上了**（`scripts/db_soak.sh` + `tests/test_db_soak.mojo`，同一个 CI job）：4 个 worker 进程 × 2000 轮借还 × 池上限 4，服务端峰值连接 **16 = 上限**（触到且不越 —— 只断言「不超过」是不够的，一次峰值仅 5 的运行同样会通过，所以下限也一起断言）；最老 backend 的存活时长 ≈ 运行时长（连接是真在复用，不是每轮重建）；fd 全程 61→61。
    - **并发走多进程而不是多线程**：nova 的 PG 池包的是 psycopg2，而 `run_blocking` 的 offload 线程**不持 GIL** —— 从那里借还在架构上就不支持，这不是「没测」而是「测不了」。多进程本来就是生产模型（`--workers N`，每进程一池）。
  - **池 acquire 时不探活**（已知行为，已固化成测试）：空闲期间被杀的连接会被原样借出，第一条语句抛 `OperationalError` —— 探活要给每次 acquire 加一次数据库往返，nova 不替调用方付这个代价，而 SQL 失败本来就该由调用方处理。归还时该连接会被丢弃，下一次借出是健康的（租借期间被杀的则由 `release()` 兜住，见上一条修复）。
  - **仍未验证的**：**MySQL 只有 driver 冒烟** —— nova 的 `ConnectionPool` 只实现了 sqlite 与 postgresql，**MySQL 没有池是有意边界**（2026-11-05 判定，理由与「何时补」见 [docs/orm.md](docs/orm.md)）：没有故障注入与 soak 全套验证的池分支只会造出又一个「写着支持但没人验证过」的半截状态，且 `mysql://` 的池化随时可作纯加法补上、不被 MAJOR 卡。所以 soak 与池相关的一切都只覆盖 PG；网络是回环（无跨机、无真实丢包与重传）；跑的是分钟级，不是小时 / 天级的持续负载。生产默认仍是 SQLite。
- **LLM Provider 端到端覆盖** —— OpenAI / Anthropic 是公开 API + 本地 mock；**Ollama 与 OpenAI 兼容厂商（DeepSeek / Qwen / Gemini，见下条）打的是真服务**：2026-09-28 起 `tests/test_llm_ollama_live.mojo` 会在装了 Ollama 的机器上真实完成一次对话，校验非流式响应解析（content / model 回显 / `prompt_tokens` / `completion_tokens`）、`chat()` 对 `stream=True` 的强制关闭（不会吐回 SSE 帧）以及 `chat_stream` 的真流式分块；没装 Ollama 或没有已装模型时该测试**跳过**（打印 `SKIP:` 退出 0），既不红也不假绿。
  ⚠️ 联调实测出一点：`ollama_provider()` 的默认模型是 `llama3.1`，**本机没装该模型就直接失败** —— 要显式传 `ChatRequest.model`。
  **只剩 Mistral 未验证**：`nova.llm.extra` 的四个带 key 工厂都是 `OpenAICompatProvider` 的预置（换 `base_url` 而已，见 [docs/llm.md](docs/llm.md)）。**DeepSeek 于 2026-11-05、Qwen 与 Gemini 于 2026-11-06 真机联调通过**（`tests/test_llm_extra_live.mojo`，run_tests.sh 节 127：真实补全 + 真流式 + usage 解析，并当场揪出 `ChatRequest.model` 默认 `"gpt-4o"` 盖掉所有厂商默认的 bug）；Qwen / Gemini 是经 `<前缀>_BASE_URL` / `_MODEL` 覆盖打到私有网关的，验的是 **OpenAI 兼容协议路径**而非工厂默认 URL（公网默认端点未验证），Gemini 网关还实测出共享账号池的间歇 `502`，节 127 因此加了瞬态错误重试一次（4xx 与畸形流照旧不重试）。**Mistral** 只做过字段级单测——`tests/test_llm_extra.mojo` 断言的是 `base_url` / 默认模型 / 环境变量名这三个字段——按需搁置。该测试对四厂通用——环境里有哪家的 key 就真跑哪家，缺 key 的打印小写 `skip:` 跳过，设了 key 再跑即验，不再需要写新测试。
- **HTTP/3 用 flare 原生客户端验证**，未与浏览器或第三方 QUIC 栈做互通测试。
- **HTTP/2 互通补上了两个第三方实现，已知缺口已随 flare 0.4.1 关闭**（2026-11-05）：`tests/test_h2.py`（Python `h2` 包，25 项断言）+ run_tests.sh 节 53 的互通块覆盖 **curl（libcurl/nghttp2）与 nghttp（nghttp2 参考客户端）**——GET 两侧、curl 的 POST（含请求 DATA 帧）、**nghttp 的 POST**（HEADERS 带 PRIORITY 标志，RFC 7540 §6.2）与同端口 HTTP/1.1 回退 **5/5 全绿**。nghttp POST 曾被 flare 0.3.1 的发包缺陷挂住（把 5 字节 PRIORITY 前缀当 HPACK 解，`hpack: index 0`），flare 0.4.1 修复后自动转 PASS。浏览器 / nginx / Envoy 仍未互通测试——与 HTTP/3 是同一类缺口。

### 🚧 已知缺口（按影响排序）

每条末尾的编号指向 [2.0 待办清单](docs/plans/roadmap-v2.md)——那里把这堆「半截状态」分成：🟥 必须等 MAJOR / 🟧 2.0 候选 / ⬜ 有意保留的设计 / 🟦 待判定 / 🟩 其实 1.x 就能做。不确定性在清单里结算，不在这里。


清单是活的：新发现的半截状态先进这里，能不能在 1.x 修由那份清单判定。

1. **请求路径上的 Python 是「按需」而不是「必然」**：`NovaRequest` 构造时那两次 `Python.dict()` 已经去掉（`req.di` / `req.di_overrides` 延迟物化，真的装了 DI 才建），中间件读配置的那一半也改成配置随 handler 携带（`nova.middlewares.configs`，实测两条中间件链 `14.5k → 41k` QPS）。现在**是否碰 Python 取决于用了哪些能力**：DI / session / i18n / Jinja2 模板 / ORM / metrics 埋点，挂上任何一个就回到受 GIL 约束的那一侧（DI 本就是给 sqlite3 连接这类 Python 对象住的，i18n 目录仍是进程级 `sys` 状态）。还有一个已经拆掉的默认来源：`run()` 过去会自己托管 `/docs` + `/openapi.json`，而那两条是普通路由 —— 于是「默认路径」凭应用没写过的代码回到了受 GIL 一侧；09-22 起这两条必须显式开启（`app.enable_openapi_docs()`，见 ✅ [V2-04](docs/plans/roadmap-v2.md)），挂了才算回到这里。所以「默认路径仍受 GIL 约束」这句话只对挂了这些能力的应用成立；要拿满性能仍走 raw 路由（见 [docs/slow-endpoints.md](docs/slow-endpoints.md)）——它是唯一「Nova 能证明纯 Mojo」的通道，因此既能跑在卸载 worker 上，也能让 HTTP/3 反应器跳过 `PyGILState_Ensure`（见 [docs/http3.md](docs/http3.md)）。 🟧 [V2-10](docs/plans/roadmap-v2.md)。
2. **多 worker 不共享内存状态**：SO_REUSEPORT 只是内核分发。会话 / 响应缓存要跨 worker 一致必须挂 Redis 后端（已支持）；限流计数**不是**跨进程的——每 worker 一个计数单元（见第 9 条）；**WS 房间、指标计数器仍是每进程一份**（**进程内事件总线**2026-09-23 起有了 Redis Pub/Sub 后端 `nova.events.RedisBus`，与原有的 UDP 组播版 `CrossProcessBus` 同签名选一种即可；**SSE 重放缓冲**同一天起可以跨 worker 补齐：各 worker 仍各写各的 journal 文件，记录经总线互相同步，`SseJournalFanOut.replay_after` 先补齐再重放），清单与几条出路见 [docs/worker.md](docs/worker.md) 的「跨进程状态边界」。
3. **任务队列的 ack（已收口，4.0.0）**：`TaskBroker` 的 `reliable` 默认已由 `False` 翻成 `True`（`src/nova/tasks/broker.mojo`）—— 自 4.0.0 起 `enqueue` / `consume` 这组朴素 API **由可靠路径提供服务**：消息被 reserve 而不是被 `BRPOP` 弹出，ack 之后才真正离队，租约超时会被回收并重新投递。于是 worker 崩溃 / 被 SIGKILL / handler 抛错时，代价是**延迟而不是丢任务**（`max_attempts` 与 DLQ 因此才真正生效——重试的前提是消息还在）。要回到旧的弹出即删：显式 `TaskBroker.connect(host, port, reliable=False)`，语义与 4.0.0 之前完全一致，而**那条路仍然会丢**——这就是本条留在清单里的唯一理由。两条诚实限制：**at-least-once**（超时重投意味着同一个 handler 可能跑两次，幂等要自己做）；崩溃残留的是**任务 id 的租约**，不是任务本身。用法见 [docs/redis.md](docs/redis.md)「可靠队列」。 ✅ [V2-17](docs/plans/roadmap-v2.md) —— **已结算**：并行的可靠 API（`enqueue_reliable` / `reserve` / `ack` / `reclaim_expired` / `fail_reliable` + `ReliableQueueWorker`）于 2026-09-23 以纯加法落地，默认值在 4.0.0 翻转（属 MAJOR）；「不传参的 broker 是可靠的」由 `tests/test_broker_reliable_switch.mojo` 钉住，旧的对照断言已从 `tests/test_known_gaps.mojo` 移出，`tests/test_reliable_queue.mojo` 41 条断言照旧。 ⚠️ 升到 4.0.0 之前先排空旧队列：两条路径的键空间不互通（可靠路径用 `<queue>:r*`），存量消息只有旧路径的计数器看得到。
4. **TLS 服务器是单线程串行 accept**：`serve_tls`（`src/nova/http/tls_server.mojo`）是一个 `while True` —— accept → 等首字节 → 握手 → 处理 → 下一个，**一个连接在被处理的期间，其他连接不会被 accept**。已经装了握手前的 `poll` 等待（完成 TCP 握手后一个字节都不发的客户端不再拖住整条循环，实测 9.8s → 4.7s），并发 accept 一度被认为做不了（Python interop 从 Mojo pthread 调用在 Python 3.14 下会崩，而 handler 仍可能碰 Python）—— 这个死结已在 2026-09-24 被绕开，见下。上面 31k / 117k 那两个吞吐数字**只覆盖明文**；TLS 的并发能力照 **2026-09-23 的口径**实测如下（同一台机器、同一份 harness app 对照跑）：

  | 并发连接 | 明文（1 worker） | TLS（1 worker） |
  | ---: | ---: | ---: |
  | 1 | 20,855 | 20,516 |
  | 10 | 36,574 | 12,492 |
  | 50 | 45,027 | 4,707 |
  | 100 | 48,484 | 3,011 |
  | 400 | 31,864 | 1,018 |

单连接时两者几乎一样（握手与加解密在长连接上摊薄后接近免费），但 TLS **随并发单调下跌**：400 并发只剩 1,018 QPS，是明文的 1/32；4 workers 能把 TLS 抬到 2,893（扩展比与明文相同，SO_REUSEPORT 照常分发），绝对吞吐仍被那条串行循环卡住。曲线、采集脚本与方法学限制见 [docs/benchmarks.md](docs/benchmarks.md)「TLS（HTTPS）并发上限 —— V2-18 实测」——**绝对值受采集时同机其他负载影响，只用于相对比较，干净的绝对基线待重采**。

**但这条已经不再是没有出路**：2026-09-24 起 TLS 同样能分车道（`Nova.run(ssl_concurrent=...)`）。同一支 wrk、同一张证书、同一台机器、`GET /hit` 返回同样的 body，只有派发方式不同：

| 派发方式 | 适用 app | 100 并发 QPS | p99 |
| --- | --- | --- | --- |
| 串行（老行为，仍在） | 一切 | 8,767 | 264 us |
| `ssl_concurrent_python=True` | 普通路由 | **27,066** | 89 us |
| `ssl_concurrent=True` | 全 raw 路由 + 无中间件 / hook / 静态挂载 / 异常处理器 | 141,559 | 6.40 ms |

⚠️ **这两张表不能互相比较**：上面那张是 09-23 的探针（`deploy/bench-repro/run_repro_tls.sh`），下面这张是 09-24 的另一支（`scripts/bench_tls_lane.mojo`，wrk `-t4 -d10s`、keep-alive），harness app、路由形状与采集日的机器负载都不同 —— 所以同样的「1 worker TLS 100 并发串行」，一处是 3,011、另一处是 8,767。**只有同一张表内部的对照才有意义**：前者看 TLS 相对明文怎么垮，后者看同一支探针换派发方式值多少。

- **`ssl_concurrent=True`（raw lane）**：accept 与握手留在循环里，已建立的连接交给线程。
- **`ssl_concurrent_python=True`（python lane）**：accept 循环在派发前 `PyEval_SaveThread()` 放手 GIL，每个连接线程 `PyGILState_Ensure` 取用，于是普通路由也能离开那条串行循环。它治的是**形状**，不是绝对高度——串行那一行随并发**反向缩放**（100 → 400 并发时 -28%），python lane 基本持平（-9%）。代价两条，都由调用方承担且 Nova 无法代查：处理在真正进入 Python 的地方串行在 GIL 上；handler 是所有连接线程共用的同一个对象，按请求改写的状态需自己加锁。
- **多进程在 TLS 上同样成立**（2026-09-25 起 `--workers` 对每个 app 自动开 `SO_REUSEPORT`，HTTPS 路径一样生效）：4 workers 下 python lane 1.41×；raw lane 是 0.84×，那不是变慢——单进程时它已经吃满了核。

不想承担上述代价的，把 TLS 终止放在前面（nginx / Envoy / CDN）、Nova 跑明文，依然是推荐做法。版本归属、踩过的方法学限制与完整表格见 [docs/benchmarks.md](docs/benchmarks.md) 的「TLS（HTTPS）并发上限」与「4.1.0：普通路由也能离开串行循环」两节（多进程那一半在「4.1.2：多进程 × 并发派发」）。 ✅ [V2-18](docs/plans/roadmap-v2.md) —— **两半均已结算**（raw lane 3.3.0 / python lane 4.1.0 / 进程模型 4.1.2）；「干净的绝对 TLS 基线待重采」是**测量**待办，不再是实现缺口。
5. **回退旧错误形状只能给「一个」形状**：2.0 起（🟩 [V2-01](docs/plans/roadmap-v2.md)）框架自己的错误默认就是 RFC 9457 `application/problem+json`，`app.use_legacy_error_bodies()` 可以退回 `{"status": N, "detail": ...}`——但 1.x 从来没有单一形状（recovery 给 `{"error":...}`、路由不匹配给空 body、校验给 `{"detail":[...]}`），所以回退做到的只是「一个统一旧形状」，要某条路径逐字节复刻还得自己挂 `add_exception_handler`（见 [docs/exception-handling.md](docs/exception-handling.md)）。
6. **`Accept-Language` 的宽容回退不是 RFC 4647**：`nova.http.negotiation` 提供标准过滤原语（`best_language_match`），但 `nova.i18n` 中间件刻意保留了更宽的回退（`zh-CN` 能落到 `zh`），因为已有应用依赖它；严格过滤会让这类请求掉回默认 locale。偏离的具体口径（`*` 不当通配符、`q=0` 仍然接受、只截一次到主语言子标签）连同「两个函数**应当**不一致」的三组对照断言都钉在 `tests/test_i18n_fallback.mojo`，行为表见 [docs/i18n.md](docs/i18n.md) 的「回退策略」。 ⬜ [V2-05](docs/plans/roadmap-v2.md)——偏离是设计，不是待办。
7. **LLM Provider 之外的出站调用未统一到重试策略**：MCP 的 RPC 已于 09-20 接上 `Timeout` / `RetryPolicy` / `ClientConfig`（`McpClient(..., retry=...)`；RPC 是 POST，而 `RetryPolicy` 默认只重试幂等方法 —— 要重试得显式开 `retry_non_idempotent`），`use_pool=True` 的连接池原样保留。仍各走各的是 OTLP 导出与 MCP OAuth 的 token 请求：它们在 Python 侧用 `urllib` 发，不参与这套策略（理由见 🟩 [V2-21](docs/plans/roadmap-v2.md)）。
8. **上行停住之后是有答复的：`Content-Length` 承诺的 body 没发完，等待超过 30 s 得到 `408`**（这一条原先写的是「得不到明确答复」，09-28 注销）：等请求体是一段**独立**的等待（新的 `read_body_timeout_ms`，30 s，在 `app.mojo` 与 `graceful.mojo` 里显式写出），到期回 `408 Request Timeout` + `Connection: close`，而不再由空闲计时器把连接无声收走。改动之前的真实行为是：那段等待挂的是**空闲**计时器（nova 配 120 s），到期只发一个 FIN、不回状态码 —— 连接被占住，客户端连「为什么断」都拿不到一个数字。**判定刻意是窄的**：请求头本身没发完，或 keep-alive 上单纯闲着，依旧是静默关闭 —— 一个还没被提出的请求，不可能已经超时。（`Transfer-Encoding: chunked` 的上行不属于这一条：09-20 起上游 flare 按分块帧收尾，handler 拿到完整请求体。）实现不在本仓库（在 flare 的反应器里），nova 用依赖约束 `>=0.3.1,<0.4` 把它钉住，两面各有钉子：nova 侧 `tests/test_wire_protocol.mojo` 的 `case_a_stalled_body_is_answered_408` 与它的反面对照 `case_a_kept_promise_is_served_not_refused`，上游侧 `../flare/tests/test_body_timeout_408.mojo`（7 例）。同一份 nova 测试还钉着 TCP keep-alive、流水线字节对齐、chunked 请求与响应分帧。 ✅ [V2-09](docs/plans/roadmap-v2.md) 已结算 —— 原先「剩下的半条」也清掉了。
9. **限流：默认仍是全进程一个桶，per-client 要显式开**（原第 9 条「`rate` 不参与判定」，已随 ✅ [V2-06](docs/plans/roadmap-v2.md) 落地，这里留下的是行为表）：现在是真正的令牌桶 —— `rate` 是稳态放行速度（每秒补回的令牌），`burst` 是可背靠背花掉的令牌数；改之前只读 `burst`、窗口固定 1 秒，而 `rate` 存在配置里没人取。多 worker 时每进程一份配额（第 2 条）。按客户端分桶是**显式开关** `RateLimitMiddleware(per_client=True)`，key 是 `client_ip()` —— 反代后面要先 `set_trusted_proxies(...)`；桶放在固定 **1024** 槽的表里（无锁、不扩容，24 KiB 且安装时一次分配；旧值是 64 槽 —— 那时新来的客户端会挤掉已有桶，而**挤掉会重新装满桶**，双方都拿回满配额，per-client 限流实际失效；由 `tests/test_middlewares.mojo` 的 `test_ratelimit_per_client_table_outgrows_the_old_64` 钉住：200 个客户端要占 ≥150 个独立桶，64 槽下实测只有 80），同时活跃的不同客户端超过槽位仍会共享，因此按 API key / 租户的精确限流还是要放到 Redis 或自己写中间件。见 [docs/rate-limiting.md](docs/rate-limiting.md)。
10. **编译器坑（重要）**：随 Mojo 1.0.0 发布的编译器会把 `assert` / `debug_assert` 编译成空操作——`assert False` 通过并 exit 0。因此 Nova 全部测试用 `nova.testing.check`（失败打印 + `abort()`，exit 132）。**下游若用 `assert` 写测试，结果是假绿。**本仓库由 `pixi run gate-no-bare-assert` 钉住（`scripts/check_no_bare_assert.py`，CI 同名 step）；该脚本只认 `.mojo`、不依赖 Nova，下游照搬测试习惯时建议连它一起带走。
11. **两种「未命中」现在是两种响应**（原第 11 条「未知方法打已存在路径回 404」，已随 ✅ [V2-02](docs/plans/roadmap-v2.md) 落地，这里留下的是行为表）：过去 trie 命中失败时不区分二者，两类请求都掉进 `dispatch()` 里同一句 `not_found(...)`；现在按「这条**路径**注册过哪些方法」分开回答，`Allow` 是 405 的必带头部（RFC 9110 §15.5.6）——只说「不许」不说「哪些许」，客户端只能挨个动词试。

    | 请求 | 响应 | 判据 |
    | --- | --- | --- |
    | `GET /nope` | `404`，**不带** `Allow` | 路径本身没注册 |
    | `POST /orders`（这条路只有 `GET` / `PUT`） | `405` + `Allow: GET, PUT` | 路径在，动词不在 |
    | `PUT /any`（这条路注册了 `app.any`） | 正常命中 | `*` 覆盖一切动词，轮不到 405 |

    三条口径写在实现里：`Allow` 同时问 trie 与 raw 两条车道（`app.raw_get` 注册的路径也算存在）、每个动词只出现一次（两条车道都注册同一个 GET 不会列出两个）、顺序是**规范化**的（`GET, POST, DELETE`）而不是注册顺序 —— 同一张路由表必须给出逐字节相同的头部，否则把 `app.post` 挪到 `app.get` 上面就能改变线上响应。洋葱路径上，`Allow` 由管道收尾装上：中间件先看到请求（CORS 预检就靠这个），所以 405 也会被压缩 / 安全头那些部件处理到。断言见 `tests/test_router.mojo`（单元层）与 `tests/test_exception.mojo`（洋葱层，含「有中间件时仍是 405」）。
12. **四条安全默认值已翻转**（原第 12 条「默认不开」，已随 ✅ [V2-15](docs/plans/roadmap-v2.md) 落地，这里留下的是行为表与退出开关）：会话 cookie 的 `Secure`、`production()` 的 CSP、CSRF token 的常量时间比较、JWT 的 `nbf` 校验 —— 四条现在默认都开，各自的退出开关是 `SessionMiddleware(secure=False)`、`SecurityHeadersConfig.production(csp="")`、`CsrfConfig.constant_time = False`、`jwt_verify(secret, token, verify_nbf=False)`。代价是真实且值得写下来的：纯 HTTP 的开发环境收不到会话 cookie（`localhost` 上表现为登录不上）；`production()` 默认的 CSP 是 `default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'self'`，**内联脚本与 CDN 资源会被挡掉**（要放松就传自己的 `csp`）；`nbf` 生效后「明天才生效」的 token 今天不再被接受。CSRF 那一条改的只是比较的**耗时**，两种写法对每个输入给出同样的答案。
13. **多区间 `Range` 被忽略，回 200 全文**：`Range: bytes=0-9,20-29` 与非字节单位（`items=`）都不实现，客户端拿到完整正文而不是 `multipart/byteranges`。这是**有意如此** —— 只返回第一段等于骗客户端说支持了（见 [docs/static-files.md](docs/static-files.md) 的「字节范围」）。单区间的三种写法与越界时的 `416` 都是完整的。 ⬜ [V2-19](docs/plans/roadmap-v2.md)。
14. **门禁现在真的在跑，但执行点仍只有这一台机器**（2026-10-10 更新；原第 14 条「job 从未真正启动」已被自托管 runner 推翻）：
    2026-10-09 起装了自托管 runner `nova-ci-1`（`~/actions-runner-nova`，见 [docs/ci.md](docs/ci.md)），`ci.yml` 的 8 个 job
    每次 push 都真跑：run `37894874333`（dispatch）**8 个 job 全部 success**；同日夜间 `37918721211`（schedule）
    7 success / 1 skipped，其中 `downstream-verify` **首次无人值守执行即通过**（干净下游锁到 `nova-5.0.0-hb0f4dca`、
    smoke 输出 `nova smoke test: ok`）。`docs-pages.yml` 也已执行过一次（run `38011902684`：Build 那步绿，
    停在 Pages 未启用）。`runs-on` 里那个 `vars.CI_RUNNER` 表达式**已实跑验证** —— 设了它之后 job 确实落在 `nova-ci-1`。

    ⚠️ **但 runner 装在开发本机，严格说仍不算第二个执行点**：同一台机器上的绿灯证明不了换台机器也能过。
    真正「不在这台机器上」的那条路依然是修好账单、回到 hosted runner（账单修好前它一直被拒）。
    它能挡住的是「忘了跑」和「脏工作区」—— 每次都是全新 checkout，本地没提交的文件与改了一半的依赖进不去。

    🩸 **2026-11-03 补一次真事故**：`gate-no-bare-assert` 从 10-19 起在 CI 里红了整整两周没人发现
    （它 10-12 就挂上了），`docs-snippet-smoke` 则压根不在 CI 里。门禁都是对的，坏的是「红灯只出现在
    没人会打开的地方」。现在有 `pixi run gates` / `gates-full` 单一入口，`scripts/install_hooks.sh`
    装上的 pre-push 钩子会在推送那一刻挡住红灯（`--no-verify` 仍可绕过）。细节与仍未解决的
    单点问题见 [docs/ci.md](docs/ci.md) 第七节。

    ⭐ 真跑之后从「从未执行过的步骤」里揪出 **7 个 bug**（`setup-pixi@v0.8` 版本不存在、pixi 装到已存在的路径、
    `mojo build` 缺链接参数、`pixi.lock` 校验表达式抓空、下游 mojo 没上界、`sudo apt-get` 在自托管上要密码、
    `mkdocs build --site-url` 选项根本不存在），全部已修 —— 教训是：**没跑到过的步骤，正确性为零**。
    注册步骤与安全提醒（runner 能执行仓库内任意代码）见 [docs/ci.md](docs/ci.md)。

### 🚫 不适合的场景

- 需要 WSGI / ASGI 现成中间件生态——Nova 不兼容二者。
- 需要 Windows 原生部署。
- 团队只写 Python、且不接受 Mojo 工具链（pixi + prefix.dev 渠道）。

## 🗺️ 演进路线图 (Roadmap)

PLAN.md 中规划的 31/31 项能力已全部落地：

- [x] **V0.1**: 核心路由树、洋葱中间件、CORS 支持、SQLite 集成。
- [x] **V0.2**: Mojo 原生序列化/反序列化、ORM、DI、GraphQL、WebSocket 房间。
- [x] **V0.3**: 多 Worker 进程模型（`--workers N`）、SO_REUSEPORT 内核级分发。
- [x] **V1.0 方向**: OpenAPI 自动派生、安全套件（JWT/CSRF/安全头）、Validation、API Versioning。
- [x] **AI Agent 栈**: MCP Server/Client、A2A、LLM 多厂商 Provider、Agent 编排/HITL/SSE/多智能体。
- [x] **可观测性**: metrics / health / 结构化日志 / W3C 追踪 / **OTLP/HTTP 导出**。
- [x] **发布与治理**: Mojo 1.0 迁移、CI 门禁、公开性能基准、Prefix conda 分发（mojo-force 频道）、贡献者治理资产。

PLAN.md 收尾清单里的最后两项均已结算：WASM 技术验证（方向五）经评估关闭（Mojo 1.0.0 无 wasm32 target，官方路线图亦无 WASM 条目，详见 PLAN.md 该条）；迁移指南与版本化文档（方向六）已交付——`docs/migration-guide.md` 覆盖全版本表与变更段，`docs/version.md` 随每次发版滚动维护。Prefix conda 渠道的公开上传已启用（0.10.0 起）。`run_tests.sh` 端口就绪检查健壮性已完成——`check_port_free` 改为启动服务器前 fail-fast 探测（原实现启动后才检查，快速绑定时会误连自身实例报"端口被占"），就绪契约统一为 `wait_for_nova` 的 curl `/health` + `{"status":"ok"}` 精确匹配。

## 🤝 贡献与治理 (Contributing & Governance)

- 仓库：https://github.com/mojothon/nova（私有仓库，不对外公开；正式分发渠道为 Prefix conda channel `mojo-force`）。
- [贡献指南](CONTRIBUTING.md)：环境搭建、构建测试、编码规范、提交规范（Conventional Commits）、发布流程。
- [安全策略](SECURITY.md)：漏洞报告渠道（GitHub 私有漏洞报告 / 邮件）与协调披露流程。
- [行为准则](CODE_OF_CONDUCT.md)：贡献者公约 2.1。
- Bug 报告与功能请求请使用仓库内置 issue 模板。

---
*Built with 🔥 by a System Architect and a Mojo Enthusiast.*

