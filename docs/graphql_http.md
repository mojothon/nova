# GraphQL over HTTP（`nova.graphql.http`）

Nova 的 GraphQL 核心层（`nova.graphql`）提供 schema 定义、类型系统、resolver 注册与查询执行（含 introspection 与 SDL 输出）。0.9.0 起，`GraphQLHandler` 把 schema 挂载为标准的 GraphQL-over-HTTP 端点：`POST /graphql`，请求体为 JSON，响应遵循 `{"data": ..., "errors": [...]}` 结构。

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

## 请求格式

`GraphQLHandler` 遵循 GraphQL-over-HTTP 请求约定，JSON body 支持三个字段：

- `query`（必填）：GraphQL 文档字符串。
- `operationName`（可选）：当文档含多个操作时选择执行哪一个；缺省执行第一个操作。
- `variables`（可选）：透传给 resolver 的变量字典（经 context 的 `variables` 键访问）。

```json
{
  "query": "query A { hello { name } } query B { user { id } }",
  "operationName": "B"
}
```

## 响应与错误

- 成功（含执行期错误）返回 **200**，响应体为 `{"data": ..., "errors": [...]}`。未知字段等执行错误不会导致 HTTP 状态码变化，错误列表位于 `errors` 数组（与 GraphQL 规范一致）。
- **400**：空请求体（`Empty request body`）、非 JSON body（`Invalid JSON body`）、缺少 `query` 字段（`Missing 'query' field`）。
- Mutation：文档使用 `mutation` 操作类型时走 `schema.mutation(...)` 注册的字段。

```mojo
# 未知字段 → 200 + errors
{"data": null, "errors": [{"message": "Unknown field: nope"}]}
```

## 实现说明

挂载遵循与 `nova.devtools` 相同的模式：`GraphQLHandler` 构造时调用 `schema.export_state()` 把 schema 的 Python-backed 集合（types / query_fields / mutation_fields / resolvers / enums / inputs）快照进 `sys._nova_graphql` 槽位；路由 handler 是模块级 thin 闭包，每次请求从槽位读取快照并恢复 schema（Python 对象按引用共享，天然保持 live）。因此 route handler 无需捕获 schema 值，多请求间状态一致。

`GraphQLSchema.export_state()` / `from_state()` 是公开 API，可用于其它自定义挂载场景（如 WebSocket 内嵌 GraphQL 执行）。

## 完整能力矩阵

| 能力 | API | 说明 |
|------|-----|------|
| 类型注册 | `object_type` / `enum_type` / `input_type` | Object / Enum / Input 类型 |
| Query 字段 | `query(name, type, resolver)` | 顶层查询 |
| Mutation 字段 | `mutation(name, type, resolver)` | 顶层变更 |
| 字段 resolver | `resolver(type, field, fn)` | 嵌套字段解析 |
| 执行 | `execute` / `execute_operation` | 首个操作 / 具名操作 |
| 自省 | `__schema` / `__typename` | 运行时内省 |
| SDL | `to_sdl()` | 输出 schema 定义 |
| HTTP 挂载 | `GraphQLHandler.register_routes(app)` | POST /graphql |
