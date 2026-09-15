# 路由系统

Nova 基于 Arena Segment Trie（基数树）实现高性能路由匹配，支持静态路由、动态路径参数和路由分组。

## 注册路由

```mojo
from nova import Nova
from nova.core.request import NovaRequest
from nova.http.responses import json, text

var app = Nova()

# 基础路由
app.get("/users", list_users)         # GET /users
app.post("/users", create_user)       # POST /users
app.put("/users/{id}", update_user)   # PUT /users/123
app.delete("/users/{id}", delete_user) # DELETE /users/123
app.patch("/users/{id}", patch_user)  # PATCH /users/123
app.options("/users", options_users)  # OPTIONS /users
app.head("/files", head_files)        # HEAD /files
```

## 路径参数

使用 `{param_name}` 语法定义动态路由段，通过 `req.param()` 读取：

```mojo
def get_user(req: NovaRequest) raises -> Response:
    var user_id = req.param("id")   # /users/{id} → "42"
    # 根据 user_id 查询用户...
    return json('{"id": ' + user_id + '}')
```

多个路径参数：

```mojo
app.get("/orgs/{org_id}/users/{user_id}", get_org_user)

def get_org_user(req: NovaRequest) raises -> Response:
    var org_id = req.param("org_id")
    var user_id = req.param("user_id")
    # 查询组织下的用户...
    return json('{"org": ' + org_id + ', "user": ' + user_id + '}')
```

## 查询参数

自动解析 URL 查询字符串：

```mojo
def search_users(req: NovaRequest) raises -> Response:
    # GET /users?name=Alice&limit=10
    var name = req.query("name")     # "Alice"
    var limit = req.query("limit")   # "10"
    return json('{"q": "' + name + '"}')
```

## 路由分组

使用 `RouterGroup` 对相关路由加前缀，类似 Flask 的 Blueprint：

```mojo
var api = app.group("/api/v1")

api.get("/users", list_users)     # → /api/v1/users
api.post("/users", create_user)   # → /api/v1/users
api.get("/health", health)        # → /api/v1/health

# 将分组注册到应用
app.include_router(api)
```

也可以将路由组定义在单独文件中：

```mojo
# nova-demo/src/app/routers/api.mojo
from nova.routing.group import RouterGroup

def register(mut app: Nova) raises:
    var api = app.group("/api/v1")
    api.get("/users", list_users)
    api.post("/users", create_user)
    app.include_router(api)
```

## 动态路由表遍历

`Router.walk_routes()` 可用于自动生成文档、路由列表等场景：

```mojo
var routes = router.walk_routes()
for i in range(len(routes)):
    print(routes[i].method, routes[i].path)
```

## 路由匹配优先级

1. 静态路径优先于动态路径（`/users/new` 优先于 `/users/{id}`）
2. 静态文件挂载点优先于路由（`/static/` 前缀先于路由器匹配）
3. 先注册的路由优先级更高

## 性能特点

- 基于 Arena-based Segment Trie 实现 O(K) 路由匹配（K = URL 段数）
- 支持零拷贝路径解析
- 静态路由与动态路由使用同一数据结构，内存紧凑

## Raw 路由（卸载车道）

除常规路由外，`Nova` 还支持 **raw 路由**：按 `METHOD /path` 精确匹配，不构造 `NovaRequest`、不跑中间件，整条路径纯 Mojo，因此可以放到 worker pthread 上执行，避免慢端点阻塞事件循环。

```mojo
app.raw_get("/heavy", heavy_handler)   # 默认 offload=True
```

raw 路由不支持路径参数，也拿不到 DI、session、ORM 等 Python 侧能力——这些约束是安全卸载的前提。完整说明见[慢端点隔离](slow-endpoints.md)。
