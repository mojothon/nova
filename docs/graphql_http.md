# GraphQL over HTTP（`nova.graphql.http`）

Nova 的 GraphQL 核心层（`nova.graphql`）提供 schema 定义、类型系统、resolver 注册与查询执行（含 introspection 与 SDL 输出）。0.9.0 起，`GraphQLHandler` 把 schema 挂载为标准的 GraphQL-over-HTTP 端点：`POST /graphql`，请求体为 JSON。query/mutation 响应遵循 `{"data": ..., "errors": [...]}` 结构；subscription 文档则开启 `text/event-stream` 长连接（轮询模型，见「Subscription（SSE 轮询流）」）。

## 快速开始

```mojo
from nova.graphql import GraphQLSchema, GraphQLHandler
from nova.app import Nova

# 1. 定义 schema（类型 + resolver）
var resolver = Python.evaluate("lambda args, ctx: {'name': 'World'}")
var schema = GraphQLSchema("HelloSchema")
schema.object_type("Hello", Python.evaluate("lambda: []")())
schema.query("hello", "Hello", resolver)

# 2. 挂载到应用
var app = Nova()
var gql = GraphQLHandler(schema^)
gql.register_routes(app)          # 默认 POST /graphql
# gql.register_routes(app, path="/api/gql")   # 自定义路径
```

之后对 `POST /graphql` 发送：

```json
{"query": "{ hello { name } }"}
```

响应：

```json
{"data": {"hello": {"name": "World"}}, "errors": []}
```

## Resolver 返回值契约

`schema.query()` / `schema.mutation()` / `schema.resolver()` 注册的 resolver 是 Python callable，**返回该字段的数据**：

- **首选（2.0 起）**：返回一个 JSON 文档的**字符串** —— `'{"name": "ada"}'`、`'[1, 2]'`、`'42'`、`None` 表示 null。执行器 `loads` 一次就把它变成要带出去的值，这条路径上没有任何 Python 序列化器。
- **仍然支持（1.x 形状）**：返回一个 Python dict / list / 标量，经 Python `json.dumps` 转换，结果相同但更慢。
- 一个**不是** JSON 文档的字符串就是它自身的字符串值（`return "Ada Lovelace"` —— 1.x 里 scalar resolver 就是这个写法）。

嵌套的类型级 resolver 拿到的 `source_value` 仍是 Python 对象（resolver 是 Python 写的），这是这条路上唯一一处必然的跨界往返。

## 请求格式

`GraphQLHandler` 遵循 GraphQL-over-HTTP 请求约定，JSON body 支持三个字段：

- `query`（必填）：GraphQL 文档字符串。
- `operationName`（可选）：当文档含多个操作时选择执行哪一个；缺省执行第一个操作。
- `variables`（可选）：变量字典，运行时按名字替换文档里的 `$var` 引用（经 context 的 `variables` 键访问）。

```json
{
  "query": "query A { hello { name } } query B { user { id } }",
  "operationName": "B"
}
```

## 查询语言支持

执行引擎是自研递归下降解析器，支持的文档语法：

- 嵌套 selection set、字段参数（顶层与嵌套字段参数都会传给 resolver）。
- **Variables**：`query ($id: Int) { user(id: $id) { name } }` 配合请求体里的 `variables: {"id": 5}`；缺失的变量解析为 `null`。
- **Fragments**：具名片段（`...Frag`，`fragment Frag on Type { ... }`）与内联片段（`... on Type { ... }`）；片段可循环展开保护。执行前对整棵选择树做静态收集：片段的 `on Type` 类型条件与当前对象类型**匹配才并入**（对象类型链由 schema 字段声明类型推导），不匹配的整组丢弃。本引擎不建模 interface/union 的实现关系，因此条件只在类型完全相等时匹配——这是有意的务实边界。
- **Directives**：内置 `@skip(if: ...)` / `@include(if: ...)`，`if` 参数支持变量或字面量；作用于字段、片段展开的整组字段。另支持注册**自定义 directive**（见下）。

```json
{
  "query": "query Q($id: Int!, $withName: Boolean!) { user(id: $id) { id name @include(if: $withName) } }",
  "variables": {"id": 9, "withName": true}
}
```

**自定义 directive**：`schema.directive(name, locations, handler)` 注册运行时 handler（Python callable `(args, context)`），`locations` 是允许挂载的位置（`"FIELD"` / `"FRAGMENT_SPREAD"` / `"INLINE_FRAGMENT"`，空列表表示任意位置；`"QUERY"` / `"MUTATION"` 根字段按 `FIELD` 处理）。handler 收到解析后的参数（`$variables` 已替换）与执行 context，返回真值即丢弃该节点——挂到片段展开处会连同展开字段整组生效。`@skip` / `@include` 保持内置；既非内置又未注册的 directive 名是校验错误。

```mojo
schema.directive(
    "auth",
    Python.evaluate("lambda: ['FIELD']")(),
    Python.evaluate("lambda args, ctx: args.get('role') != ctx.get('role')"),
)
# 查询 { users @auth(role: "admin") { name } }
# → context.role == "admin" 时保留 users，否则 users 整组被丢弃
```

### 批量装载（DataLoader，两阶段批执行）

消除嵌套列表的 N+1：当父 resolver 返回整层父对象（如 `users` 返回若干 user dict）而子字段（如 `posts`）不在父 dict 里时，若逐父对象单独解析会造成每父对象一次查询。`schema.batch_loader(type_name, field_name, key_field, loader)` 把该字段注册为批量装载：执行器在**进入每一层对象时先收集**该层所有父对象的 `key_field` 值（去重），**一次调用** loader `(keys, context) -> {key: value}`，再把结果按 key 回填给各父对象，随后照常走嵌套选择过滤与字段级 resolver。父对象已自带该字段时跳过装载（原值优先）；loader 结果缺某 key 则该父对象字段缺席；loader 抛异常视为整批无值（字段整层缺席，不产生执行错误）。

`field_name` 必须先经 `schema.object_type` 声明（schema 需要它做字段校验与子选择类型推导）：

```mojo
schema.batch_loader(
    "User",                # 父对象类型名
    "posts",               # 需要批量装载的字段（须已在 User 中声明）
    "id",                  # 从父对象取装载键的字段
    Python.evaluate(
        "lambda keys, ctx: {u: _load_posts(u) for u in keys}"
    ),                     # 一次拿到全部 key；返回 {key: 值}
)
# 查询 { users { id posts { title } } } → loader 仅调用一次
```

实现要点：执行器对 `_filter_data` 每层先跑层收集（`_resolve_layer_batch`），相同 key 跨层去重；装载结果与常规过滤路径（类型级 resolver、子选择递归）正交叠加。两阶段设计只作用于 query/mutation 执行，subscription 不重跑选择集（见下文边界）。

## 校验语义

执行前（静态收集阶段，见 `nova.graphql.types` 模块 doc）对选择树做校验，任何一条失败即返回 `{"data": null, "errors": [...]}`、不执行查询（与规范一致）：

- 嵌套字段名：当对象类型已注册且**声明了非空字段列表**时，字段名必须存在（否则 `Unknown field: X`）；以空字段列表注册的对象视为透传数据对象，不校验字段名。
- fragment：未定义（`Unknown fragment`）、片段类型条件引用未注册类型（`Unknown fragment type`）。
- scalar 子选择：给 String/Int/Float/Boolean/ID 字段挂子选择集报 `cannot have sub-selections`。
- directive：未注册名（`Unknown directive: @x`）与错位挂载（`not allowed on '<location>'`）。

执行期错误（如 resolver 抛异常）仍返回 **200** 与部分 data。

## 响应与错误

- 成功（含执行期错误）返回 **200**，响应体为 `{"data": ..., "errors": [...]}`。执行期错误不会导致 HTTP 状态码变化，错误列表位于 `errors` 数组（与 GraphQL 规范一致）。
- **400**：空请求体（`Empty request body`）、非 JSON body（`Invalid JSON body`）、缺少 `query` 字段（`Missing 'query' field`）。
- Mutation：文档使用 `mutation` 操作类型时走 `schema.mutation(...)` 注册的字段。

```mojo
# 静态校验失败 → data 为 null
{"data": null, "errors": [{"message": "Unknown field: nope"}]}
```

`errors` 的每个元素都是对象：`{"message": ...}`，字段级失败另带 `path`（如 `{"message": "Resolver error for field: boom", "path": ["boom"]}`）。2.0 之前引擎在 schema 路径上直接拼裸字符串，而 HTTP 层的 400 与 SSE 的 error 帧用的是对象——三种形状描述同一件事，文档里写的是裸字符串那个；V2-14 统一成规范要的对象。响应体现在由 `json.Value` 渲染，分隔符是紧凑的（无空格）；按字节比对 `": "` 的代码要改成解析后比较。

## Subscription（SSE 轮询流）

`subscription` 操作经同一 `POST /graphql` 端点处理，但响应不是一次性 JSON，而是长连接 `text/event-stream`（`Cache-Control: no-cache`）：注册的订阅字段被周期性轮询，每次轮询产出一帧或多帧，流结束前发 `complete` 帧。query/mutation 文档照旧走一次性 JSON 路径——同一端点服务全部三种操作，路由按文档静态判断。

### 注册与 poller 契约

`schema.subscription(name, return_type, poller)` 注册根订阅字段，`poller` 是 Python callable：

```
poller(args, context, cursor) -> None | [...events] | {"events": [...], "cursor": ...}
```

- 返回 `None` → 正常结束（随后发 `complete` 帧）。
- 返回事件列表或 `{"events": [...]}` → 每个事件发一帧；`cursor` 键由 poller 自维护（`None` 起、逐轮回喂），实现可续增量拉取。
- 事件可为裸值（默认 `event:` 名 = 字段名）或 dict（`{"event": "...", "data": ...}` 覆盖默认）。
- poller 抛异常 → 发 `event: error` 帧（payload `{"message": ...}`）后结束。

帧格式为 `event: <name>\ndata: <json>\n\n`；结束帧 `event: complete`（payload `"complete"`）。空闲期由后台 producer 输出空行 keep-alive 维持连接。

### 挂载与调优

```mojo
var gql = GraphQLHandler(schema^, subscription_poll_ms=1000, subscription_max_ms=0)
```

- `subscription_poll_ms`：轮询间隔（毫秒，默认 1000）。
- `subscription_max_ms`：服务端生命周期上限（毫秒，默认 `0` = 无限期，至 poller 返回 `None`/抛错/客户端断连为止）。反向代理有 idle 限制时建议设有限值——流在 deadline 到达后正常发 `complete` 收尾。

### 单操作 / 单根字段限制

`subscribe` 在请求到达时做静态收集并校验（不经执行），失败返回 200 JSON `{"data": null, "errors": [...]}`、不开流：

- 单根字段：一个 subscription 文档只能选一个根字段，多余报 `Subscription must select exactly one top-level field`（与 GraphQL 规范一致）。
- 匿名多操作：文档含多个操作且未提供 `operationName` 时报 `Must provide operation name if query contains multiple operations`。
- 字段名、类型条件、directive、变量等校验与 query/mutation 同层（未知字段报 `Unknown field: X`）。

### 断连清理与流边界

流式通道复用 `nova.http.streaming.background_stream_response`：有界队列 + daemon producer 线程，`put_timeout_s=0.5`。消费者断连后队列填满，producer 的下一次 `put` 于 0.5 秒内抛 `queue.Full` 并静默结束线程（不泄漏、无 traceback）；配合 `subscription_max_ms` 上限可保证流在任一断连场景下都有界收尾。

**边界声明**：订阅是「轮询器自组装 payload」——每个事件由 poller 直接返回，不解析顶层字段的嵌套选择集、不经执行器重跑（两阶段 DataLoader 批执行只作用于 query/mutation；选择集只用于静态校验与默认 `event:` 名）。需要复杂响应形状时由 poller 自行组装。

## 实现说明

挂载遵循与 `nova.devtools` 相同的模式：`GraphQLHandler` 构造时调用 `schema.export_state()` 把 schema 的 Python-backed 集合（types / query_fields / mutation_fields / subscription_fields / resolvers / batch_loaders / enums / inputs / custom_directives）快照进 `sys._nova_graphql` 槽位；路由 handler 是模块级 thin 闭包，每次请求从槽位读取快照并恢复 schema（Python 对象按引用共享，天然保持 live）。因此 route handler 无需捕获 schema 值，多请求间状态一致。SSE 订阅的 Python 轮询运行时以 `exec` 构建并缓存于 `sys._nova_graphql_sub`，挂载调参（poll/max）经 `sys._nova_graphql_http` 槽位随 `register_routes` 写入。

`GraphQLSchema.export_state()` / `from_state()` 是公开 API，可用于其它自定义挂载场景（如 WebSocket 内嵌 GraphQL 执行）。

## 完整能力矩阵

| 能力 | API | 说明 |
|------|-----|------|
| 类型注册 | `object_type` / `enum_type` / `input_type` | Object / Enum / Input 类型 |
| Query 字段 | `query(name, type, resolver)` | 顶层查询 |
| Mutation 字段 | `mutation(name, type, resolver)` | 顶层变更 |
| Subscription 字段 | `subscription(name, type, poller)` | 顶层订阅（poller 轮询驱动） |
| 订阅准备 | `subscribe(query, op, context)` | 静态收集：ok / not_subscription / error 三形 |
| 字段 resolver | `resolver(type, field, fn)` | 嵌套字段解析 |
| 批量装载 | `batch_loader(type, field, key_field, loader)` | 两阶段批执行(DataLoader)消除 N+1 |
| 执行 | `execute` / `execute_operation` | 首个操作 / 具名操作 |
| 自省 | `__schema` / `__typename` | 运行时内省 |
| SDL | `to_sdl()` | 输出 schema 定义 |
| HTTP 挂载 | `GraphQLHandler.register_routes(app)` | POST /graphql：query/mutation 一次性 JSON；subscription 开 SSE 流 |
