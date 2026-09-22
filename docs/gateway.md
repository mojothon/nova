# WSGI / ASGI 网关（`nova.gateway`）

把现成的 Python Web 应用接进 Nova：Flask / Django 这类 WSGI 应用，以及 FastAPI / Starlette / Quart 这类 ASGI 应用。适配器负责把 `NovaRequest` 翻译成对应的 Python 调用约定，跑完再把 Python 的响应翻回原生 `Response`。

!!! note "挂载入口是 `app.any` —— 任意方法"
    这两个适配器能挂在真实路由上，入口是 `app.any(path, handler)`：一个**任意方法**的注册点。
    WSGI / ASGI 应用本来就要吃掉 GET 之外的全部方法（POST、DELETE，以及 Nova 没有快捷方法的
    那些动词）。注册成 `app.get` 的话，其余方法**会被这条 GET 路由挡住**：请求进不到适配的应用，
    路由器按「路径存在、动词没注册」回 `405`，并在 `Allow` 里写 `GET`（详见 README「已知缺口」
    第 11 条的行为表）。

    ```mojo
    from nova.gateway import WSGIApp

    def legacy(req: NovaRequest) raises -> Response:
        var gw = WSGIApp(flask_app)
        return gw.handle(req)

    app.any("/legacy", legacy)      # GET 之外的方法也进这个应用
    ```

    三点记住：① **具体方法优先** —— 同一路径上 `app.get` 会盖住 `app.any`，通配是回退而不是
    接管；② 路径参数照常解析；③ 通配路由**不进自动生成的 OpenAPI**（规范里没有「任意方法」
    这个操作，硬塞一个 `"*"` 只会产出不合法的文档）。`RouterGroup.any()` 同理，前缀照常带上。

    顺带更正一处旧文档的错误：这里曾写着「`handle()` 需要 request 的所有权，而路由 handler
    只有借用引用，因此编译失败」—— 实测不成立（2026-09-20）。编译不过的是 `gw.handle(req^)`
    那种**转移写法**（`^` 不能用在借用的参数上），而 `gw.handle(req)` 一直能编译也能跑；
    `app.get()` 同样接受 `def(NovaRequest) raises -> Response` 的 handler。真正缺的从头到尾
    只有「任意方法的注册入口」这一件事。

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

- 生产工具箱里也有一段网关说明：[production-toolkit.md](production-toolkit.md)（那里的示例已同步改成 `app.any`）。
- 想要"不进 Python"的高性能路径，看 raw 路由与 [slow-endpoints.md](slow-endpoints.md)。
