# 响应构建

Nova 提供了丰富的响应构建器，覆盖 JSON、文本、HTML、模板渲染、内容协商等场景。

## 基础响应

```mojo
# nova-smoke
from nova import NovaRequest, Response
from nova.http.responses import json, text, html

# JSON
def api_handler(req: NovaRequest) raises -> Response:
    return json('{"message": "ok"}', status=200)

# 纯文本
def text_handler(req: NovaRequest) raises -> Response:
    return text("Hello World", status=200)

# HTML
def page_handler(req: NovaRequest) raises -> Response:
    return html("<h1>Welcome</h1>", status=200)
```

## 自动 JSON 序列化

`json_response[T]` 使用编译时反射自动将 Struct 序列化为 JSON：

```mojo
from nova.http.responses import json_response, json_response_list

struct User(Movable):
    var id: Int
    var name: String
    var active: Bool

    def __init__(out self, id: Int, name: String, active: Bool):
        self.id = id
        self.name = name
        self.active = active

var user = User(id=1, name="Alice", active=True)
var resp = json_response(user)                  # {"id": 1, "name": "Alice", "active": true}

# 列表
var users = List[User]()
users.append(User(id=1, name="Alice", active=True))
users.append(User(id=2, name="Bob", active=False))
var resp = json_response_list(users)            # [{...}, {...}]
```

支持的类型：`Int`、`String`、`Bool`、以及任意嵌套的 `Movable` struct。

## 设置 Cookie

```mojo
from nova.http import Cookie
from nova.http.responses import set_cookie, text

var resp = text("ok")
# 第二个参数是 Cookie 对象 —— 那些属性属于 Cookie，不属于 set_cookie
set_cookie(resp, Cookie("session_id", "abc123", max_age=3600, http_only=True))
```

## 重定向

```mojo
from nova.http.responses import redirect

return redirect("/dashboard", status=302)
```

## 内容协商

根据 `Accept` 请求头自动选择响应格式：

```mojo
from nova.http.responses import negotiate, negotiate_response

def smart_handler(req: NovaRequest) raises -> Response:
    var accept = req.header("Accept")
    return negotiate_response(
        accept,
        json_data='{"users": [...]}',
        html_data="<h1>Users</h1><ul>...</ul>",
        text_data="Alice, Bob",
    )
```

`negotiate(accept_header)` 只返回首选 MIME 类型（三选一）：

| `Accept` | 结果 | 理由 |
|----------|------|------|
| `""` / `*/*` | `application/json` | 没有偏好也不是错，默认值比报错有用 |
| `application/json, text/html` | `application/json` | q 相同时按客户端书写顺序取第一个 |
| `text/html;q=0.9, application/json;q=1.0` | `application/json` | q 高者胜 |
| `application/json;q=0` | `application/json` | 三种全被否决时退回默认，而不是失败 |
| `text/*` | `text/plain` | 历史行为保留 |
| `image/png` | `application/json` | 服务端产不出它要求的类型 |

q 值按**千分数整数**比较（`q=0.5` → `500`），不用浮点：两个看起来相等的偏好不该因为二进制舍入而分出胜负。

需要更细的控制（具体的 q 值、`text/*` vs `*/*` 的特异性、`Accept-Encoding` 的 `q=0` 否决、`Accept-Language` 的 RFC 4647 前缀过滤、ETag 比较、`Range` 解析）直接调用纯函数模块 `nova.http.negotiation`，`negotiate()` 只是它的一个策略封装：

```mojo
from nova.http.negotiation import media_quality, best_language_match, select_encoding

var q = media_quality("text/*;q=0.5, */*;q=1.0", "text/html")   # 500：特异性优先于更高的 q
var enc = select_encoding("gzip;q=0, *", ["gzip", "br"])        # "br"：* 不能复活被否决的编码
var lang = best_language_match("de", ["en", "de-DE"])           # "de-DE"：语言匹配到地区变体
```

## 静态文件服务

通过 `StaticFiles` struct 挂载静态文件目录：

```mojo
from nova.http.static import StaticFiles

app.mount_static("/static", StaticFiles("public/", cache_seconds=3600))
app.mount_static("/assets", StaticFiles("assets/", index="index.html"))
```

支持 30+ MIME 类型自动检测，路径遍历保护（`..` 拒绝返回 403）。

## 模板渲染

Flare 内置模板引擎：

```mojo
from nova.http.template import TemplateRegistry

var tpl = TemplateRegistry()
tpl.add("hello", "Hello, {{ name }}!")
var resp = tpl.render_response("hello", PythonObject({"name": "World"}))
```

Jinja2 集成（需要安装 `jinja2`）：

```mojo
from nova.http.template import TemplateResponse

var ctx = Python.evaluate("lambda: {'title': 'Home', 'items': ['a', 'b']}")()
var resp = TemplateResponse.jinja2("templates/index.html", ctx)
```
