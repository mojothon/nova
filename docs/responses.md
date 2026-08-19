# 响应构建

Nova 提供了丰富的响应构建器，覆盖 JSON、文本、HTML、模板渲染、内容协商等场景。

## 基础响应

```mojo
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
from nova.http.responses import set_cookie

var resp = text("ok")
set_cookie(resp, "session_id", "abc123", max_age=3600, http_only=True)
```

## 重定向

```mojo
from nova.http.responses import redirect

return redirect("/dashboard", status=302)
```

## 内容协商

根据 `Accept` 请求头自动选择响应格式：

```mojo
from nova.http.responses import negotiate_response

def smart_handler(req: NovaRequest) raises -> Response:
    var accept = req.header("Accept")
    var html_body = "<h1>Users</h1><ul>...</ul>"
    var json_body = '{"users": [...]}'
    return negotiate_response(html_body, json_body, accept)
```

`negotiate(accept_header)` 函数本身可用于判断首选 MIME 类型。支持 `application/json`、`text/html`、`text/plain`，质量值 q 按优先级排序。

## 静态文件服务

通过 `StaticFiles` struct 挂载静态文件目录：

```mojo
from nova.http.static import StaticFiles

app.mount_static("/static", StaticFiles("public/", cache_control="max-age=3600"))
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
