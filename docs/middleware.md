# 中间件体系

Nova 的中间件采用洋葱模型（Onion Architecture），请求从外向内穿过所有中间件层，到达核心处理器后再逐层向外返回响应。

## 内置中间件

所有内置中间件位于 `nova.middlewares` 包：

```mojo
from nova.middlewares import (
    CORSMiddleware, LoggerMiddleware, RecoveryMiddleware,
    CompressionMiddleware, RateLimitMiddleware, RequestIDMiddleware,
)
from nova.middlewares.cors import CorsConfig
```

### CORS 中间件

```mojo
# 宽松模式（允许所有来源）
app.add_middleware(CORSMiddleware())

# 自定义配置
var cors_config = CorsConfig()
cors_config.allowed_origins = ["https://example.com"]
cors_config.allowed_methods = ["GET", "POST", "PUT"]
cors_config.allowed_headers = ["Content-Type", "Authorization"]
cors_config.max_age = 86400
app.add_middleware(CORSMiddleware(cors_config))
```

### 日志中间件

```mojo
# 默认日志
app.add_middleware(LoggerMiddleware())

# 自定义前缀
app.add_middleware(LoggerMiddleware(prefix="[MyApp]"))

# 开发模式（详细输出）
app.add_middleware(LoggerMiddleware(level="dev"))
```

### 异常恢复中间件

```mojo
# 捕获 panic → 500（推荐放在最外层）
app.add_middleware(RecoveryMiddleware())

# 包含错误详情（不推荐生产环境）
app.add_middleware(RecoveryMiddleware(include_detail=True))

# 自定义错误消息
app.add_middleware(RecoveryMiddleware(detail="Internal Server Error"))
```

### Problem Details 中间件（RFC 9457）

把 4xx/5xx 响应统一重写为 `application/problem+json`。**可选**——1.0 之后默认错误形状不变，不挂这个中间件就和以前一样。

```mojo
var problems = ProblemDetailsMiddleware()
app.add_middleware(problems.install())      # 必须装早于 Recovery（在外层才能看到它造的 500）
var recovery = RecoveryMiddleware()
app.add_middleware(recovery.install())

# 路径可能带 id / token 时，关掉 instance
var quiet = ProblemDetailsMiddleware(False)
app.add_middleware(quiet.install())
```

- 已是 `problem+json` 的响应原样放行（幂等）；`Retry-After` / `WWW-Authenticate` / `Allow` / `Vary` 保留。
- 原 body 是 JSON 时搬运 `detail` / `error` / `message`（不二次转义）；`{"detail":[...]}` → `errors` 数组成员。
- 手册另见 [异常处理](exception-handling.md#rfc-9457-problemjson可选)。

### 压缩中间件

```mojo
app.add_middleware(CompressionMiddleware())  # gzip
```

### 限流中间件

```mojo
# 每秒 100 请求
app.add_middleware(RateLimitMiddleware(limit=100, window_seconds=1))
```

### 请求 ID 中间件

```mojo
app.add_middleware(RequestIDMiddleware())                  # 生成 X-Request-ID
app.add_middleware(RequestIDMiddleware("X-Correlation-ID")) # 自定义 header
```

## 自定义中间件

```mojo
from nova.core.middleware import MiddlewareHandler, Pipeline

def auth_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    var token = req.header("Authorization")
    if token == "":
        return json('{"error": "unauthorized"}', 401)

    # 调用下一个中间件或最终处理器
    var resp = pipeline.next(req^)
    resp.headers.set("X-Auth-User", "42")
    return resp^

app.add_middleware(MiddlewareHandler(auth_mw))
```

中间件函数签名为 `def(var NovaRequest, Pipeline) raises -> Response`，其中 `Pipeline.next(req)` 将请求传递给内层。

### 带配置的中间件

中间件函数是函数指针，闭包捕获不到任何状态，所以带配置的中间件把配置存进 `sys._nova_mw_configs`。但 key 必须**跟着 handler 走**，不能写进一个按类型命名的全局槽——否则同进程里第二个实例会悄悄改写第一个的（09-16 修掉的正是这个：两个 app 各装一个 `CompressionMiddleware`，谁的阈值生效取决于谁最后安装）。

```mojo
from nova.middlewares._config import _mw_config_get, _mw_config_store, _next_id

def install(mut self) raises -> MiddlewareHandler:
    var key = "mymw_" + String(_next_id())   # 每实例唯一
    _mw_config_store(key, config)
    return MiddlewareHandler(_my_mw_fn, key) # key 交给 handler

def _my_mw_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    var config = _mw_config_get(pipeline.current_config_key())
    ...
```

`pipeline.current_config_key()` 要在调用 `pipeline.next()` **之前**读：pipeline 记的是游标而不是调用栈，一旦进入内层，它报的就是内层的 key。不带配置注册的中间件（`MiddlewareHandler(fn)`）读到空串。

## 中间件执行顺序

中间件按注册顺序从外到内执行，响应从内到外返回：

```
请求 → Middleware 1 → Middleware 2 → ... → Middleware N → Handler
响应 ← Middleware 1 ← Middleware 2 ← ... ← Middleware N ← Handler
```

推荐注册顺序（由外到内）：

1. RecoveryMiddleware（最外层，捕获所有异常）
2. RequestIDMiddleware（请求 ID 注入）
3. LoggerMiddleware（记录请求）
4. CORSMiddleware（CORS 处理）
5. CompressionMiddleware（响应压缩）
6. RateLimitMiddleware（限流）
7. 自定义业务中间件

### 静态挂载也在链内

`app.mount_static()` 不是绕过中间件链的旁路：文件是**洋葱的核心**——在最内层被读取，响应照常一层层穿回外面。于是：

- 压缩、CORS、安全响应头以及任何自定义中间件都会作用在静态响应上；
- 中间件也可以在文件被打开**之前**就作答（鉴权 401、限流 429、CORS preflight），此时磁盘根本不会被碰。

```mojo
app.mount_static("/static", StaticFiles("public/"))   # 默认 middleware=True
```

热点目录可以显式退出——省掉每请求的 `NovaRequest` 包装和整条链的开销，代价是拿不到上面这些能力（响应只经过 `after_request` 钩子）：

```mojo
app.mount_static("/static", StaticFiles("public/"), middleware=False)
```

没有注册任何中间件的应用自动走这条快路径，行为与退出前完全一致。

## 中间件链中断

中间件可以通过直接返回响应来中断请求链（跳过内层中间件和 handler）：

```mojo
def cache_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    var cached = check_cache(req.url)
    if cached is not None:
        return cached                         # 直接返回缓存，跳过内层
    var resp = pipeline.next(req^)            # 继续执行内层
    store_cache(req.url, resp)
    return resp^
```
