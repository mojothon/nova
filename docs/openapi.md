# OpenAPI 文档

Nova 能从路由表派生 OpenAPI 3.0 接口文档:机器可读的 `GET /openapi.json` 与 Swagger UI 交互页面
`GET /docs`,两者都不用手写描述 —— 但**必须显式开启**。框架不会把没人注册过的路径塞进你的应用。

## 两条开启方式

| 入口 | 挂载发生在 | 规范快照覆盖的路由 |
| --- | --- | --- |
| `app.enable_openapi_docs()` | `run()` 内部,绑定端口之前的最后一刻 | 全部 —— 拍摄时路由都已注册 |
| `app.mount_openapi_docs()` | 调用这行的当下 | 调用**之前**注册的那批 |

先考虑第一个:它在 `run()` 里才生成文档,所以注册顺序不会影响结果。

```mojo
from nova import Nova

def main() raises:
    var app = Nova()
    app.get("/users", list_users)
    app.get("/users/{id}", get_user)

    app.enable_openapi_docs()   # run() 挂载 GET /openapi.json 与 GET /docs
    app.run("127.0.0.1", 8080)
```

启动后访问 `http://127.0.0.1:8080/docs` 即可在浏览器中浏览并调试接口。生成的规范
会走查当前路由 trie:每个已注册路径(method + 路径模板)都会出现在 `paths` 中,并按
路径首段分到 OpenAPI tag(如 `/users/{id}` → `Users`)。

`TestClient` 不经过 `run()`(`TestClient.from_app(app)` 直接取 handler),所以测试里用第二个入口,
并且放在最后一条路由注册之后:

```mojo
var app = Nova()
app.get("/hello", hello)
app.mount_openapi_docs()        # 此刻快照只包含已注册的路由
var client = TestClient.from_app(app)
```

## 为什么默认不开

- **路由表属于应用**:过去默认挂这两条,于是「我没写过的路径出现在我的应用里」。关得掉不等于默认值对 —— 默认值错的时候,每个应用都得先知道有这个坑(见 的 )。
- **代价是真的**:这两条是普通路由,文档快照存在进程级 dict 里 —— 挂上它们,整个应用对
  `python_free()` 变成假(`src/nova/assembly/app_handler.mojo` 的判据只要存在一个普通 handler 就为真),
  而那是 HTTP/3 反应器要不要取 GIL 的依据(2.1 起普通路由可以声明 `python_free=True` 拿回这个判定,前提
  是 hook / 静态挂载 / 自定义异常处理器都没装、装的中间件也都承诺了 `python_free` —— 见 的 )。
  一个调试用的挂载点不该让这类判定默认失守 —— 这是把默认值翻过来的直接原因,两侧都钉在
  `tests/test_python_free_lane.mojo` 末尾两个用例上。

## 控制文档托管

`Nova` 提供四个方法:

- `app.enable_openapi_docs()` / `app.disable_openapi_docs()` — 一对开关,默认已关。前者让 `run()`
  托管这两条路由;后者把它关回去。
- `app.mount_openapi_docs()` — 立即挂载(幂等)。调用前已注册的 `GET /openapi.json` 或 `GET /docs`
  端点会被保留,挂载**不会覆盖**它们——应用自定义的规范/页面优先。
- `app.set_openapi_docs(title, version, description, server_url)` — 定制
  `info` 元数据与 `servers` 入口。`server_url` 缺省为 `http://127.0.0.1:8080`,传入
  非空值即替换默认值。

```mojo
def main() raises:
    var app = Nova()
    app.set_openapi_docs("Todo API", "1.0.0", "任务管理接口")
    app.get("/tasks", list_tasks)
    app.enable_openapi_docs()
    app.run("127.0.0.1", 8080)
```

> **升级提示**:2.0 之前 `run()` 默认托管这两条路由。升级后想保留原位,把代码里那句
> `app.disable_openapi_docs()` 删掉、换成 `app.enable_openapi_docs()` 即可 —— 迁移细节见
> [迁移指南](migration-guide.md)。

## 生成器入口

规范生成器位于 `nova.openapi`：

- `emit_openapi_json(routes, title, version, description="", server_url="", extra_schemes=None)`
  — 从 `RouteDesc` 列表生成完整 JSON 文档。
- `emit_openapi_from_router(router, title, version, description="", server_url="", extra_schemes=None)`
  — 从 `Router` 直接走查生成(轻量推导,无请求/响应体 schema)。
- `swagger_ui_html()` — Swagger UI 页面 HTML(加载 `/openapi.json`)。
- `struct_json_schema[T]()` — 用编译期反射把 struct 字段推导为 JSON-Schema 对象片段。

需要完全手工控制的场景(Nova 托管之外)可自行组合,例如：

```mojo
from nova.openapi import RouteDesc, emit_openapi_json, swagger_ui_html

var routes = List[RouteDesc]()
routes.append(RouteDesc.new("get", "/users", "获取用户列表", "Users"))
routes.append(RouteDesc.new("post", "/users", "创建用户", "Users"))

var spec = emit_openapi_json(routes^, "My API", "1.0.0", "用户管理 API")
```

## 路由描述与认证语义

`RouteDesc.new(method, path, summary, tag)` 构造描述。默认路由需要 Bearer JWT
(`requires_auth=True`,对应文档级 `security: [{"bearerAuth": []}]`);每个路由可精确控制：

- `desc.public()` — 免认证,operation 输出 `security: []`。
- `desc.auth(["apiKeyAuth", "cookieAuth"])` — 把 operation 固定到指定 scheme 名列表,
  按 OpenAPI 规则展开为 OR 语义 `security: [{"apiKeyAuth": []}, {"cookieAuth": []}]`。
  未指定的路由仍继承文档级默认(`bearerAuth`)。
- `SecurityScheme(name, kind)`(kind 为 `http` 或 `apiKey`)— 声明额外的
  `components/securitySchemes` 项;`apiKey` 需再设置 `api_key_in`(`"header"`/`"query"`/`"cookie"`)
  与 `api_key_name`。内建 `bearerAuth` 始终存在,不会被覆盖。

```mojo
from nova.openapi import RouteDesc, SecurityScheme, emit_openapi_json

var public = RouteDesc.new("get", "/health", "健康检查", "System")
public.public()

var admin = RouteDesc.new("get", "/admin/stats", "统计", "Admin")
admin.auth(["apiKeyAuth"])   # 该路由只接受 apiKey

var extra = List[SecurityScheme]()
var key = SecurityScheme(name="apiKeyAuth", kind="apiKey")
key.api_key_in = "header"
key.api_key_name = "X-API-Key"
extra.append(key^)

var spec = emit_openapi_json(
    List[RouteDesc](public^, admin^), "My API", "1.0.0",
    extra_schemes=Optional(extra^),
)
```

## 请求 / 响应体 JSON Schema

手工 `RouteDesc` 两条补 schema 路径：

- `desc.body_schema(fields)` — 用 `nova.validation.field.FieldConfig` 描述请求体字段
  (沿用旧的行为,生成 `requestBody` schema)。
- `desc.set_request_schema(json)` / `desc.set_response_schema(json)` — 直接绑定
  JSON-Schema 片段(会替换 FieldConfig 推导结果)。响应片段绑定后,200 响应不再输出空的
  `{"type":"object"}` 占位。

`struct_json_schema[T]()` 从 struct 字段自动推导对象 schema——String→string、
Int→integer、Float→number、Bool→boolean、`List[T]`→array of items、
`Optional[T]`→可空且不进入 `required`:

```mojo
struct User:
    var name: String
    var age: Int
    var tags: List[String]
    var nickname: Optional[String]

    def __init__(out self, name: String, age: Int):
        self.name = name
        self.age = age
        self.tags = List[String]()
        self.nickname = None

var get = RouteDesc.new("get", "/users/{id}", "获取用户", "Users")
get.set_response_schema(struct_json_schema[User]())
```

## 从 Router 自动推导

`auto_route_descs()`(或 `emit_openapi_from_router`)从路由 trie 自动发现全部路由：

```mojo
var app = Nova()
app.get("/users", list_users)
app.post("/users", create_user)
app.get("/users/{id}", get_user)

var router = app.router.take()
var spec = emit_openapi_from_router(router, "My API", "1.0.0")
```

推导规则：`method`/`path` 取注册原值;`tag` 取路径首段(`/users/{id}` → `Users`)。
**若路由注册时声明了 `schema=`，该 schema 的字段约束会一并生成为 `requestBody`
的 JSON Schema**（校验与文档同源，见下）。其余仍为轻量描述——不做响应体 schema，
也不做路径参数(如 `{id}`)的类型标注。需要响应 schema 深度时请用手工 `RouteDesc` +
`struct_json_schema`,或直接依赖 Nova 的托管入口(便于之后补 metadata)。

### 校验与文档同源（`schema=`）

注册路由时声明请求体 `Schema`，分发器用它做前置校验（失败 422），OpenAPI 自动推导
也会用它生成 `requestBody`——同一份声明，两处消费，不会出现"文档写的和实际校验不一致"：

```mojo
var schema = Schema()
var name = Field.required()
name.min_length(1)
schema.field("name", name)

app.post("/users", create_user, schema=Optional(schema^))

var router = app.router.take()
var spec = emit_openapi_from_router(router, "My API", "1.0.0")
# spec 里 POST /users 带 requestBody，字段约束来自上面这个 schema
```

未声明 `schema=` 的路由保持原样（不产生 `requestBody`），文档契约由手工 `RouteDesc` 决定。

## 当前边界

- 内建认证恒为 Bearer JWT(`bearerAuth`);OAuth2 等流式 scheme 尚未内建,但可通过
  `SecurityScheme(kind="http")` 与 per-route `auth()` 组合表达。
- `struct_json_schema` 反射覆盖标量与 `List`/`Optional`;嵌套 `List[struct]` 的 items
  暂输出空对象,可用 `set_response_schema` / `set_request_schema` 手工片段兜底。
- 自动推导的 `requestBody` 来自路由声明的 `schema=`（若声明）——它描述的是**入参校验**，
  不含响应体；响应契约仍需手工 `RouteDesc` 或 `struct_json_schema`。没有任何声明的路由
  不会凭空出现请求体 schema。
