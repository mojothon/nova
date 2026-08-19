# 依赖注入

Nova 内置轻量级依赖注入容器，支持 Singleton、Scoped 和请求级覆盖。

## 基础用法

```mojo
from nova.di import DIContainer

var container = DIContainer()

# 注册单例
container.register_singleton("db", create_db_connection)

# 注册作用域工厂（每次请求创建）
container.register_scoped("user_service", create_user_service)

# 解析依赖
var db = container.resolve("db")
var service = container.resolve("user_service")
```

## 在应用中使用

```mojo
var app = Nova()
var di = app.di()

# 注册数据库连接
di.register_singleton("db_connection", init_db)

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

# 定义依赖工厂
def create_db() raises:
    var sqlite3 = Python.import_module("sqlite3")
    return sqlite3.connect("app.db")

def create_user_service() raises:
    var di = get_current_di()
    var db = di.resolve("db")
    return UserService(db)

# 注册
var app = Nova()
var di = app.di()
di.register_singleton("db", create_db)
di.register_scoped("user_service", create_user_service)

# 在 handler 中使用
def list_users(req: NovaRequest) raises -> Response:
    var service = req.di.resolve("user_service")
    # service 内部持有 db 连接
    return json('{"users": []}')
```

## DI 容器 API

| 方法 | 说明 |
|------|------|
| `register_singleton(key, factory)` | 注册全局单例 |
| `register_scoped(key, factory)` | 注册请求作用域依赖 |
| `resolve(key)` | 解析依赖 |
| `build_scope_dict()` | 构建请求作用域字典 |

## 设计决策

- 基于 Python dict 的运行时注册，而非 Mojo 编译时泛型
- Singleton 懒加载，首次 resolve 时创建
- Scoped 在每个请求的 `NovaRequest.__init__` 中重新解析
- 请求级覆盖通过 `req.di_overrides` Python dict 实现，在 `build_scope_dict()` 最后应用
