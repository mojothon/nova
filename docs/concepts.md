# 核心概念

本页用最短的篇幅说明 Nova 应用由哪些部件组成，以及一次请求从进入框架到返回响应的过程。每个概念都链接到对应的详细文档。

## 应用对象

`Nova` 是应用的入口对象。它持有路由表、中间件栈与配置；`app.run()` 启动服务器。

```mojo
from nova import Nova, NovaRequest, Response, text

def hello(req: NovaRequest) raises -> Response:
    return text("Hello, Nova!")

def main() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.run(port=8080)
```

处理器（handler）是普通 Mojo 函数，接收 `NovaRequest`，返回 `Response`。Nova 不要求继承基类，也不使用装饰器。

## 一次请求的路径

```text
客户端
  ↓
协议层（HTTP/1.1 · HTTP/2 · HTTP/3 · TLS）
  ↓
NovaRequest（方法、路径、查询串、头、体）
  ↓
中间件栈（RequestID → Recovery → Logger → CORS → …）
  ↓
路由匹配（Arena Segment Trie）
  ↓
处理器
  ↓
Response
  ↓
中间件栈（逆序）→ 客户端
```

中间件按注册顺序进入、逆序退出，形成洋葱模型。Recovery 中间件把未捕获异常转成规范的响应体。详见 [中间件体系](middleware.md) 与 [异常处理](exception-handling.md)。

## 路由

路由把 HTTP 方法与路径模式映射到处理器。路径参数用 `{name}` 声明，通过 `req.param("name")` 读取。

```mojo
app.get("/users/{user_id}", get_user)

def get_user(req: NovaRequest) raises -> Response:
    var uid = req.param("user_id")
    # …
```

路径不存在返回 `404`；路径存在但方法未注册返回 `405` 并带 `Allow` 头。路由组、版本化路由与反向路由见 [路由系统](routing.md)。

## 请求与响应

`NovaRequest` 提供路径参数、查询参数、头、体与请求级状态。`Response` 由 `text()`、`json()`、`html()` 等构造函数生成。

```mojo
from nova.http.responses import json

def search(req: NovaRequest) raises -> Response:
    var q = req.query("q")           # /search?q=mojo
    var body = '{"query": "' + q + '"}'
    return json(body)
```

请求体读取、大小限制与上传见 [请求处理](requests.md)；响应构造、Cookie、重定向与内容协商见 [响应构建](responses.md)。

## 校验

请求体先按 Schema 校验再进入处理器；校验失败返回 `422`，并给出字段级错误位置。

```mojo
# 定义 Schema 后用 validation 中间件或处理器内校验
# 详见 validation.md
```

约定与示例见 [请求体校验](validation.md)。

## 状态与依赖注入

请求级状态优先放在 `req.scope`（纯 Mojo 值槽）；只有当值本身就是 Python 对象时才用 `req.di`。

```mojo
req.scope.set_string("tenant.slug", "acme")
var slug = req.scope.get_string("tenant.slug")
```

依赖注入容器支持单例、作用域实例与请求级覆盖。详见 [依赖注入](di.md) 与 [服务端会话](sessions.md)。

## 数据访问

同步 ORM 覆盖 SQLite、PostgreSQL 与 MySQL，提供连接池、关系映射与迁移；异步 `AsyncEngine` 为高并发场景提供统一 API。缓存层提供 ETag / 304 与 Redis 分布式后端。

详见 [ORM 概述](orm.md)、[查询构建器](orm-query.md)、[会话与会话池](orm-session.md) 与 [响应缓存](cache.md)。

## 实时通信

- **WebSocket**：房间、单/多核广播，见 [WebSocket](websockets.md)
- **SSE**：Server-Sent Events、断线续传与事件重放，见 [Server-Sent Events](sse.md)
- **Datastar**：SSE 超媒体补丁，见 [Datastar](datastar.md)

## AI Agent 栈

框架内置 MCP Server / Client、A2A、多厂商 LLM Provider 与 Agent 编排。它们与 HTTP 应用共用同一套路由与中间件体系。

详见 [AI 栈概览](ai-stack.md)、[MCP 服务](mcp.md)、[A2A 代理协议](a2a.md) 与 [LLM Provider](llm.md)。

## 出站请求

除了响应入站请求，Nova 也提供带超时、重试、认证与连接复用的出站 HTTP 客户端。用法见 [调用外部 HTTP 服务](http-client.md)。

## 部署形态

单进程用于开发；`--workers N` 通过 SO_REUSEPORT 让多进程共享监听端口，由内核分发连接。会话与缓存若要跨 worker 一致，需要挂 Redis 后端。

详见 [架构设计](architecture.md)、[多 Worker 模型](worker.md) 与 [生产工具箱](production-toolkit.md)。

## 下一步

- 想要完整实操：[从零开始构建第一个 Nova 应用](tutorial.md)
- 想要 API 细节：[文档首页](index.md) 的分类导航
