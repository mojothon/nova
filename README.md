<div align="center">
  <h1>🚀 Nova Web Framework</h1>
  <p><b>A High-Performance, FastAPI-Inspired Web Framework for Mojo 🔥</b></p>
</div>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/Mojo-1.0.0%20final-FF4B4B.svg?style=flat-square&logo=mojo" alt="Mojo Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Version-1.0.0-blue.svg?style=flat-square" alt="Nova Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Engine-Flare-blue.svg?style=flat-square" alt="Engine"></a>
  <a href="#"><img src="https://img.shields.io/badge/Performance-118k%2B%20QPS%20(4-Worker)-brightgreen.svg?style=flat-square" alt="Performance"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-gray.svg?style=flat-square" alt="License"></a>
</p>

## 📖 简介 (Introduction)

**Nova** 是一个基于 [Mojo 🔥](https://www.modular.com/mojo) 语言构建的下一代高性能 Web 框架，已完整运行于 **Mojo 1.0.0 final**（编译 0 error、全库 0 弃用警告）。它旨在打破传统 Web 开发中"开发效率"与"运行性能"的二元对立。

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
- 发布决策规则与端到端发布流程见 [docs/release.md](docs/release.md)。当前分发渠道：**Prefix conda channel（`mojo-force`）**——`pixi add nova -c https://prefix.dev/mojo-force` 安装，自 0.5.0 起持续分发（0.12.0 起含任务执行历史 / i18n 管线 / trace 采样 / 迁移工具增强四项内核能力；0.11.1 起含服务端会话 + H3 GIL 修复；MCP/A2A 全栈随 0.10.0 build 4 补传）。源码仓库 `mojothon/nova` 保持私有，不提供 GitHub Releases 源码分发。
- **0.5.0（2026-08-19）**：零 SDK 的 OTLP/HTTP 导出、异步 ORM（`AsyncEngine`，asyncpg）、公开性能基准报告与贡献者治理资产（CONTRIBUTING / SECURITY / CODE_OF_CONDUCT / issue&PR 模板）；无已知破坏性变更。

## ✨ 核心特性 (Key Features)

- ⚡ **极致性能 (Blazing Fast)**: 基于 Flare 异步 I/O 引擎 + SO_REUSEPORT 内核级分发，单 Worker 实测 **31,000+ QPS**，4 Worker 扩展至 **117,000+ QPS**（近线性 3.77x），达成 100k+ 目标，逼近 Go/Rust 级别性能。
- 🧵 **多 Worker 进程模型 (3 Modes)**: `nova worker.mojo` 提供单进程（默认）、`--worker` 从属、`--workers N` 主从监督三种运行时模式；master 每 500ms 监控、崩溃自动重启，优雅停机（SIGTERM → 10s → SIGKILL）。
- 🌳 **高性能路由 (Radix Tree Routing)**: 底层采用 **Arena-based Segment Trie**（基于内存池的基数树），支持动态路径参数、路由组（`RouterGroup`）、版本化路由（`VersionedGroup`），$O(K)$ 级极速匹配。
- 🧅 **洋葱模型中间件 (Onion Architecture)**: 内置 `RequestID`、`Recovery`（异常恢复）、`Logger`、`CORS`、`RateLimit`、`Compression`、`ProblemDetails`（RFC 9457 错误体）中间件，支持上下文状态传递与自定义中间件。
- 🌐 **HTTP/1.1 + HTTP/2 + HTTP/3 + TLS + 流式 (Protocol)**: 基于 Flare sans-I/O 的 HTTP/2（ALPN h2）与 HTTP/3（QUIC, `run(http3=True)`,后台线程共享同一 app handler）,TLS 阻塞握手、HTTP/1.1 keep-alive、SSE / NDJSON / 流式响应与后台任务。
- 🗄️ **ORM 全家桶 (Data Layer)**: 同步 ORM 支持 SQLite / PostgreSQL / MySQL，含连接池、关系、Migration v2；**异步 ORM**（`AsyncEngine` 统一 API + 三后端：PostgreSQL=asyncpg 事件循环池、SQLite/MySQL=后台线程池）解除高并发下同步 ORM 阻塞事件循环的问题。另有 `ETag/304` 与 `ResponseCache` 缓存层，支持 **Redis 分布式后端**（`CacheMiddleware.redis()`，跨 worker/跨进程共享缓存）。
- 📈 **可观测性 (Observability)**: metrics / health（liveness + readiness）/ 结构化日志轮转 / W3C 分布式追踪，以及 **零 SDK 的 OTLP/HTTP 导出**（对接 OpenTelemetry Collector / Grafana Tempo / Jaeger）。
- 🛡️ **安全套件 (Security)**: JWT、bcrypt 风格哈希、CSRF、Security Headers、请求校验（Schema → 422）、API 版本化。
- 🤖 **AI Agent 栈 (AI Stack)**: MCP Server/Client（tools / resources / prompts 全量）、A2A（Agent Card / Task / 持久化）、LLM 多厂商 Provider（OpenAI / Anthropic 零 SDK 原生客户端 + Fallback + CostLedger）、ReAct Agent 编排 / HITL / SSE / 多智能体（`MultiAgentOrchestrator`）。
- 🧰 **开箱即用的 Agent 工具 (Agent Toolset)**: 内置原生工具集（`Tool` trait 编译期静态分发：read_file / write_file / glob / grep / bash / web_fetch）让 agent 开箱即用；三层权限模型（read-only / workspace-write / full）+ 工具黑名单 + pre/post hooks 保障生产安全；SQLite 会话持久化 + token 预算压缩（FireClaw `/compact` 同思路本地实现）；Python SDK（`src/nova_sdk`，零依赖 HTTP 客户端）。
- 🕸️ **实时与扩展 (Realtime & Extensions)**: WebSocket 房间（单/多核）、纯 Mojo 递归下降 GraphQL 引擎、DI 容器、事件总线、后台任务、OpenAPI 派生。
- 🧩 **SSE 超媒体 (Datastar)**: `nova.datastar` 直接生成 Datastar 1.0 协议的 `datastar-patch-elements` / `datastar-patch-signals` 事件（复用 SSE 续传与 `SseChannel`），一行代码把服务端渲染片段/信号推送进页面。
- 🥇 **Redis 任务队列 (Task Queue)**: 纯 Mojo RESP 客户端（libc socket FFI，零 Python 热路径）+ `TaskBroker`/`QueueWorker`，LPUSH/BRPOP 实现跨进程/多 worker 分布式队列，失败自动重试、超限进死信队列（DLQ），含 pending/dlq_size/peek_dlq/flush 运维 API。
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
├── middlewares/   RequestID / Recovery / Logger / CORS / RateLimit / Compression / ProblemDetails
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

需要 [Mojo 1.0.0 final](https://www.modular.com/mojo) 与 [pixi](https://pixi.sh)：

```bash
# 从 Prefix mojo-force 频道安装 nova（自动拉取 mojo / max / flare / json 等依赖）
pixi add nova -c https://prefix.dev/mojo-force

# 验证安装
pixi run mojo run -e "from nova import Nova; print('Nova OK')"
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
pixi run mojo run -I src main.mojo
```

```text
[NovaMain] INFO: Starting Nova server on http://127.0.0.1:8080
```

访问 `http://localhost:8080/hello` 即可看到响应。更完整的入门教程见 [docs/getting-started.md](docs/getting-started.md) 与 [docs/tutorial.md](docs/tutorial.md)。

### 4. 多 Worker 扩展

```bash
pixi run mojo run -I src main.mojo --workers 4   # master 监督 4 个 worker（SO_REUSEPORT 内核分发）
```

运行时模式、监控与优雅停机细节见 [docs/worker.md](docs/worker.md)。

## 🧪 测试与质量保障 (Testing & Quality)

- **全量测试**：`pixi run test` 整跑通过 —— **109 passed / 0 failed / 0 skipped**（2026-09-17），覆盖 HTTPS/TLS、HTTP/2、HTTP/3、AsyncORM、grpc e2e、卸载车道、传输层客户端、凭据脱敏、JSON 转义、RFC 9457 错误体等；`tests/` 下 112 个 Mojo 测试文件。
- **零弃用警告门禁**：`scripts/zero_warning_gate.sh` 已挂接 CI，覆盖 `mojo build` 入口闭包 + `mojo precompile` 全包（flare/json 走独立发布的 pixi 依赖）；当前 src + tests 全库 0 警告。
- **CI**：`.github/workflows/ci.yml` 含构建、零警告门禁、全量测试与双层性能门禁（smoke min 8k + wrk 扩展性 min 60k）。
- **转义与 JSON 生成类模块**必须经 `from json import loads` 真实解析断言（禁止纯子串匹配），否则发现不了根未闭合/错层/转义缺失；详见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## ⚠️ 诚实的局限性 (Honest Limitations)

前面的章节讲的是 Nova **能**做什么。这一节讲它**不能**做什么、什么**没被验证过**，以及我们是怎么知道的。对已经发布 1.0.0 的项目，这比再多一个特性更能说明可信度——**发现本节与实现不符，请直接报 issue**。

### ✅ 已验证（命令可复现）

| 项目 | 状态 | 怎么复现 |
| --- | --- | --- |
| 全量测试 | 117 passed / 0 failed / 0 skipped | `pixi run test` |
| 零弃用警告 | src + tests 全库 0 警告 | `bash scripts/zero_warning_gate.sh` |
| 单 worker 吞吐 | 31k+ QPS（wrk, loopback, keep-alive） | 见 [docs/benchmarks.md](docs/benchmarks.md) |
| 4 worker 吞吐 | 117k+ QPS（SO_REUSEPORT 分发） | 同上 |
| 慢端点隔离 | 快路径 p99 360.51 ms → 5.50 ms | 同上（卸载车道） |
| 平台 | Linux x86-64（Ubuntu）+ Mojo 1.0.0 final | — |

### ❌ 未验证（请勿当作已支持）

- **只有 Linux**。macOS / Windows 从未编译或运行过；`--workers` 依赖读取 `/proc/self/cmdline`，Windows 上必然不可用。
- **性能数字只来自单机 wrk**：回环网络 + keep-alive + 极小 JSON，无 TLS、无数据库、无跨机。117k 是上界，不是生产吞吐——真实业务请把这些数字当成"框架开销的下界"。
- **没有第三方安全审计**。JWT / 密码哈希 / CSRF 是自有实现，未经密码学审计；默认配置不等于合规结论。
- **PostgreSQL / MySQL 只跑过 docker 冒烟**（`deploy/` 下的 compose + `db_smoke.sh`），没有长时间、高并发或故障注入测试；生产默认仍是 SQLite。
- **LLM Provider 只对接过 OpenAI / Anthropic**（公开 API + 本地 mock）。Gemini / Vertex / Ollama 未接入。
- **HTTP/3 用 flare 原生客户端验证**，未与浏览器或第三方 QUIC 栈做互通测试。
- **HTTP/2 的互通只跑过 Python `h2` 包**：`tests/test_h2.py` 在同一 TLS 端口上做 ALPN `h2` 端到端（25 项断言），没有与浏览器、nginx / Envoy 等第三方栈做过互通测试——与 HTTP/3 是同一类缺口。

### 🚧 已知缺口（按影响排序）

每条末尾的编号指向 [2.0 待办清单](docs/plans/roadmap-v2.md)——那里把这堆「半截状态」分成：🟥 必须等 MAJOR / 🟧 2.0 候选 / ⬜ 有意保留的设计 / 🟦 待判定 / 🟩 其实 1.x 就能做。不确定性在清单里结算，不在这里。


清单是活的：新发现的半截状态先进这里，能不能在 1.x 修由那份清单判定。

1. **请求路径上的 Python 是「按需」而不是「必然」**：`NovaRequest` 构造时那两次 `Python.dict()` 已经去掉（`req.di` / `req.di_overrides` 延迟物化，真的装了 DI 才建），中间件读配置的那一半也改成配置随 handler 携带（`nova.middlewares.configs`，实测两条中间件链 `14.5k → 41k` QPS）。现在**是否碰 Python 取决于用了哪些能力**：DI / session / i18n / Jinja2 模板 / ORM / metrics 埋点，挂上任何一个就回到受 GIL 约束的那一侧（DI 本就是给 sqlite3 连接这类 Python 对象住的，i18n 目录仍是进程级 `sys` 状态）。所以「默认路径仍受 GIL 约束」这句话只对挂了这些能力的应用成立；要拿满性能仍走 raw 路由（见 [docs/slow-endpoints.md](docs/slow-endpoints.md)）——它是唯一「Nova 能证明纯 Mojo」的通道，因此既能跑在卸载 worker 上，也能让 HTTP/3 反应器跳过 `PyGILState_Ensure`（见 [docs/http3.md](docs/http3.md)）。 🟧 [V2-10](docs/plans/roadmap-v2.md)。
2. **多 worker 不共享内存状态**：SO_REUSEPORT 只是内核分发。会话 / 响应缓存要跨 worker 一致必须挂 Redis 后端（已支持）；限流计数**不是**跨进程的——每 worker 一个计数单元（见第 10 条）；**WS 房间、SSE 重放缓冲、进程内事件总线、指标计数器仍是每进程一份**，清单与三条出路见 [docs/worker.md](docs/worker.md) 的「跨进程状态边界」。
3. **任务队列没有 ack：worker 中途死掉，任务就永久消失**：`TaskBroker.consume` 是 `BRPOP`（`src/nova/tasks/broker.mojo`）—— 消息弹出即离开队列，没有处理列表、没有可见性超时、也没有回收路径，handler 还没跑完 `pending()` 已经是 0。于是 worker 崩溃 / 被 SIGKILL / handler 抛错时这条任务**永久消失**：队列、DLQ 和之后的每次 `consume` 都坚持它从不存在（`max_attempts` 也就无从谈起 —— 重试的前提是消息还在）。对照断言在 `tests/test_known_gaps.mojo`。 🟧 [V2-17](docs/plans/roadmap-v2.md)。
4. **TLS 服务器是单线程串行 accept**：`serve_tls`（`src/nova/http/tls_server.mojo`）是一个 `while True` —— accept → 等首字节 → 握手 → 处理 → 下一个，**一个连接在被处理的期间，其他连接不会被 accept**。已经装了握手前的 `poll` 等待（完成 TCP 握手后一个字节都不发的客户端不再拖住整条循环，实测 9.8s → 4.7s），但并发 accept 没做：Python interop 从 Mojo pthread 调用在 Python 3.14 下会崩，而 handler 仍可能碰 Python。所以 31k / 117k 那两个数字**只覆盖明文** —— TLS 下的并发能力远低于此，且从未测量。 🟧 [V2-18](docs/plans/roadmap-v2.md)。
5. **错误响应默认形状仍是旧格式**：1.0 之后行为不可在 MINOR 里改，所以 RFC 9457 `application/problem+json` 是**可选**的——挂 `ProblemDetailsMiddleware` 才统一（见 [docs/exception-handling.md](docs/exception-handling.md)）；不挂就是各处手写的 JSON 错误体。 🟥 [V2-01](docs/plans/roadmap-v2.md)——这条是整个清单的起因。
6. **`Accept-Language` 的宽容回退不是 RFC 4647**：`nova.http.negotiation` 提供标准过滤原语（`best_language_match`），但 `nova.i18n` 中间件刻意保留了更宽的回退（`zh-CN` 能落到 `zh`），因为已有应用依赖它；严格过滤会让这类请求掉回默认 locale。偏离的具体口径（`*` 不当通配符、`q=0` 仍然接受、只截一次到主语言子标签）连同「两个函数**应当**不一致」的三组对照断言都钉在 `tests/test_i18n_fallback.mojo`，行为表见 [docs/i18n.md](docs/i18n.md) 的「回退策略」。 ⬜ [V2-05](docs/plans/roadmap-v2.md)——偏离是设计，不是待办。
7. **LLM Provider 之外的出站调用未统一到重试策略**：`nova.http` 已有统一抽象（`Timeout` / `RetryPolicy` / `ClientConfig` / `request()` / `ApiKeyAuth`），LLM 与 A2A 两侧已接管；MCP 等其余调用点仍是各自 `HttpClient`。
8. **HTTP/2 的两条入口只通了一条半**：TLS 端口用 ALPN 协商 `h2`（`src/nova/http/tls_server.mojo`，握手后按协商结果派发到 `flare.http2.Http2Connection`）；明文端口支持 **h2c prior knowledge**（客户端直接发 24 字节 preface，实测 `GET /` 返回 200）；但 **`Upgrade: h2c` 升级握手不被接受**——服务端按 HTTP/1.1 直接回 `200` 而不是 `101`，只会升级握手的客户端（例如不加 `--http2-prior-knowledge` 的 curl）仍停在 HTTP/1.1（flare 侧 `flare.http.alpn_dispatch.dispatch_h2c_upgrade` 已存在，服务端循环没接）。所以 UDP 443 被屏蔽时的回落链是：H3 →（TLS）ALPN h2 →（明文）h2c prior knowledge → HTTP/1.1；多路复用在这一链上不会丢，除非最后一跳是「TLS 在别处终止 + 客户端只做升级握手」。协议矩阵见 [docs/http3.md](docs/http3.md) 的「协议矩阵与回落」。 🟩 [V2-09](docs/plans/roadmap-v2.md)——补这条入口是加法。
9. **明文请求体只认 `Content-Length`（socket 层事实，进程内测试看不到）**：客户端以 `Transfer-Encoding: chunked` 上传时，handler 拿到的是**空体**，剩下的分帧字节被当成下一个请求解析，紧跟着一个 `400` 并关闭连接；反过来，`Content-Length` 承诺的上行没发完时，服务端既不报错也不回 `4xx`，而是一直等到空闲计时器把连接收掉——连接是被占住，不是被拒绝。两条都由 `tests/test_wire_protocol.mojo` 钉住（TCP keep-alive、流水线字节对齐、chunked 响应分帧也在这份里），将来要支持 chunked 上行，得先把那份断言改掉。 🟩 [V2-09](docs/plans/roadmap-v2.md)。
10. **WSGI / ASGI 网关今天挂不上路由**：`nova.gateway.WSGIApp` / `ASGIApp` 已经实现并有适配器级单测，但两件事挡着——`Nova` 没有任意方法的路由注册入口（模块 docstring 里那个 `app.any` 并不存在），且 `handle()` 要求取得 request 的所有权，而路由 handler 拿到的是借用引用（`gw.handle(req^)` 报 `cannot transfer out of immutable reference`）。所以今天只有自己持有 request 的代码能调用它（`tests/test_gateway_wsgi_asgi.mojo` 就是这种用法）。补上「任意方法注册」或「handle 接受借用引用」任一即可用，缺的两块清单在 [docs/gateway.md](docs/gateway.md)。 🟩 [V2-08](docs/plans/roadmap-v2.md)——缺的是加法，不是许可。
11. **响应缓存的内存后端不过期、也不淘汰**：`CacheEntry` 有 `expired()` 但请求路径没调用它，`max_entries` 也只存不用。也就是说 `--workers 1` 下配的 `ttl_seconds` 只反映到 `Cache-Control: max-age`（客户端行为），服务端那份条目会一直留到 `invalidate_*` / `clear()`。Redis 后端不同——`set()` 走带 EX 的 SET。细节见 [docs/cache.md](docs/cache.md) 的「边界」。 🟩 [V2-07](docs/plans/roadmap-v2.md)——文档承诺了而实现没做到，属缺陷修复。
12. **挂载的静态目录上 `If-Modified-Since` 拿不到**：`StaticFiles.serve` 的形参里就有日期轴，直接调用、传一个未来的 `If-Modified-Since` 时回 `304`；同一个请求走 `app.mount_static` 却回 `200`。原因不在路由 —— 洋葱核心（`src/nova/core/middleware.mojo`）确实把 `req.header("If-Modified-Since")` 传了下去，只是这个头不在 `src/nova/core/request.mojo` 的抓取清单里（清单里有 `If-None-Match` 与 `Range`，注释写的正是「静态挂载处在洋葱核心时读回」，唯独漏了这一个）。后果是挂载目录下的条件请求只有 ETag 那条轴生效，日期轴形同虚设，每次都回全量正文。修法是一行 `_grab_header`。 🟩 [V2-16](docs/plans/roadmap-v2.md)。
13. **限流是全进程一个桶，`rate` 不参与判定**：请求路径只读 `burst`（每窗口上限），窗口固定 1 秒；`rate` 存在 `RateLimitConfig` 里但没人读——调它不改变行为。也没有 per-client 分桶（`key_extractor` 只出现在 docstring 里）。多 worker 时每进程一份配额。见 [docs/rate-limiting.md](docs/rate-limiting.md)。 🟦 [V2-06](docs/plans/roadmap-v2.md)——待判定。
14. **编译器坑（重要）**：随 Mojo 1.0.0 发布的编译器会把 `assert` / `debug_assert` 编译成空操作——`assert False` 通过并 exit 0。因此 Nova 全部测试用 `nova.testing.check`（失败打印 + `abort()`，exit 132）。**下游若用 `assert` 写测试，结果是假绿。**
15. **未知方法打已存在路径回 404 而不是 405**：路由 trie 命中失败时不区分「路径不存在」与「方法不允许」，两者都落到 `dispatch()` 里那句 `not_found(...)`（`src/nova/routing/router.mojo`）；RFC 9110 要求后者回 `405` 并带 `Allow`。**这条此前连断言都没有**——既没进已知缺口清单，也没钉在测试里，是那份 2.0 清单里唯一「连现状都没钉住」的条目。 🟧 [V2-02](docs/plans/roadmap-v2.md)。
16. **四条安全默认值默认不开**：会话 cookie 的 `Secure`、`Content-Security-Policy`、CSRF token 的常量时间比较、JWT 的 `nbf` 校验 —— **四条都能开，只是默认不开**：`SessionMiddleware(secure=True)`、`SecurityHeadersConfig.production(csp="default-src 'self'")`、`CsrfConfig.constant_time = True`、`jwt_verify(secret, token, verify_nbf=True)`。默认不开不是漏做：`secure=True` 会让纯 HTTP 的开发环境收不到会话 cookie（`localhost` 上表现为登录不上），CSP 会弄坏已经能跑的页面（内联脚本、CDN），另两条改的是「哪些 token 算有效」。四条都是默认值翻转，属冻结的行为面，因此攒到一起在 MAJOR 做，当前只提供开关。 🟧 [V2-15](docs/plans/roadmap-v2.md)。
17. **池化会话的事务里，CRUD 各借各的连接**：`PooledSession.begin()` 现在持有它借到的连接直到 `commit()` / `rollback()`（09-18 修的那一组），但事务期间的 CRUD 仍然各自 `acquire()` 一个连接 —— 所以跨多条语句的原子性**只覆盖 `begin()` 持有的那一条**：事务开始后写进去的东西，可能已经在别的连接上提交了。整块写入要落在一个连接上时用 `Session` + `Engine`。 🟩 [V2-20](docs/plans/roadmap-v2.md)。
18. **多区间 `Range` 被忽略，回 200 全文**：`Range: bytes=0-9,20-29` 与非字节单位（`items=`）都不实现，客户端拿到完整正文而不是 `multipart/byteranges`。这是**有意如此** —— 只返回第一段等于骗客户端说支持了（见 [docs/static-files.md](docs/static-files.md) 的「字节范围」）。单区间的三种写法与越界时的 `416` 都是完整的。 ⬜ [V2-19](docs/plans/roadmap-v2.md)。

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

剩余低优先项（详见 [PLAN.md](PLAN.md) 收尾清单）：WASM 技术验证（方向五）、迁移指南与版本化文档（方向六）。Prefix conda 渠道的公开上传已启用（0.10.0 起）。`run_tests.sh` 端口就绪检查健壮性已完成——`check_port_free` 改为启动服务器前 fail-fast 探测（原实现启动后才检查，快速绑定时会误连自身实例报"端口被占"），就绪契约统一为 `wait_for_nova` 的 curl `/health` + `{"status":"ok"}` 精确匹配。

## 🤝 贡献与治理 (Contributing & Governance)

- 仓库：https://github.com/mojothon/nova（私有仓库，不对外公开；正式分发渠道为 Prefix conda channel `mojo-force`）。
- [贡献指南](CONTRIBUTING.md)：环境搭建、构建测试、编码规范、提交规范（Conventional Commits）、发布流程。
- [安全策略](SECURITY.md)：漏洞报告渠道（GitHub 私有漏洞报告 / 邮件）与协调披露流程。
- [行为准则](CODE_OF_CONDUCT.md)：贡献者公约 2.1。
- Bug 报告与功能请求请使用仓库内置 issue 模板。

---
*Built with 🔥 by a System Architect and a Mojo Enthusiast.*
