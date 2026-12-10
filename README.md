<div align="center">

<img src="docs/images/nova-logo.png" alt="Nova" width="420">

**面向 Mojo 的高性能 Web 框架，兼具 FastAPI 的开发体验与系统级语言的运行性能。**

*A high-performance web framework in Mojo — FastAPI-like ergonomics, systems-level speed, built-in MCP/A2A agent stack, and zero-cost Python interoperability.*

[![Stars](https://img.shields.io/github/stars/mojothon/nova?style=flat-square)](https://github.com/mojothon/nova/stargazers)
[![Version](https://img.shields.io/badge/Version-5.0.2-blue.svg?style=flat-square)](https://github.com/mojothon/nova/releases)
[![Release](https://img.shields.io/github/v/release/mojothon/nova?style=flat-square)](https://github.com/mojothon/nova/releases)
[![Mojo](https://img.shields.io/badge/Mojo-1.2.0-FF4B4B.svg?style=flat-square&logo=mojo)](https://www.modular.com/mojo)
[![Docs](https://img.shields.io/badge/docs-online-blue.svg?style=flat-square)](https://mojothon.github.io/nova/)
[![License](https://img.shields.io/badge/License-MIT-gray.svg?style=flat-square)](LICENSE)

</div>

---

## 目录

1. [简介](#1-简介)
2. [安装](#2-安装)
3. [第一个应用](#3-第一个应用)
4. [核心能力](#4-核心能力)
5. [文档导航](#5-文档导航)
6. [兼容性与迁移](#6-兼容性与迁移)
7. [测试与质量](#7-测试与质量)
8. [限制与适用边界](#8-限制与适用边界)
9. [参与贡献](#9-参与贡献)

---

## 1. 简介

Nova 是一个用 [Mojo](https://www.modular.com/mojo) 编写的 Web 框架。它把两件通常要取舍的事情放在一起：接近系统语言的运行性能，以及接近 FastAPI 的开发体验。

框架自带路由、中间件、数据访问、实时通信、可观测性与 AI Agent 栈。你可以只用其中的 HTTP 部分，也可以使用由 MCP、A2A、LLM Provider 与 Agent 编排组成的完整应用栈。

Nova 遵循 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)：1.0 之后，破坏性变更只在主版本引入，次版本与修订版本严格向后兼容。当前版本为 **5.0.2**，变更明细见 [CHANGELOG.md](CHANGELOG.md)。

---

## 2. 安装

Nova 通过 Prefix conda 频道 `mojo-force` 分发。需要 [pixi](https://pixi.sh) 与 Mojo 1.2.x。

```bash
# 添加频道（新版 pixi 已移除 `pixi add -c`）
pixi workspace channel add https://prefix.dev/mojo-force

# 安装 Nova，并把 Mojo 锁到 1.2+（预编译包由 1.2.0 生成）
pixi add nova "mojo>=1.2.0,<2"

# 确认工具链
pixi run mojo --version
```

> Mojo 编译器比 `nova.mojoc` 旧会直接拒绝加载。上界的 `mojo>=1.2.0,<2` 不要省略。

不想手动建工程？发布后可用 `pip install nova-starter-cli && nova-starter new myapp` 复制官方 starter（纯 Python CLI，内含模板副本）；未发布前直接从仓库复制 [templates/starter](templates/starter/README.md)。Agent SDK 另见 `pip install nova-agent`。

完整安装说明（含源码模式、多渠道矩阵与验证步骤）见 [安装与起步](docs/getting-started.md)。

---

## 3. 第一个应用

新建 `main.mojo`：

```mojo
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

运行并访问：

```bash
pixi run mojo run main.mojo
# http://127.0.0.1:8080/hello  →  Hello, Nova!
# http://127.0.0.1:8080/health →  {"status": "ok"}
```

以多进程启动：

```bash
pixi run mojo run main.mojo --workers 4
```

> 在自己的项目里不要写 `mojo run -I src main.mojo`：`src/` 只存在于 Nova 源码树中。

下一步：[从零开始构建第一个 Nova 应用](docs/tutorial.md)，或用 [带登录的书签应用](docs/tutorial-bookmarks.md) 走完整实战。

---

## 4. 核心能力

### HTTP 与路由

- 基于内存池的基数树路由，支持路径参数、路由组与版本化路由
- 洋葱模型中间件：RequestID、Recovery、Logger、CORS、RateLimit、Compression、ProblemDetails
- HTTP/1.1 / HTTP/2 / HTTP/3（QUIC）、TLS、SSE、NDJSON 与流式响应
- 多 Worker 进程模型：单进程、从属、`--workers N` 主从监督

### 数据与协议生态

- 同步 ORM（SQLite / PostgreSQL / MySQL）与异步 `AsyncEngine`，含连接池、关系与迁移
- ETag / 304 与响应缓存，支持 Redis 分布式后端
- WebSocket 房间、GraphQL over HTTP、OpenAPI 派生、依赖注入、事件总线
- JWT、bcrypt 风格哈希、CSRF、安全头与请求体校验

### AI Agent 栈

- MCP Server / Client（tools、resources、prompts）与 A2A 代理协议
- 多厂商 LLM Provider（OpenAI / Anthropic 及 OpenAI 兼容厂商），含 Fallback 与成本账本
- ReAct Agent 编排、HITL、SSE 与多智能体
- 开箱即用的原生工具集与三层权限模型

### 可观测性与运维

- metrics、health（liveness / readiness）、结构化日志与 W3C 追踪
- 零 SDK 的 OTLP/HTTP 导出
- `/__nova__/*` 自省端点、CLI 与热重载、生产工具箱

各能力的完整说明见 [文档导航](#5-文档导航)。

---

## 5. 文档导航

完整文档发布在 **https://mojothon.github.io/nova/**，也可从 [文档首页](docs/index.md) 在仓库内浏览。文档按使用场景组织：

| 场景 | 入口 |
| :--- | :--- |
| 安装、第一个应用、项目结构 | [安装与起步](docs/getting-started.md) · [5 分钟 starter 模板](templates/starter/README.md) · [教程](docs/tutorial.md) · [从 FastAPI 迁移](docs/from-fastapi.md) · [框架对比](docs/comparison.md) |
| 教程（独立 SEO 长文） | [第一个 Mojo API](docs/tutorial-first-api.md) · [FastAPI → Nova 迁移](docs/tutorial-fastapi-migration.md) · [MCP/A2A Agent 服务](docs/tutorial-agent-service.md) |
| 社区案例 | [Showcase](docs/showcase.md) · [投稿入口](https://github.com/mojothon/nova/issues/new?template=showcase.md) |
| 路由、请求、响应、中间件、校验 | [路由](docs/routing.md) · [请求](docs/requests.md) · [响应](docs/responses.md) · [中间件](docs/middleware.md) · [校验](docs/validation.md) |
| 数据访问与缓存 | [ORM](docs/orm.md) · [查询构建器](docs/orm-query.md) · [会话](docs/orm-session.md) · [缓存](docs/cache.md) · [Redis](docs/redis.md) |
| 实时通信 | [WebSocket](docs/websockets.md) · [SSE](docs/sse.md) · [Datastar](docs/datastar.md) |
| AI Agent | [AI 栈概览](docs/ai-stack.md) · [MCP](docs/mcp.md) · [A2A](docs/a2a.md) · [LLM Provider](docs/llm.md) |
| 部署与运维 | [生产部署](docs/deployment.md) · [故障排查](docs/troubleshooting.md) · [架构](docs/architecture.md) · [多 Worker](docs/worker.md) · [可观测性](docs/observability.md) · [安全](docs/security.md) · [生产工具箱](docs/production-toolkit.md) |
| 参考 | [异常处理](docs/exception-handling.md) · [OpenAPI](docs/openapi.md) · [测试](docs/testing.md) · [迁移指南](docs/migration-guide.md) · [版本记录](docs/version.md) |

---

## 6. 兼容性与迁移

Nova 自 0.4.0 起遵循语义化版本：

- **MAJOR**：不兼容的 API 变更，随发布提供迁移指南
- **MINOR**：向后兼容的新增功能
- **PATCH**：向后兼容的缺陷修复
- 公共 API 冻结范围以 `nova` 包顶层导出面为准

从 4.x 升级到 5.x 前，请阅读 [迁移指南](docs/migration-guide.md) 的 5.0.0 小节。该版本包含两处破坏性变更：`ResponseCache.get()` 改为 `lookup()`，导出类型 `CacheEntry` 删除。当前版本 5.0.2 无新增破坏性变更。

当前分发渠道为 Prefix conda channel `mojo-force`。

---

## 7. 测试与质量

- **全量测试**：`pixi run test`（或 `bash scripts/gates.sh --full`）；通过项数以当次 CI/Actions 结果为准
- **零警告门禁**：`bash scripts/zero_warning_gate.sh`，源码与测试全库 0 警告
- **本地门禁**：`pixi run gates`（快速档）；`bash scripts/gates.sh --full`（完整档，含全量测试）
- **CI**：构建、门禁聚合、全量测试与性能门禁

测试与质量保障的细节见 [测试](docs/testing.md)。

---

## 8. 限制与适用边界

Nova 明确标注已验证与未验证的边界：

- **平台**：当前支持 Linux x86-64 + Mojo 1.2.x；macOS 与 Windows 未验证
- **性能口径**：吞吐数据来自单机回环与 wrk，属于框架开销的下界，不代表生产吞吐；不同方法学的基线不可直接比较，详见 [性能基准](docs/benchmarks.md)
- **安全**：JWT、密码哈希与 CSRF 为自有实现，未经第三方安全审计；生产部署请按 [安全套件](docs/security.md) 配置
- **外部数据库**：PostgreSQL / MySQL 已通过 docker 冒烟与故障注入；生产部署前的验证范围见 [ORM](docs/orm.md)
- **协议互通**：HTTP/2 已与 curl、nghttp 等第三方客户端互通；HTTP/3 未与浏览器或其他 QUIC 栈做互通测试

Nova 不兼容 WSGI / ASGI 中间件生态，也不支持 Windows 原生部署。若团队只使用 Python 且不计划引入 Mojo 工具链，建议评估后再决定。

---

## 9. 参与贡献

- 仓库：https://github.com/mojothon/nova
- [贡献指南](CONTRIBUTING.md)：环境搭建、构建测试、编码与提交规范
- [安全策略](SECURITY.md)：漏洞报告与协调披露流程
- [行为准则](CODE_OF_CONDUCT.md)：贡献者公约 2.1
- Bug 报告与功能请求请使用仓库内置 issue 模板

---

*Nova 以 MIT 许可证发布。*
