# 请求处理

`NovaRequest` 封装了 HTTP 请求的全部信息，包括方法、URL、路径参数、查询参数、请求头、请求体和 Form/Multipart 数据。

## 基础属性

```mojo
from nova.core.request import NovaRequest

def handler(req: NovaRequest) raises -> Response:
    var method = req.method          # "GET", "POST", ...
    var url = req.url                # "/users/42?name=Alice"
    var body = req.body              # List[UInt8] 原始请求体
    return text("ok")
```

## 路径参数

通过 `req.param()` 读取动态路由段：

```mojo
# 路由: /users/{id}/posts/{post_id}
def get_post(req: NovaRequest) raises -> Response:
    var uid = req.param("id")           # "42"
    var pid = req.param("post_id")      # "7"
    var all = req.path_params           # Dict[String, String]
    return json('{"user": ' + uid + ', "post": ' + pid + '}')
```

## 查询参数

通过 `req.query()` 读取 URL 查询字符串：

```mojo
# GET /search?q=mojo&page=2&limit=20
def search(req: NovaRequest) raises -> Response:
    var q = req.query("q")               # "mojo"
    var page = req.query("page")         # "2"
    var all = req.query_params           # Dict[String, String]
    return json('{"q": "' + q + '"}')
```

## 请求头

```mojo
def handler(req: NovaRequest) raises -> Response:
    var ct = req.header("Content-Type")  # "application/json"
    var auth = req.header("Authorization")
    var all = req.headers                # Dict[String, String]

    # 大小写不敏感的查找
    var ct2 = req.header("content-type") # 同样返回 "application/json"
    return text("ok")
```

## 请求体

```mojo
def handler(req: NovaRequest) raises -> Response:
    # 原始字节
    var raw = req.body                   # List[UInt8]

    # 转换为字符串
    var text_body = ""
    for b in raw:
        text_body += chr(Int(b))

    return json('{"received": ' + String(len(raw)) + '}')
```

## Form 数据

解析 `application/x-www-form-urlencoded` 表单数据：

```mojo
def login(req: NovaRequest) raises -> Response:
    var username = req.form("username")
    var password = req.form("password")
    return json('{"user": "' + username + '"}')
```

## Multipart 文件上传

```mojo
def upload(req: NovaRequest) raises -> Response:
    var file_data = req.multipart("file")     # 文件字节
    var filename = req.multipart("filename")  # 原始文件名
    return json('{"name": "' + filename + '", "size": ' + String(len(file_data)) + '}')
```

## 请求级状态

`req.state` 是一个请求级上下文字典，中间件可以在其中存储数据供后续 handler 使用：

```mojo
# 在中间件中
req.state["user_id"] = "42"
req.state["tenant"] = "acme"

# 在 handler 中
var uid = req.state.get("user_id", "")
```

## 请求级 DI 覆盖

```mojo
# 在中间件或测试中覆盖依赖
req.di_override("db_connection", mock_conn)
req.di_override("cache", test_cache)
```

## 请求体大小限制

通过 `app.set_max_body_size()` 限制请求体大小，超限返回 413：

```mojo
var app = Nova()
app.set_max_body_size(10 * 1024 * 1024)  # 10 MB
```
