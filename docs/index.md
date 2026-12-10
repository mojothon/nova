# Nova Web Framework

基于 [Mojo](https://www.modular.com/mojo) 语言的下一代高性能 Web 框架（完整运行于 **Mojo 1.2.0**）。融合 FastAPI 的开发体验与系统级语言性能。

## 为什么选择 Nova

Nova 把 FastAPI 式的开发体验与系统级语言的运行性能放在一起：普通 Mojo 函数就是处理器，没有装饰器或基类约束；底层是 Flare 异步 I/O 引擎与 Arena Segment Trie 路由。同时提供 Python 生态零成本互操作。

## 性能概览

在统一硬件上以 `wrk`（keep-alive、回环、带完整中间件链）压测，单 Worker 实测 **31,182 QPS**，4 Worker **117,614 QPS**（SO_REUSEPORT 内核分发，扩展比 3.77x）。

> 以上是「明文 + 完整中间件链」的基线；另有一套裸热路径基线，方法学不同、不可直接比较。TLS 路径的并发上限单独列于[性能基准](benchmarks.md)。所有数字均为 first-party 自测，口径与复现步骤见[性能基准](benchmarks.md)。

## 从这里开始

| 你的目标 | 入口 |
| :--- | :--- |
| 安装并运行第一个应用 | [安装与起步](getting-started.md) |
| 5 分钟内复制一个可运行的 JSON API | [starter 模板](https://github.com/mojothon/nova/blob/main/templates/starter/README.md) |
| 理解 Nova 的组成与请求流程 | [核心概念](concepts.md) |
| 按章节构建完整应用 | [教程](tutorial.md) |
| 面向搜索的教程型长文 | [第一个 Mojo API](tutorial-first-api.md) · [FastAPI 迁移对照](tutorial-fastapi-migration.md) · [MCP/A2A Agent 服务](tutorial-agent-service.md) |
| 看真实团队如何用 Nova | [社区案例](showcase.md) |
| 从外部 HTTP 客户端调用 API | [调用外部 HTTP 服务](http-client.md) |

## 核心特性

- **极致性能**：单 Worker 31k+ QPS，4 Worker 117k+ QPS（SO_REUSEPORT 内核分发）
- **多 Worker 进程模型**：单进程 / `--worker` 从属 / `--workers N` 主从监督三模式
- **基数树路由**：Arena-based Segment Trie，O(K) 匹配复杂度，支持动态参数与版本化
- **洋葱模型中间件**：内置 RequestID / Recovery / Logger / CORS / RateLimit / Compression
- **HTTP/2 + TLS + 流式**：SSE / NDJSON / StreamingResponse / 后台任务
- **多后端 ORM**：SQLite / PostgreSQL / MySQL，链式查询 + Session 事务 + 异步 AsyncEngine（PostgreSQL=asyncpg 事件循环池；SQLite/MySQL=线程池后端）
- **可观测性**：metrics / health（liveness+readiness）/ NDJSON 结构化日志 / W3C trace / OTLP 导出（零 SDK）
- **安全套件**：JWT / bcrypt 风格哈希 / CSRF / 安全头 / 请求校验 / API 版本化
- **AI Agent 栈**：MCP Server/Client、A2A、LLM 多厂商 Provider、Agent 编排 / HITL / SSE / 多智能体
- **扩展能力**：GraphQL、WebSocket 房间、DI 容器、事件总线、OpenAPI 自动派生 + 显式开启的 `/docs` Swagger UI
- **进程内 TestClient**：无 TCP 开销的集成测试

## 架构概览

```
Layer 4: Handlers / DI / Lifecycle / AI 栈 / Python Interop
Layer 3: Middleware Pipeline → Arena Segment Trie Router
Layer 2: Zero-copy HTTP Parser (HTTP/1.1 + H2) → NovaRequest / Response
Layer 1: Flare Event Loop (epoll / kqueue) + SO_REUSEPORT 多进程分发
```

详细架构见 [architecture.md](architecture.md)。

## 快速示例

```mojo
from nova import Nova, NovaRequest, Response
from nova.http.responses import json_response

struct User(Movable):
    var id: Int
    var name: String

    def __init__(out self, id: Int, name: String):
        self.id = id
        self.name = name

def get_user(req: NovaRequest) raises -> Response:
    var user = User(id=1, name="Alice")
    return json_response(user)

def main() raises:
    var app = Nova()
    app.get("/users/{id}", get_user)
    app.run(port=8080)
```

运行：

```bash
pixi run mojo run main.mojo
```

## 我应该从哪开始

- **想一步步学写第一个应用**:从[教程:从零开始构建 Todo API](tutorial.md)开始——会 Python 即可,不需要先会 Mojo,40–60 分钟跑完六章。
- **想把某个功能用起来**:按左侧导航找对应参考页(路由 / ORM / 中间件 / 会话 / 安全……),或直接查下面的能力索引。
- **想先看架构与性能**:见[架构设计](architecture.md)、[性能基准](benchmarks.md)与[与 FastAPI/Flask 对比](comparison.md)。
- **想参考完整能力的实现**:`nova-demo`(能力地图)与 `nova_starter`(SaaS 骨架)适合看完教程后的终点参照。

## 能力索引

按"我有这个需求"来查，左边是能力，右边是该能力的参考页（同一个需求常常跨两页，例如 SSE 的分帧在 socket 层、`nova.http.sse` 的用法在 SSE 页）。

| 能力 | 参考页 |
|------|--------|
| 路由 / 参数 / 版本化 / `url_for` | [路由系统](routing.md) |
| 请求头、查询串、表单、上传 | [请求处理](requests.md) |
| 响应构造、JSON、流式、协商 | [响应构建](responses.md) |
| 中间件洋葱、内置中间件、顺序 | [中间件体系](middleware.md) · [限流](rate-limiting.md) |
| **限流**（配额、429、`Retry-After`） | [限流](rate-limiting.md) |
| **响应缓存**（ETag / 304 / Redis 后端） | [响应缓存](cache.md) |
| **请求体校验**（Schema / FieldConfig） | [请求体校验](validation.md) |
| **Server-Sent Events**（心跳、鉴权、续连） | [Server-Sent Events](sse.md) · [Datastar](datastar.md) |
| **事件总线**（进程内 / 跨 worker） | [事件总线](events.md) |
| **WSGI / ASGI 网关**（挂 Flask / FastAPI） | [WSGI / ASGI 网关](gateway.md) |
| WebSocket 与房间 | [WebSocket](websockets.md) |
| 会话（cookie / Redis） | [服务端会话](sessions.md) |
| 安全（JWT / bcrypt / CSRF / 安全头） | [安全套件](security.md) |
| 国际化 | [国际化 i18n](i18n.md) |
| 依赖注入 | [依赖注入](di.md) |
| 静态文件、条件请求、Range | [静态文件服务](static-files.md) |
| 模板（Jinja2） | [模板引擎](templates.md) |
| ORM（查询 / 会话 / 迁移） | [ORM 概述](orm.md) · [查询构建器](orm-query.md) · [会话与池](orm-session.md) |
| Redis 客户端、任务队列、分布式缓存 | [Redis 集成](redis.md) |
| 任务队列与后台作业 | [任务队列](redis.md) · [生产工具箱](production-toolkit.md) |
| OpenAPI / Swagger UI | [OpenAPI 文档](openapi.md) |
| GraphQL · gRPC · MCP · A2A · LLM | [GraphQL](graphql_http.md) · [gRPC](grpc.md) · [MCP](mcp.md) · [A2A](a2a.md) · [LLM](llm.md) · [AI 栈概览](ai-stack.md) |
| 可观测性（metrics / trace / 日志） | [可观测性](observability.md) |
| 多 Worker、跨进程状态 | [多 Worker 模型](worker.md) |
| 慢端点隔离（offload 池） | [慢端点隔离](slow-endpoints.md) |
| HTTP/2 · HTTP/3 · h2c | [HTTP/3 (QUIC)](http3.md) |
| CLI、热重载 | [CLI 与热重载](dev.md) |
| 测试（TestClient / 真 socket） | [测试客户端](testing.md) |
| 序列化、工具函数 | 无专页：见 [请求处理](requests.md) / [响应构建](responses.md) 中的 JSON 与编解码小节 |

## 项目资源

- 源码：[github.com/mojothon/nova](https://github.com/mojothon/nova)
- 语言：[Mojo](https://www.modular.com/mojo)
- 入门：[getting-started.md](getting-started.md)
