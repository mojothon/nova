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
from nova.http import HeaderMap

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

## 传输层测试客户端（TransportClient）

`TestClient` 把接缝放在**应用层**：合成一个 `Request` 直接调 handler。它跑得到中间件链，
但接缝以下的东西——报文分帧、头解析、keep-alive、服务端 idle/write 超时、背压——一行都没执行。
这些不是"慢一点"的问题，是**根本测不到**。

`TransportClient` 把接缝下移到 httpx `MockTransport` 所在的位置——套接字：
`from_app()` 用与生产完全相同的 handler 组合 fork 出一个真实 reactor 子进程，
之后每个请求都是手写的 HTTP/1.1 字节写进真实的 loopback 连接，再从回包里把状态和分帧解析回来。

```mojo
var client = TransportClient.from_app(app)
var resp = client.get("/hello")

assert_eq(resp.status, 200)
assert_eq(resp.text(), "world")
client.close()   # 收掉子进程
```

两个只为测试准备的把手：

- **超时**：每次请求都带套接字级收发超时（`timeout_ms`），卡住的路由会**失败**而不是挂住 CI；
  想测服务端自己的定时器就传 `idle_timeout_ms` / `write_timeout_ms`（传小一点，例如 150）。
- **event hooks**：`on_request` / `on_response` 的回调分别在"序列化之前"和"解析之后"看到
  请求与响应——挂 token、盖 trace id、断言即将发出去的内容都在这。钩子是**接管再交还**
  （与 Nova 其他 hook 一致），所以它也能改写请求。

```mojo
def stamp(var req: WireRequest) raises -> WireRequest:
    req.set_header("Authorization", "Bearer test-token")
    return req^

client.on_request(RequestEventHook(stamp))
```

钩子无法捕获外部变量，因此客户端自己记账：`client.request_log`（`"GET /path"`）与
`client.response_log`（状态码序列），断言从这两个列表读，不用闭包。

`trace=True` 会把每次交互打印出来，但先过 `nova.security.redact`：
凭据打印成 `[secret, N bytes]`，调一次 debug 不该意味着之后要把所有 token 轮换一遍。

客户端知道自己问的是什么方法：`HEAD` 的回包按 RFC 9110 §9.3.2 结束于头块，它通告的
`Content-Length` 是等价 GET 会发的长度、不是本次要收的字节数。所以 `client.head("/x")`
立刻返回，`resp.body` 为空而 `resp.header("Content-Length")` 仍是可用的资源长度——
一个照字节数去读的客户端会把每次 HEAD 都耗到套接字超时。

> 迁移契约：`TransportClient.from_app()` 与 `TestClient.from_app()` 用的是同一个
> `handler_from_app()`，cookie jar 也是同一份实现，所以断言可以原样搬过去——
> `tests/test_transport_client.mojo` 里有一个用例专门钉住"两种传输答案必须一致"。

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

单个测试文件:

```bash
pixi run test-sse                                        # 推荐：pixi 任务(test-* 共 61 个,都走 AOT runner;2026-09-28 清点)
bash tests/run_tests.sh --only test_testclient.mojo      # 推荐：同一个 AOT runner,直接指定文件名
pixi run mojo run -I src tests/test_testclient.mojo      # 仅调试：裸 JIT 单文件,慢且可能偶发失败
```

> 日常与提 PR 前用前两条；裸 JIT 只适合临时看一个文件，别把它当稳定门禁。

完整测试套件:

```bash
pixi run test
```

`pixi run test` 就是 `bash tests/run_tests.sh`。它把两件事分开了:**先并行预编译全部
用例,再按序执行**。编译产物留在 `.cache/nova-tests/`(以及脚本里原本指定的
`/tmp/nova_*` 路径),下一轮只要依赖没变就直接跑上次的二进制:

| 场景 | 命令 |
|------|--------|
| 全量 | `pixi run test` |
| 只跑提到某个文件的段落 | `pixi run test --only test_sse.mojo` |
| 只看选中了哪些段落(不执行) | `pixi run test --list --only sse` |
| 列出全部段落 | `pixi run test --list` |
| 跳过需要起来真实服务的段落 | `pixi run test --no-api` |
| 调整编译并行度(默认 4) | `pixi run test --jobs 8` |
| 丢弃所有编译产物后重建 | `pixi run test --clean` |

新鲜度判定:测试文件本身,或任一 `src/**/*.mojo` 比产物新,就重建。tests/ 之间
不互相 import,所以**改一个测试只重建那一个**;动到 `src/` 则必然全部重建(并行)。
同理,第一次跑是全钱,第二次起就只付执行时间。

`--only` 一段都没匹配到时 runner 会如实 **exit 3**,而不是拿「0 passed / ALL TESTS PASSED」
糊过去 —— 写错文件名的 `pixi run test-<x>` 会当场暴露。

两个调试入口:

- 缓存下来的二进制就在 `.cache/nova-tests/<文件名去掉 .mojo>`,可以自己重跑 ——
  记得带上 `LD_LIBRARY_PATH="$PWD/.pixi/envs/default/lib"`(runner 就是这么跑的)。
- 编译失败的完整日志在 `<产物>.buildlog`,runner 会把它摊到 stderr 再 exit 3;
  不必事后用 `--clean` 复现一遍。
