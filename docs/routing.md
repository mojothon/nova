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

# 任意方法 —— 挂 WSGI / ASGI 这类「什么方法都吃」的应用时用
app.any("/legacy", legacy_gateway)    # 任何方法都进这个 handler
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

## 反向路由（url_for）

给路由起个名字，路径就只存在一处——改路由时所有指向它的链接一起跟着改，而不是去全仓库找 `"/users/" + id`：

```mojo
app.get("/users/{id}/posts/{slug}", show_post, name="post")

var p = Dict[String, String]()
p["id"] = "42"
p["slug"] = "hello"
app.url_for("post", p)          # /users/42/posts/hello
```

分组路由的名字在 `include_router` 时一并带入，构建出的 URL 带前缀：

```mojo
var api = app.group("/api")
api.get("/users/{id}", get_user, name="api_user")
app.include_router(api)

app.url_for("api_user", p)      # /api/users/7
```

两点值得留意：

- **值按组件做百分号编码**，RFC 3986 未保留字符之外的全部转义（含 `/`、`?`、`#`、`%`）。所以值不可能改变它所在 URL 的形状：`id` 为 `../admin` 时得到 `/users/..%2Fadmin`，仍然待在自己的段里，不会爬到别处去。
- **多余的值进查询串**，按键排序保证同一个调用永远得到同一个 URL：

```mojo
app.url_for("user", p)          # p 里多了 tab → /users/42?tab=posts
```

名字重复、名字不存在、缺少某个路径参数的值，都会**抛错**而不是拼出一个半截 URL——`/users//posts` 指向的是作者没写过的东西，比拼不出来更糟。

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
4. **具体方法优先于 `app.any` 的通配**：通配只在「按请求方法精确匹配失败」之后才试，所以同一路径上 `app.get` 会盖住 `app.any`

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
