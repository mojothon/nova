# 异常处理

Nova 提供统一的异常处理体系，支持 HTTP 异常抛出、自定义异常处理器和全局错误格式化。

## 抛出 HTTP 异常

在 handler 或中间件中通过 `http_exception()` 抛出带状态码的异常：

```mojo
from nova.core.exception import http_exception

def get_user(req: NovaRequest) raises -> Response:
    var uid = req.param("id")
    if uid == "0":
        http_exception(404, "User not found")
    if uid == "-1":
        http_exception(422, "Invalid user ID")
    return text("ok")
```

框架捕获异常后自动返回对应的 HTTP 状态码和 JSON 错误体。

## 默认错误响应格式

框架捕获异常后返回对应的 HTTP 状态码，body 是一份 RFC 9457 `problem+json` 文档
（Content-Type 为 `application/problem+json`）：非 HTTP 异常统一回退为 500，
原始异常消息作为 `detail`。完整形状与迁移回 1.x 旧形状的方法见下一节。

## 默认就是 RFC 9457 problem+json

**框架自己产生的错误**一律是 [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457)
`application/problem+json`，不挂中间件也是——这是 2.0 的默认值（V2-01）。
1.x 的默认形状 `{"status": N, "detail": "..."}` 至此退休，想回去用一句：

```mojo
app.use_legacy_error_bodies()
```

默认出来的响应：

```json
{
  "type": "about:blank",
  "title": "Not Found",
  "status": 404,
  "detail": "No route matches GET /nope",
  "instance": "/nope"
}
```

### 默认值覆盖哪些路径

| 错误 | 谁产出的 | body 里有什么 |
|---|---|---|
| 404 / 405 路由不匹配 | dispatcher（出Dispatcher后补） | `detail` + `instance`；405 另带 `Allow` |
| 413 body 超限 / 503 背压 | `_dispatch_error` | `detail` |
| 422 校验失败 | `nova.validation.schema` | 字段列表在 `errors` 扩展成员 |
| 500 handler 抛异常 | `Recovery` 或 dispatcher | `detail` 只在 `include_detail=True` 时带上 |
| 403 CSRF / 429 限流 | 拒绝的那个中间件自己 | 各自的 detail |

- `title` 来自状态码（人读，不含内部细节）；`instance` 是请求路径。路径可能带 id/token 时，
  用 `ProblemDetailsMiddleware(False)` 把它抹掉——见末节。
- 422 的每条错误仍是 `{loc, msg, type}`；只有一条时，它的 msg 也会进 `detail`。
- **handler 自己写的响应体不会被改动**：`return json('{"error":"bad input"}', 400)`
  出去什么样还是什么样。统一的是「框架的错误」，不是「应用的错误」。

### 安装顺序：为什么现在改不动形状了

在 1.x 里这是答案决定形状的地方：中间件链按**注册顺序**从外往里执行，先 `add` 的在外层；
改写只发生在响应回到自己这一层时，所以比 problem 更外层的拒绝会直接绕过去——

```mojo
var csrf = CsrfMiddleware()
app.add_middleware(csrf.install())       # 先装 => 最外层
var problems = ProblemDetailsMiddleware()
app.add_middleware(problems.install())   # 在 CSRF 内侧，看不到它的 403
# 1.x：403 原样发出 {"error":"CSRF token missing or invalid"}
# 2.0：{"type":"about:blank","title":"Forbidden","status":403,
#       "detail":"CSRF token missing or invalid"}
```

因为 2.0 里 CSRF 的 403 **自己就是** problem 文档。会拒绝的中间件（CSRF、限流）各自产出文档，
这是 V2-01 的另一半：**客户端看到的形状不再由装配顺序决定**。
对照断言在 `tests/test_problem_details.mojo` 的
`case_a_rejecting_middleware_owns_its_own_shape`——两种顺序产出的 body 逐字节相同。

「路由不匹配」现在是两种响应（V2-02 起）：**路径不存在** → `404`；**路径存在而动词没注册**
→ `405` 且必带 `Allow`。两者都走这里的错误分发。

### 回退的那个一行都管什么事

`app.use_legacy_error_bodies()` 做两件事，因为错误出自两个地方：

1. 装 `LegacyErrorBodiesMiddleware`——管链条上产生的（recovery 的 500、CSRF 的 403、
   校验的 422、`_dispatch_error` 的 4xx/5xx）；
2. 把形状标志传给 handler——管 404 那条。原因：路由不匹配由管道的 terminal 回答，而 terminal 是
   `raises thin`，连一次字符串拼接都干不了，body 只能在最外层中间件返回**之后**由
   dispatcher 补上（`nova.assembly.app_handler._ensure_problem_body`）。既然补在最外层之上，
   链内的中间件就碰不到它——这才需要那个标志。

诚实边界：**1.x 从来没有一个形状**，所以也不存在「旧行为」可以整体还原——recovery 给的是
`{"error":...}`、路由不匹配给的是空 body、422 给的是 `{"detail":[...]}`。回退给的是一个统一形状
`{"status": N, "detail": ...}`（校验除外，它原来的 body 就是那个数组）。要某条路径逐字节复刻
旧状的，用 `add_exception_handler` 自己接管那个状态码。

最后是那个更彻底的旁路：`mount_static(..., middleware=False)` 让该挂载绕开整条链
（见其 docstring 的 hot mount）。它绕开的是**中间件**，不是默认值——现在它的 404 也带
problem body。真解毕竟在生产端：管道能被绕过去，源头不会。

### ProblemDetailsMiddleware 现在管什么

2.0 起职责从「开启 problem」翻转成**改写**——默认形状已经不用它开了：

```mojo
var problems = ProblemDetailsMiddleware()      # include_instance=True（默认）
app.add_middleware(problems.install())
```

- handler 手写的错误体（`< 400` 和成功响应都不动）：`{"error": ...}` → problem 文档，
  原 JSON 里的 `detail` / `error` / `message` **按 JSON 原样搬运**（不会二次转义）。
- `include_instance=False`：把请求路径从**已经产出**的文档里抹掉
  （`nova.http.problem.strip_instance`）。默认值现在总带 `instance`，所以「关掉它」的含义
  从「不写」变成了「事后擦掉」——这也是它现在仍需装着才能生效的唯一理由。
- 已是 `problem+json` 的原样放行（幂等）；`Retry-After` / `WWW-Authenticate` / `Allow` / `Vary`
  会被保留——丢了它们，429 就变成了没法行动的 429。

一句话分工：默认值管「框架的错误」，它管「应用的错误」。

想自己产出 problem 文档（而不是事后重写）：

```mojo
from nova.http.problem import problem, validation_problem

return problem(409, "already exists", "/users/1").to_response()

var errors = List[String]()
errors.append("email is required")
return validation_problem(errors, "/signup").to_response()
```

## 注册自定义异常处理器

```mojo
def my_404_handler(method: String, path: String, status: Int, detail: String) raises -> Response:
    return json('{"error": "not-found", "path": "' + path + '"}', 404)

app.add_exception_handler(404, my_404_handler)
```

处理器签名：`def(String, String, Int, String) raises -> Response`，参数依次为 HTTP 方法、请求路径、状态码、错误详情。

## 多状态码处理器

```mojo
def handle_422(method: String, path: String, status: Int, detail: String) raises -> Response:
    return json('{"validation_error": "' + detail + '"}', 422)

def handle_500(method: String, path: String, status: Int, detail: String) raises -> Response:
    return json('{"internal_error": "' + detail + '"}', 500)

app.add_exception_handler(422, handle_422)
app.add_exception_handler(500, handle_500)
```

## 中间件中的异常

中间件中抛出的异常同样被全局捕获和分发，包括未注册路由的 404：

```mojo
def guarded_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    if req.header("X-Api-Key") == "":
        http_exception(401, "API key required")
    return pipeline.next(req^)

app.add_middleware(MiddlewareHandler(guarded_mw))
```

## 常见 HTTP 异常状态码

| 状态码 | 用途 | 示例 |
|--------|------|------|
| 400 | Bad Request | 请求格式错误 |
| 401 | Unauthorized | 缺少认证凭证 |
| 403 | Forbidden | 权限不足 |
| 404 | Not Found | 资源不存在 |
| 405 | Method Not Allowed | HTTP 方法不对 |
| 409 | Conflict | 资源冲突（如重复创建） |
| 413 | Payload Too Large | 请求体超限 |
| 422 | Unprocessable Entity | 参数校验失败 |
| 429 | Too Many Requests | 请求频率过高 |
| 500 | Internal Server Error | 服务器内部异常 |
