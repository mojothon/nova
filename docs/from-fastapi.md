# 从 FastAPI 迁移到 Nova

Nova 的卖点是「FastAPI 的开发体验 + 系统级语言的运行性能」。这份指南面向已经熟悉 FastAPI 的 Python 开发者：把你会的概念一一映射到 Nova，并标明**哪些不能照搬**。本文所有 Mojo 代码均已实际编译通过。

## 心智模型对照

| FastAPI | Nova | 差异要点 |
|---|---|---|
| `app = FastAPI()` | `var app = Nova()` | Mojo 用 `var` 声明可变变量；`Nova` 是 `Movable` |
| `@app.get("/x")` 装饰函数 | `app.get("/x", handler)` | 路由是**运行时注册**，没有装饰器语法 |
| `async def handler(...)` | `def handler(req: NovaRequest) raises -> Response` | Mojo 当前无语言级 `async/await`；并发靠多 worker / flare 事件循环 / 异步 ORM |
| 参数自动注入（`id: int`, `q: str = None`） | `req.param("id")` / `req.query("q")` | 参数从请求对象显式读取，类型都是 `String`，自己转换 |
| Pydantic 模型 + 自动校验 | `Schema` + `Field` 显式声明 | 校验规则手写；失败响应同为 422 FastAPI 风格 |
| `Depends(...)` 依赖注入 | `app.di()` + `req.di["key"]` | 单例存值、作用域存无参工厂；见 [依赖注入](di.md) |
| `JSONResponse` / `PlainTextResponse` | `json(...)` / `text(...)` | 都从 `nova.http.responses` 或顶层 `nova` 导入 |
| `uvicorn main:app --workers 4` | `app.run(port=8080)` / 编译产物 `--workers 4` | 见 [多 Worker 模型](worker.md) |
| `TestClient(app)` | [测试客户端](testing.md) | 见对应文档 |
| `uvicorn` 的 `reload=True` | `nova serve --reload`（CLI，需 wrapper，见 [部署指南](deployment.md)） | CLI 当前未装成 pixi task |

## 一个最小对照

下面是同一组端点在两边的写法。左边是 FastAPI，右边是 Nova：

```python
# FastAPI
from fastapi import FastAPI

app = FastAPI()

@app.get("/items/{item_id}")
def read_item(item_id: int, q: str = None):
    return {"item_id": item_id, "q": q}
```

对应的 Nova（已实测编译通过）：

```mojo
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json


def read_item(req: NovaRequest) raises -> Response:
    # 与 FastAPI 不同：路径/查询参数都是 String，自己转换
    var item_id = req.param("item_id")
    var q = req.query("q")
    return json('{"item_id":"' + item_id + '","q":"' + q + '"}')


def main() raises:
    var app = Nova()
    app.get("/items/{item_id}", read_item)
    app.run(port=8080)
```

运行方式（注意与 `uvicorn` 的区别）：

```bash
# 开发：JIT，改代码后重跑即可
pixi run mojo run -I src main.mojo

# 生产：编译成二进制再跑
pixi run mojo build -I src main.mojo -o app
./app --workers 4
```

## 请求体校验：Pydantic → Schema

FastAPI 靠函数签名 + Pydantic 模型自动生成校验。Nova 用 `Field` 描述约束、`Schema` 收起来，在**注册路由时**通过 `schema=` 交给分发器：校验失败自动返回 422，成功则把字段值注入 `req.validated`——handler 里不再有 `validate` / `is_ok` / `unwrap` 样板代码。

```mojo
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json
from nova import Schema, Field


def item_schema() raises -> Schema:
    var schema = Schema()
    var name = Field.required()
    name.min_length(1)
    name.max_length(32)
    schema.field("name", name)
    return schema^


def create_item(req: NovaRequest) raises -> Response:
    # 分发器已校验并注入，直接读即可
    return json('{"name":"' + req.validated["name"] + '"}')


def main() raises:
    var app = Nova()
    app.post("/items", create_item, schema=item_schema())
    app.run(port=8080)
```

对照 FastAPI：

```python
from pydantic import BaseModel, Field

class Item(BaseModel):
    name: str = Field(min_length=1, max_length=32)

@app.post("/items")
def create(item: Item):
    return {"name": item.name}
```

**关键差异**：

- `Field.required()` / `Field.optional(default)` 是工厂，约束方法（`.min_length` / `.max_length` / `.of_type` / `.enum_values`）**原地改 self、不成链**；
- `req.validated` 是**字符串字典**——数字/布尔走原始 JSON 文本，字符串去引号。要整数自己转（或改用 `parse_body[T]` 做类型化反序列化）；
- 未声明的字段被**静默忽略**（刻意的向前兼容），不是错误；
- 422 错误体是 RFC 9457 风格（`errors[]` 扩展成员），每个字段条目保留 `loc` / `msg` / `type`，与 FastAPI 的 `detail[]` 形状相近但不完全相同。

详见 [请求体校验](validation.md)。

## 依赖注入：`Depends` → `app.di()`

```mojo
from nova.di import DIContainer

def create_db() raises -> PythonObject:
    var sqlite3 = Python.import_module("sqlite3")
    return sqlite3.connect("app.db")

var app = Nova()
var di = app.di()
di.register_singleton("db", create_db())             # 单例：存已建好的值
di.register_scoped("user_service", create_user_service)  # 作用域：存无参工厂

def list_users(req: NovaRequest) raises -> Response:
    var service = req.di["user_service"]              # 每请求一个
    return json('{"users": []}')
```

对照 FastAPI 的 `Depends(get_db)`：Nova 用**字符串 key** 取值，scoped 工厂必须是**零参数**（拿不到 `di` 本身）。详见 [依赖注入](di.md)。

## 响应模型：`response_model` → 手写 `json(...)`

FastAPI 的 `response_model=Item` 会自动序列化+过滤字段。Nova 没有声明式响应模型：直接用 `json()` / `json_response()` 构造响应体。需要强类型序列化时用 `nova.serialization` 或 `json_response[T]`。详见 [响应构建](responses.md)。

## 异步与并发：最大的不适应点

这是从 FastAPI 迁移时**最容易踩坑**的地方：

- Mojo **没有** `async def` / `await`。`nova.orm.AsyncEngine` 是框架提供的异步能力（PostgreSQL=asyncpg 事件循环池；SQLite/MySQL=后台线程池），不是语言级协程。
- 多 worker 用 `app.run(...)` 的 `--workers N`（内核 SO_REUSEPORT），不是 uvicorn 的进程管理。
- **不要在 Mojo 线程里调用 Python**：会挂死而非报错。`ssl_concurrent=True` 只放行纯 raw 路由；普通路由要的是 `ssl_concurrent_python=True`（串行在 GIL 上），见 [慢端点隔离](slow-endpoints.md)。
- `--workers N` 下所有进程内状态只有 `1/N` 视图（会话、限流、缓存、WS 房间、指标），迁移时按 [worker.md](worker.md) 的边界表逐个换成 Redis / CrossProcessBus 后端。

## 自动文档：OpenAPI 的差别

FastAPI 自动生成 `/docs`（Swagger UI）与 OpenAPI schema，开箱即用。Nova 提供 [OpenAPI 文档](openapi.md) 与 [DevTools 自省](devtools.md) 面板，但需要显式接入，不是 `app = Nova()` 就自动有。

## 迁移检查清单

- [ ] 所有装饰式路由改成 `app.<method>(path, handler)` 注册
- [ ] handler 签名统一为 `(req: NovaRequest) raises -> Response`
- [ ] 路径/查询参数从 `req.param()` / `req.query()` 读取，显式转类型
- [ ] Pydantic 模型改写成 `Schema` + `Field`，错误路径返回 `result.error_response()`
- [ ] `Depends` 改成 `app.di()` 的字符串 key + 零参工厂
- [ ] 有状态组件按 `--workers` 边界表换后端
- [ ] OpenAPI / DevTools 显式接入
- [ ] `pixi run test` 与 `pixi run gates-full` 全绿后上线

## 相关文档

- [安装与起步](getting-started.md) — 环境版本区间与第一步
- [从零开始：构建你的第一个 Nova 应用](tutorial.md) — 渐进式教程
- [请求处理](requests.md) / [响应构建](responses.md) / [请求体校验](validation.md)
- [依赖注入](di.md) / [多 Worker 模型](worker.md) / [部署指南](deployment.md)
- [版本迁移指南](migration-guide.md) — Nova 版本间的升级（与本文的「从 FastAPI 迁移」是两件事）
