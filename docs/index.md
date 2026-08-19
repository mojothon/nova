# Nova Web Framework

基于 [Mojo](https://www.modular.com/mojo) 语言的下一代高性能 Web 框架。融合 FastAPI 的开发体验与系统级语言性能。

## 为什么选择 Nova

Nova 打破 Web 开发中"开发效率"与"运行性能"的二元对立。借助 Mojo 的编译时优化和 Flare 异步 I/O 引擎，单核可达 23,000+ QPS，同时提供 Python 生态零成本互操作。

| 维度 | Nova (Mojo) | FastAPI (Python) |
|------|-------------|------------------|
| 单核 QPS | ~23,600 | ~4,000-7,000 |
| 运行时 | Flare (epoll/kqueue) | Uvicorn/asyncio |
| 路由算法 | Arena Segment Trie | 正则匹配 |
| 类型系统 | 编译期检查 | 运行时 Pydantic |
| 数据库 | 零成本 Python Interop | 原生 Python ORM |

## 核心特性

- **极致性能**：基于 Flare 异步 I/O，单核 23k+ QPS
- **基数树路由**：Arena-based Segment Trie，O(K) 匹配复杂度
- **洋葱模型中间件**：内置 CORS / Logger / Recovery / Compression / RateLimit / RequestID
- **自动 JSON 序列化**：编译时反射 `json_response[T]()`，类型安全
- **多后端 ORM**：SQLite / PostgreSQL / MySQL，链式查询 + Session 事务
- **WebSocket**：独立 WS 服务 + 房间广播
- **OpenAPI**：自动从路由 trie 生成文档
- **进程内 TestClient**：无 TCP 开销的集成测试
- **多 Worker**：SO_REUSEPORT 内核级负载均衡，线性 QPS 扩展

## 架构概览

```
Layer 4: Handlers / DI / Lifecycle / Python Interop
Layer 3: Middleware Pipeline → Arena Segment Trie Router
Layer 2: Zero-copy HTTP Parser → NovaRequest / Response
Layer 1: Flare Event Loop (epoll / kqueue)
```

## 快速示例

```mojo
from nova import Nova
from nova.core.request import NovaRequest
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

## 项目资源

- 源码：[github.com/llango/Nova](https://github.com/llango/Nova)
- 运行时：[Flare Engine](https://github.com/llango/Flare)
- 语言：[Mojo](https://www.modular.com/mojo)
