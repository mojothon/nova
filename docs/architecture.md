# 架构设计

Nova 采用严格的分层架构，从底层异步 I/O 到顶层应用开发体验逐层抽象，确保高性能与易用性的平衡。

## 四层架构

```
┌─────────────────────────────────────────────────────┐
│  Layer 4: Application & Ergonomics                  │
│  ┌──────────┐ ┌───────────┐ ┌────────────────────┐ │
│  │ Handlers │ │ DI System │ │ Python Interop     │ │
│  │ NovaModel│ │ Lifecycle │ │ SQLite / Postgres  │ │
│  └──────────┘ └───────────┘ └────────────────────┘ │
├─────────────────────────────────────────────────────┤
│  Layer 3: Service & Middleware                      │
│  ┌────────────────────────────────────────────┐    │
│  │  Middleware Pipeline (Onion Architecture)  │    │
│  │  Recovery → CORS → Auth → Logger → ...    │    │
│  ├────────────────────────────────────────────┤    │
│  │  Arena-based Segment Trie Router (O(K))    │    │
│  └────────────────────────────────────────────┘    │
├─────────────────────────────────────────────────────┤
│  Layer 2: Protocol                                  │
│  ┌─────────────┐ ┌─────────────────┐              │
│  │ HTTP Parser │ │ NovaRequest     │              │
│  │ (zero-copy) │ │ / Response      │              │
│  └─────────────┘ └─────────────────┘              │
├─────────────────────────────────────────────────────┤
│  Layer 1: Async I/O Runtime                         │
│  ┌─────────────────────────────────┐               │
│  │    Flare Event Loop / Reactor   │               │
│  │    (epoll / kqueue)             │               │
│  └─────────────────────────────────┘               │
└─────────────────────────────────────────────────────┘
```

## Layer 1: Flare Event Loop

Nova 基于独立发布的 [Flare](https://github.com/llango/Flare) 异步 I/O 运行时（`flare >= 0.1.0` 由 pixi 依赖安装，precompiled `flare.mojoc` 位于 `lib/mojo/`）。Flare 提供：

- 基于 epoll / kqueue 的事件循环
- 零拷贝 HTTP 协议解析
- 高性能 Memory Pool（arena allocator）
- TCP / TLS / WebSocket 协议支持

Nova 不直接操作 socket，而是通过 Flare 的 `Handler` trait 接口接入。

此外，`nova.worker` 通过 `SO_REUSEPORT` 让多个进程共享同一监听端口，由内核完成连接级负载分发（4 Worker 实测近线性扩展到 117k+ QPS）；进程模型详见 [worker.md](worker.md)。

## Layer 2: 协议层

协议层封装 Flare HTTP 请求/响应，提供 Nova 定制的数据结构：

- `NovaRequest`：封装 Flare `Request`，提取路径参数、查询参数、请求头、form/multipart 数据
- `Response`：直接使用 Flare `Response`，通过 `nova.http.responses` 模块提供构建器函数
- `NovaAppHandler`：实现 Flare `Handler` trait，桥接到 Nova 中间件管道

## Layer 3: 路由与中间件

### 路由系统

基于 Arena Segment Trie（基数树）实现：

```text
         root
         / \
       user  api
       /  \    \
     :id  new  v1
              /   \
           user   health
           /  \
         :id  me
```

特点：
- O(K) 时间复杂度（K = URL 段数）
- 共享前缀压缩存储
- 支持动态段 `{param}` + 静态段混合
- 基于 Arena 的内存管理（无单独 free 操作，批量回收）

### 中间件管道

采用洋葱模型（Onion Architecture），与 Koa.js 和 Express 高度一致：

```
   Request ────────────────────────────→
     │                                   │
     ├─ Middleware 1 (Recovery)          │
     │  ├─ Middleware 2 (CORS)           │
     │  │  ├─ Middleware 3 (Auth)        │
     │  │  │  ├─ Route Handler           │
     │  │  │  └─ Response ←──────────────┘
     │  │  └─
     │  └─
     └─
```

`Pipeline.next()` 逐层调用内层，实现请求→响应的完整生命周期。中间件可中断链（直接返回响应），也可在响应返回后添加后处理。

## Layer 4: 应用层

应用层提供开发者友好的 API，包括：

- **Route handler**：`def(NovaRequest) raises -> Response`
- **DI 容器**：Singleton / Scoped / Request 级覆盖
- **Python 互操作**：通过 `Python.import_module()` 零成本调用 Python 库
- **Lifecycle hooks**：Startup / Shutdown / Before / After
- **Exception handler**：统一的 HTTP 异常处理
- **ORM**：NovaModel trait + Engine + Session + Query + 异步 AsyncEngine

除 Web 框架本体外，Layer 4 之上还提供了完整的生产能力：可观测性（metrics / health / 结构化日志 / W3C trace / OTLP 导出，见 [observability.md](observability.md)）、安全套件（JWT / CSRF / 安全头，见 [security.md](security.md)）与 AI Agent 栈（MCP / A2A / LLM / Agent 编排，见 [ai-stack.md](ai-stack.md)）。

## 性能设计原则

1. **编译时优化**：路由表、JSON 序列化在编译时完成
2. **零拷贝 HTTP**：Flare 底层直接操作内核缓冲区
3. **Arena 内存**：路由树使用 Arena allocator，单次分配批量释放
4. **无锁设计**：单线程 event loop 避免同步开销
5. **Python 零开销**：Mojo/Python C 接口直接调用，无序列化
