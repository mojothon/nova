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

```json
{"status": 404, "detail": "User not found"}
{"status": 500, "detail": "database connection lost"}
```

非 HTTP 异常统一回退为 500，原始异常消息作为 detail。

## RFC 9457 problem+json（可选）

上面这个 `{"status": N, "detail": "..."}` 是 Nova 的默认形状，**1.0 之后不会改变**。想统一成
[RFC 9457](https://www.rfc-editor.org/rfc/rfc9457) 的 `application/problem+json`，挂一个中间件即可——
它会把**所有** 4xx/5xx 响应（含 handler 手写的 `{"error": ...}`）在出站前重写：

```mojo
from nova.middlewares.problem import ProblemDetailsMiddleware

var problems = ProblemDetailsMiddleware()
app.add_middleware(problems.install())   # 必须装在 Recovery 之外（即更早 add）
var recovery = RecoveryMiddleware()
app.add_middleware(recovery.install())
```

重写后的响应：

```json
{
  "type": "about:blank",
  "title": "Not Found",
  "status": 404,
  "detail": "No route matches GET /nope",
  "instance": "/nope"
}
```

- `title` 来自状态码（人读，不含内部细节）；`instance` 默认是请求路径；
  路径可能带 id/token 时可用 `ProblemDetailsMiddleware(False)` 关掉。
- 已是 `problem+json` 的响应原样放行（幂等）；
  `Retry-After` / `WWW-Authenticate` / `Allow` / `Vary` 会被保留——丢了它们，429 就变成了没法行动的 429。
- 原 body 若是 JSON，其 `detail` / `error` / `message` 会被**按 JSON 原样搬运**（不会二次转义）；
  422 的 `{"detail":[...]}` 会转成 `errors` 数组成员。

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
