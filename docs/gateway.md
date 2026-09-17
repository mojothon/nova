# WSGI / ASGI 网关（`nova.gateway`）

把现成的 Python Web 应用接进 Nova：Flask / Django 这类 WSGI 应用，以及 FastAPI / Starlette / Quart 这类 ASGI 应用。适配器负责把 `NovaRequest` 翻译成对应的 Python 调用约定，跑完再把 Python 的响应翻回原生 `Response`。

!!! warning "先读这一段：它今天挂不上路由"
    这两个适配器**已经实现并且有单元测试**，但**还不能用在一个真实路由上**——两个缺口叠加导致的：

    1. `Nova` 只提供 `get` / `post` / `put` / `delete` / `patch` / `options` / `head`，**没有**任意方法的入口。模块 docstring 里写的 `app.any("/legacy", gw.handle)` 并不存在。
    2. `WSGIApp.handle(req)` / `ASGIApp.handle(req)` 要求取得 request 的**所有权**，而路由 handler 拿到的是**借用的** `NovaRequest`。于是这样写：

       ```mojo
       def legacy(req: NovaRequest) raises -> Response:
           return gw.handle(req^)   # error: cannot transfer out of immutable reference
       ```

       会直接编译失败；把 handler 声明成 `var req` / `mut req` 又不再符合 `app.get()` 要求的
       `def(NovaRequest) raises thin -> Response`，注册时类型对不上。

    换句话说：**今天在真实应用里还用不上它**。走到"可用"差两步之一，而且都很小：给 Nova 加一个任意方法的路由注册入口，或者让 `handle` 接受借用的 request——两个都补上才完整，因为网关本来就要吃掉 GET 之外的全部方法。

    在此之前，能调用 `handle()` 的地方只有**你自己拥有那份 `NovaRequest` 的代码**：`tests/test_gateway_wsgi_asgi.mojo` 就是这种用法——构造请求、`gw.handle(req^)`、断言回来的状态码与响应体。它也是目前唯一可运行的参考样例。

## WSGI 侧做了什么

`WSGIApp(app)` 包装一个 PEP 3333 可调用对象。调用时它构造完整的 `environ`，再收集 `start_response` 的状态 / 响应头与 yield 出来的块，拼成一个原生响应：

- `REQUEST_METHOD` / `PATH_INFO` / `QUERY_STRING` 来自请求，`SERVER_NAME=nova`、`SERVER_PORT=80`、`SERVER_PROTOCOL=HTTP/1.1` 为固定值。
- 请求头铺成 `HTTP_*` 键（RFC 3875 §4.1.18），`Content-Type` 与 `Content-Length` 另有专用键。
- `wsgi.input` 是请求体的 `io.BytesIO`，`wsgi.errors` 接 `sys.stderr`；`wsgi.multithread=True`、`wsgi.multiprocess=False`。
- WSGI 是阻塞协议，**响应不会被流式化**——整份 body 收集完才返回。

## ASGI 侧做了什么

`ASGIApp(app)` 包装一个 ASGI 3.0 可调用对象：按 `type=http` 填好 `scope`（`method` / `path` / `raw_path` / `query_string` / `headers` / `client` / `server`），`receive()` 给出**一条**带完整请求体的 `http.request` 消息（`more_body=False`），然后用一个专门的 `asyncio` 事件循环把协程跑到结束，`send()` 的消息按 `http.response.start` + `http.response.body` 重组成原生响应。

## 边界（修好了挂载方式之后也会在）

- **`more_body` 恒为 False**：ASGI 应用拿不到流式请求体，一次给全。
- **WebSocket / lifespan 不在范围内**：scope 只有 `type == "http"`。WS 请用 Nova 自己的 [websockets.md](websockets.md)；ASGI lifespan 钩子也不会触发，初始化走 Nova 的 [lifecycle.md](lifecycle.md)。
- **每条请求都要进 Python**：这是必然一趟 GIL 的路径（见 [slow-endpoints.md](slow-endpoints.md)）。把它挂在 `/legacy` 这类边缘路径上是它的预期用法。
- 请求体会被完整拷成一个 Python `bytes`，大上传请先在前面对体积做限制。

## 相关

- 生产工具箱里也有一段网关说明：[production-toolkit.md](production-toolkit.md)（那里的 `app.get(..., WSGIApp(...))` 示例同样编译不过，已按本节更正）。
- 想要"不进 Python"的高性能路径，看 raw 路由与 [slow-endpoints.md](slow-endpoints.md)。
