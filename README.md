<div align="center">
  <h1>🚀 Nova Web Framework</h1>
  <p><b>A High-Performance, FastAPI-Inspired Web Framework for Mojo 🔥</b></p>
</div>

<p align="center">
  <a href="#"><img src="https://img.shields.io/badge/Mojo-1.0+-FF4B4B.svg?style=flat-square&logo=mojo" alt="Mojo Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Version-0.5.0-blue.svg?style=flat-square" alt="Nova Version"></a>
  <a href="#"><img src="https://img.shields.io/badge/Engine-Flare-blue.svg?style=flat-square" alt="Engine"></a>
  <a href="#"><img src="https://img.shields.io/badge/Performance-118k%2B%20QPS%20(4-Worker)-brightgreen.svg?style=flat-square" alt="Performance"></a>
  <a href="#"><img src="https://img.shields.io/badge/License-MIT-gray.svg?style=flat-square" alt="License"></a>
</p>

## 📖 简介 (Introduction)

**Nova** 是一个基于 [Mojo 🔥](https://www.modular.com/mojo) 语言构建的下一代高性能 Web 框架。它旨在打破传统 Web 开发中"开发效率"与"运行性能"的二元对立。

借助 Mojo 的系统级性能（零成本抽象、内存安全）与极佳的 Python 互操作性，Nova 提供了类似 **FastAPI** 的优雅开发者体验，同时在单核性能上实现了对传统 Python 框架的降维打击。

## 🧭 版本与兼容性承诺 (Versioning & Backward Compatibility)

自 **0.4.0** 起，Nova 正式启用 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)（SemVer）：

- **主版本号 (MAJOR)**：存在不兼容的 API 变更时递增；迁移指南将随发布说明提供。
- **次版本号 (MINOR)**：以向后兼容的方式新增功能时递增。
- **修订号 (PATCH)**：向后兼容的缺陷修复时递增。
- 版本号单一来源为根目录 `VERSION` 文件，`pixi.toml` 与文档同步维护。
- 在 `1.0.0` 之前（0.x 阶段），任何 0.x.y → 0.x.z 升级都视为可包含不兼容变更的版本，但在 **同一次版本号内**（例如 0.4.0 → 0.4.1）保证不引入破坏性变更。
- 变更明细始终记录于 [CHANGELOG.md](CHANGELOG.md)，遵循 Keep a Changelog 规范。
- 发布决策规则与端到端发布流程见 [docs/release.md](docs/release.md)；当前发布渠道为 Prefix conda channel（`mojo-force`），GitHub Releases 源码分发规划中。
- **0.5.0（2026-08-19）**：新增 OTLP/HTTP 导出、异步 ORM（`AsyncEngine`）、公开性能基准报告与贡献者治理资产；无已知破坏性变更。

## ✨ 核心特性 (Key Features)

- ⚡ **极致性能 (Blazing Fast)**: 基于 Flare 异步 I/O 引擎 + SO_REUSEPORT 内核级分发，单 Worker 实测 **31,000+ QPS**，4 Worker 扩展至 **117,000+ QPS**（近线性 3.8x），达成 100k+ 目标，逼近 Go/Rust 级别性能。
- 🌳 **高性能路由 (Radix Tree Routing)**: 底层采用 **Arena-based Segment Trie** (基于内存池的基数树)，完美支持动态路径参数（如 `/users/{id}`），实现 $O(K)$ 级极速路由匹配。
- 🧅 **洋葱模型中间件 (Onion Architecture)**: 强大的中间件管道，内置 `Recovery` (异常恢复)、`Logger`、`Timing`、`CORS` (跨域) 与 `Auth` (鉴权)，支持上下文状态传递。
- 🐍 **无缝 Python 生态 (Python Interop)**: 零成本调用 Python 标准库与第三方包。现已完美集成 `sqlite3`，轻松实现数据持久化。
- 🛠️ **企业级工程化 (Enterprise Ready)**: 原生支持 MVC 风格的路由组 (`RouterGroup`) 与控制器分离，代码结构清晰，易于扩展。

## 🏗️ 架构设计 (Architecture)

Nova 采用严格的四层架构设计，确保了底层的高性能与上层的易用性：

```mermaid
graph TD
    subgraph Layer 4: Application & Ergonomics
        C[Controllers / Handlers]
        DI[Context & State Management]
        PY[Python Interop: SQLite/JSON]
    end

    subgraph Layer 3: Service & Routing
        M1[Recovery Middleware] --> M2[CORS Middleware]
        M2 --> M3[Auth Middleware]
        M3 --> R[Arena-based Segment Trie Router]
    end

    subgraph Layer 2: Protocol
        P[Zero-copy HTTP Parser]
        REQ[NovaRequest] --- RES[Response]
    end

    subgraph Layer 1: Async I/O Runtime
        F[Flare Event Loop / Reactor]
    end

    Client((Client)) <-->|HTTP/1.1| F
    F <--> P
    P <--> M1
    R <--> C
    C <--> PY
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

> 扩展比 3.77x（4 进程近线性扩展），达成 100k+ QPS 目标。完整可复现的压测脚本见 `tests/bench.py`（raw-connect smoke 门禁）与 `.github/workflows/ci.yml`（wrk 扩展性门禁，min 60k）。详细的公开性能基准报告（环境、方法、分层负载、复现步骤、解读与限制）见 [docs/benchmarks.md](docs/benchmarks.md)。

### ⚔️ Nova vs FastAPI

| 维度 | Nova (Mojo) | FastAPI (Python) |
| :--- | :--- | :--- |
| **单核 QPS (极简 JSON)** | **~31,000** | ~4,000 - 7,000 |
| **多核 QPS (4 Worker)** | **~117,000+** | 受 GIL 限制，多进程需自行编排 |
| **底层运行时** | Flare (epoll/kqueue) | Uvicorn / asyncio |
| **路由算法** | Arena Segment Trie | 正则表达式匹配 |
| **类型系统** | 严格编译期检查 | 运行时 Pydantic 校验 |
| **数据库集成** | 零成本 Python Interop | 原生 Python ORM |

## 🚀 快速开始 (Quick Start)

### 1. 目录结构

```text
nova_project/
├── src/
│   ├── app/
│   │   ├── controllers/    # 业务逻辑 (如 user.mojo)
│   │   ├── middlewares/    # 自定义中间件
│   │   ├── routers/        # 路由注册 (如 api.mojo)
│   │   └── database.mojo   # 数据库初始化
│   ├── nova/               # 框架核心源码
│   └── main.mojo           # 应用入口
```

### 2. 编写你的第一个 API

```mojo
# src/app/controllers/user.mojo
from nova.core.request import NovaRequest
from nova.http.responses import json
from python import Python

def get_user_by_id(req: NovaRequest) raises -> Response:
    # 1. 获取动态路由参数
    var uid = req.param("id")
    
    # 2. 无缝调用 Python sqlite3
    var sqlite3 = Python.import_module("sqlite3")
    var conn = sqlite3.connect("nova.db")
    var cursor = conn.cursor()
    
    cursor.execute("SELECT id, name FROM users WHERE id = ?", (uid,))
    var row = cursor.fetchone()
    
    if Python.is_type(row, Python.none()):
        return json('{"error": "Not found"}', 404)
        
    # 3. 返回 JSON 响应
    return json('{"id": ' + String(row[0]) + ', "name": "' + String(row[1]) + '"}')
```

### 3. 启动服务器

```bash
mojo src/main.mojo
```
```text
[NovaMain] INFO: Initializing database...
[NovaMain] INFO: Starting Nova server on http://127.0.0.1:8080
```

## 🗺️ 演进路线图 (Roadmap)

PLAN.md 中规划的 31/31 项能力已全部落地：

- [x] **V0.1**: 核心路由树、洋葱中间件、CORS 支持、SQLite 集成。
- [x] **V0.2**: Mojo 原生序列化/反序列化、ORM、DI、GraphQL、WebSocket 房间。
- [x] **V0.3**: 多 Worker 进程模型（`--workers N`）、SO_REUSEPORT 内核级分发。
- [x] **V1.0 方向**: OpenAPI 自动派生、安全套件（JWT/CSRF/安全头）、Validation、API Versioning。
- [x] **AI Agent 栈**: MCP Server/Client、A2A、LLM 多厂商 Provider、Agent 编排/HITL/SSE/多智能体。
- [x] **可观测性**: metrics / health（liveness+readiness）/ 结构化日志轮转 / W3C 分布式追踪。

下一步升华方向（详见 [PLAN.md](PLAN.md) 与研究报告）：CI 门禁落地、Mojo 1.0 迁移、OpenTelemetry 导出、公开性能基准、包发布与贡献者治理。

## 🤝 贡献与治理 (Contributing & Governance)

- [贡献指南](CONTRIBUTING.md)：环境搭建、构建测试、编码规范、提交规范（Conventional Commits）、发布流程。
- [安全策略](SECURITY.md)：漏洞报告渠道（GitHub 私有漏洞报告 / 邮件）与协调披露流程。
- [行为准则](CODE_OF_CONDUCT.md)：贡献者公约 2.1。
- Bug 报告与功能请求请使用仓库内置 issue 模板。

---
*Built with 🔥 by a System Architect and a Mojo Enthusiast.*