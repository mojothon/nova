# OpenAPI 文档

Nova 支持从路由自动生成 OpenAPI 3.0 规范文档，无需手动编写路由描述。

## 手动生成 OpenAPI

```mojo
from nova.openapi.gen import RouteDesc, emit_openapi_json

var routes = List[RouteDesc]()
routes.append(RouteDesc(
    method="GET",
    path="/users",
    summary="获取用户列表",
    tag="Users",
    response_model="User",
    auth_required=True,
    request_body=Optional.none(),
))
routes.append(RouteDesc(
    method="POST",
    path="/users",
    summary="创建用户",
    tag="Users",
    response_model="User",
    auth_required=True,
    request_body=Optional[String]("CreateUserRequest"),
))

var spec = emit_openapi_json(
    routes^, "My API", "1.0.0", "用户管理 API",
    auth_header="Authorization",
)
```

## 自动路由推导

使用 `auto_route_descs()` 从路由 trie 自动发现所有路由：

```mojo
from nova.openapi.gen import auto_route_descs, emit_openapi_from_router

var app = Nova()
app.get("/users", list_users)
app.post("/users", create_user)
app.get("/users/{id}", get_user)
app.get("/health", health)

# 从 Router 自动推导路由描述
var router = app.router.take()
var descs = auto_route_descs(router)   # 自动发现 4 条路由

# 生成 OpenAPI JSON
var spec = emit_openapi_from_router(
    router, "My API", "1.0.0", "API 描述"
)
```

自动推导规则：
- `method`：从路由注册的 HTTP 方法获取
- `path`：原始路由路径（如 `/users/{id}`）
- `tag`：从路径首段生成（`/users/{id}` → `Users`）

## 未包含的功能

目前 OpenAPI 生成基于已知的 `RouteDesc`，以下功能有待后续版本增强：

- 请求体 JSON Schema 自动推导（从 struct 字段类型）
- 响应模型字段级别的 schema 描述
- Security scheme 的完整文档（OAuth2、API Key 等流水线）
- Path 参数的类型定义（如 `{id}` → integer）

## 在应用中使用

```mojo
def main() raises:
    var app = Nova()

    # 注册业务路由
    app.get("/api/users", list_users)
    app.post("/api/users", create_user)

    # 注册 OpenAPI 文档路由
    app.get("/openapi.json", openapi_handler)

    app.run(port=8080)
```
