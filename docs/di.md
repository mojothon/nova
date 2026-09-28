# 依赖注入

Nova 内置轻量级依赖注入容器，支持 Singleton、Scoped 和请求级覆盖。

## 请求作用域：先选 `req.scope`

请求级状态有两个袋子，**默认选 `req.scope`** —— `req.di` 留给「值本身就是 Python 对象」的那几种：

| | `req.scope`（首选） | `req.di` |
| --- | --- | --- |
| 是什么 | 请求级 Mojo 值槽（`nova.core.scope.RequestScope`），按类型分槽：`String` / `Int` / `Bool`，外加一个 `objs` 逃生槽 | DI 容器解析出来的 Python 对象 |
| 碰不碰 CPython | 不碰 —— 除非你自己往 `objs` 槽里放 Python 对象 | 每次读写都跨界：要 GIL，而在 raw pthread（HTTP/3 反应器、卸载 lane）上碰它是**段错误而不是异常** |
| 什么时候建 | 请求构造时就是一个空壳（一次分配，随请求一起走） | **延迟物化**：第一次取值才建（2.0 起 —— 不装 DI、不用 session / i18n 的应用，请求路径上零 Python 分配） |
| 典型用途 | 中间件与 handler 之间传字符串 / 整数 / 布尔：租户 slug、请求 id、功能开关；框架自己的 session id 与 i18n locale 也走这里 | DI 容器交出来的东西**本身**是 Python 对象（如 `sqlite3.Connection`）、Python 侧的服务实例 |

```mojo
# 写：按类型进各自的槽
req.scope.set_string("tenant.slug", "acme")
req.scope.set_int("tenant.plan", 2)

# 读：每类返回 Optional
var slug = req.scope.get_string("tenant.slug")
if slug is not None:
    var s = slug.value()
```

只有**值本身就是 Python 对象**时才用 `req.di`。往 `scope` 的 `objs` 槽写 Python 对象，代价与 `req.di` 完全相同 —— 它是逃生口，不是第二个默认选择。

## 基础用法

```mojo
from nova.di import DIContainer

var container = DIContainer()

# 单例：存**已经建好的**对象（不是工厂）
container.register_singleton("db", create_db_connection())

# 作用域：存工厂（Python callable `f() -> PythonObject`），每请求调一次
container.register_scoped("user_service", create_user_service)

# 容器**没有** resolve()：解析由 DI 中间件每请求统一做
# （build_scope_dict(req)），结果装进 req.di —— 一个 Python dict
```

## 在应用中使用

```mojo
var app = Nova()
var di = app.di()

# 注册数据库连接 —— 存建好的对象，不是工厂
di.register_singleton("db_connection", init_db())

# 注册服务
di.register_scoped("auth_service", create_auth_service)
```

## 请求级覆盖

在中间件或测试中覆盖依赖值：

```mojo
def test_handler(req: NovaRequest) raises -> Response:
    # 在中间件中设置 mock
    req.di_override("db_connection", test_db_conn)
    req.di_override("cache", mock_cache)
    return text("ok")
```

覆盖优先级：请求级覆盖 > Singleton > Scoped。

## 完整示例

```mojo
from nova.di import DIContainer

def create_db() raises -> PythonObject:
    var sqlite3 = Python.import_module("sqlite3")
    return sqlite3.connect("app.db")

# scoped 工厂是 **zero-arg** —— 容器调用时不给它传任何参数，
# 所以工厂内部拿不到 di，要什么得自己建（或从模块级单例取）
def create_user_service() raises -> PythonObject:
    var sqlite3 = Python.import_module("sqlite3")
    return sqlite3.connect("app.db")

# 注册
var app = Nova()
var di = app.di()
di.register_singleton("db", create_db())                  # 单例：存值
di.register_scoped("user_service", create_user_service)   # 作用域：存工厂

# 在 handler 中使用 —— req.di 是个 Python dict，直接下标取
def list_users(req: NovaRequest) raises -> Response:
    var service = req.di["user_service"]
    return json('{"users": []}')
```

## DI 容器 API

| 方法 | 说明 |
|------|------|
| `register_singleton(key, value)` | 存一个**已建好的**对象，所有请求共用 |
| `register_scoped(key, factory)` | 存工厂（`f() -> PythonObject`，无参），每请求调一次 |
| `build_scope_dict(req)` | 解析全部依赖并装进 `req.di`（由 DI 中间件调用，无需手动调） |

## 设计决策

- 基于 Python dict 的运行时注册，而非 Mojo 编译时泛型
- Singleton 注册时就已经是建好的值（**没有懒加载**）；每请求重新解析的只有 scoped 工厂
- Scoped 在每个请求的作用域中重新解析（`build_scope_dict()` —— **只有装了 DI 的请求才会跑到它**，没装 DI 的应用不付这份代价）
- 请求级覆盖通过 `req.di_overrides` Python dict 实现，在 `build_scope_dict()` 最后应用；这个 dict 与 `req.di` 一样是**延迟物化**的（2.0 起第一次取值才建）
- 请求级状态的首选是 `req.scope`（见开头那一节）：`req.di` 是「值本身就是 Python 对象」时才走的那半边
