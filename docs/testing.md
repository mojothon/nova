# 测试客户端

Nova 提供进程内的 `TestClient`，无需启动真实 TCP 服务器即可测试完整的请求响应流程。

## 快速开始

```mojo
from nova import Nova
from nova.testing.client import TestClient, body_text

def hello(req: NovaRequest) raises -> Response:
    return text("Hello, World!")

var app = Nova()
app.get("/hello", hello)

var client = TestClient.from_app(app)
var resp = client.get("/hello")

print(resp.status)             # 200
print(body_text(resp))         # "Hello, World!"
```

## HTTP 方法

```mojo
var client = TestClient.from_app(app)

# GET
var resp = client.get("/users")

# POST
var resp = client.post("/users")

# PUT
var resp = client.put("/users/1")

# DELETE
var resp = client.delete("/users/1")

# PATCH
var resp = client.patch("/users/1")

# HEAD
var resp = client.head("/files")

# OPTIONS
var resp = client.options("/users")
```

## 自定义请求头

```mojo
from flare.http import HeaderMap

var headers = HeaderMap()
headers.add("Authorization", "Bearer token123")
headers.add("X-Custom", "value")

var resp = client.get("/protected", headers^)
```

## 自定义请求体

```mojo
var body: List[UInt8]
for b in '{"name": "Alice"}'.as_bytes():
    body.append(b)

var resp = client.post("/users", body^)
```

## 响应辅助函数

```mojo
from nova.testing.client import body_text, body_json, body_lines

var resp = client.get("/users")

var text = body_text(resp)        # "Hello, World!"
var json_obj = body_json(resp)    # Python JSON 对象
var lines = body_lines(resp)      # List[String] 按行分割
```

## 测试中间件管道

TestClient 完整覆盖中间件管道，验证洋葱模型：

```mojo
def mw_a(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    var resp = pipeline.next(req^)
    resp.headers.set("X-A", "1")
    return resp^

def mw_b(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    var resp = pipeline.next(req^)
    resp.headers.set("X-B", "2")
    return resp^

app.add_middleware(MiddlewareHandler(mw_a))
app.add_middleware(MiddlewareHandler(mw_b))

var client = TestClient.from_app(app)
var resp = client.get("/data")

assert_eq(resp.headers.get("X-A"), "1")
assert_eq(resp.headers.get("X-B"), "2")
```

## 测试异常处理

```mojo
def crash_handler(req: NovaRequest) raises -> Response:
    http_exception(404, "Not found")
    return text("unreachable")

app.get("/crash", crash_handler)

var client = TestClient.from_app(app)
var resp = client.get("/crash")

assert_eq(resp.status, 404)
```

## Assertion 工具

```mojo
def assert_eq(v1: Int, v2: Int, msg: String = "") raises:
    if v1 != v2:
        raise Error("expected " + String(v1) + " got " + String(v2) + " — " + msg)

def assert_eq(v1: String, v2: String, msg: String = "") raises:
    if v1 != v2:
        raise Error("expected '" + v1 + "' got '" + v2 + "' — " + msg)

def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("FAIL: " + msg)
```

## 运行测试

```bash
# 单个测试文件
pixi run mojo run -I src tests/test_testclient.mojo

# 完整测试套件
bash tests/run_tests.sh
```
