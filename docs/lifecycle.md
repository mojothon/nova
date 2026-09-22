# 生命周期钩子

Nova 提供完整的请求生命周期钩子系统，类似 Flask 的 `before_request` / `after_request` 和 FastAPI 的 lifespan。

## 四种钩子

| 钩子类型 | 触发时机 | 签名 |
|----------|----------|------|
| StartHandler | 服务器启动前（一次性） | `def() raises -> Bool` |
| ShutdownHandler | 服务器关闭时（一次性） | `def() raises -> Bool` |
| BeforeRequestHook | 每个请求处理前 | `def(String, String) raises -> Bool` |
| AfterRequestHook | 每个响应生成后 | `def(var Response) raises -> Response` |

## 注册钩子

```mojo
from nova.core.lifecycle import StartHandler, ShutdownHandler, BeforeRequestHook, AfterRequestHook

# 启动与关闭
def on_start() raises -> Bool:
    print("正在初始化数据库连接...")
    return True

def on_stop() raises -> Bool:
    print("正在关闭数据库连接...")
    return True

app.on_startup(on_start)
app.on_shutdown(on_stop)
```

## Before Request 钩子

在路由匹配前执行，可用于日志记录、请求计数等：

```mojo
def log_request(method: String, path: String) raises -> Bool:
    print(method, path)
    return True

app.before_request(log_request)
```

多个 before 钩子按注册顺序执行：

```mojo
def check_a(method: String, path: String) raises -> Bool:
    print("A:", method, path)
    return True

def check_b(method: String, path: String) raises -> Bool:
    print("B:", method, path)
    return True

app.before_request(check_a)   # 先执行
app.before_request(check_b)   # 后执行
```

## After Request 钩子

在响应生成后执行，可修改响应头、状态码等：

```mojo
def add_server_header(var resp: Response) raises -> Response:
    resp.headers.set("X-Server", "Nova")
    return resp^

def add_cors(var resp: Response) raises -> Response:
    resp.headers.set("Access-Control-Allow-Origin", "*")
    return resp^

app.after_request(add_server_header)
app.after_request(add_cors)
```

After 钩子以尾递归方式按注册顺序执行，保证每个钩子都能修改响应。

**重要**：After 钩子中必须返回 `resp^`（所有权转移），不可省略 `^`。

## 钩子与中间件的区别

| 特性 | 中间件 | 钩子 |
|------|--------|------|
| 访问 NovaRequest | 完整访问（包含 body） | 仅 method + path |
| 中断请求链 | 可以 | 不可以 |
| 修改响应 | 可以 | Only after hooks |
| 执行粒度 | 洋葱模型，内外对称 | 线性前/后 |

如果需要完整的请求体访问能力（如认证检查），请使用中间件而非 before 钩子。After 钩子适用于统一的响应头注入等场景。

## 404 错误的钩子处理

即使路由未匹配返回 404，after 钩子仍然会执行（路径存在而动词没注册时是 **405 + `Allow`**，钩子一样跑）：

```mojo
def mark_404(var resp: Response) raises -> Response:
    if resp.status == 404:
        resp.headers.set("X-404", "true")
    return resp^

app.after_request(mark_404)
```
