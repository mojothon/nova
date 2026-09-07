# Nova Web Framework

基于 [Mojo](https://www.modular.com/mojo) 语言的下一代高性能 Web 框架（完整运行于 **Mojo 1.0.0 final**）。融合 FastAPI 的开发体验与系统级语言性能。

## 为什么选择 Nova

Nova 打破 Web 开发中"开发效率"与"运行性能"的二元对立。借助 Mojo 的编译时优化和 Flare 异步 I/O 引擎，单 Worker 实测 **31,182 QPS**、4 Worker **117,614 QPS**（SO_REUSEPORT 内核级分发，扩展比 3.77x），同时提供 Python 生态零成本互操作。

| 维度 | Nova (Mojo) | FastAPI (Python) |
|------|-------------|------------------|
| 单 Worker QPS | ~31,182 | ~4,000-7,000 |
| 4 Worker QPS | ~117,614 | 受 GIL 限制 |
| 运行时 | Flare (epoll/kqueue) | Uvicorn/asyncio |
| 路由算法 | Arena Segment Trie | 正则匹配 |
| 类型系统 | 编译期检查 | 运行时 Pydantic |
| 数据库 | 原生 ORM（同步 + 异步 AsyncEngine：PG/SQLite/MySQL 三后端） | SQLAlchemy/asyncpg |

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
- **扩展能力**：GraphQL、WebSocket 房间、DI 容器、事件总线、OpenAPI 自动派生 + 开箱即用的 `/docs` Swagger UI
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
pixi run mojo run -I src main.mojo
```

## 我应该从哪开始

- **想一步步学写第一个应用**:从[教程:从零开始构建 Todo API](tutorial.md)开始——会 Python 即可,不需要先会 Mojo,40–60 分钟跑完六章。
- **想把某个功能用起来**:按左侧导航找对应参考页(路由 / ORM / 中间件 / 会话 / 安全……)。
- **想先看架构与性能**:见[架构设计](architecture.md)与[性能基准](benchmarks.md)。
- **想参考完整能力的实现**:`nova-demo`(能力地图)与 `nova_starter`(SaaS 骨架)适合看完教程后的终点参照。

## 项目资源

- 源码：[github.com/mojothon/nova](https://github.com/mojothon/nova)
- 语言：[Mojo](https://www.modular.com/mojo)
- 入门：[getting-started.md](getting-started.md)
