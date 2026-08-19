# Nova ORM

Nova ORM 是一个轻量级、多后端的数据库抽象层，支持 SQLite 和 PostgreSQL，提供类似 SQLAlchemy 的查询构建器。

## 架构

```
NovaModel (trait)      Engine        Session       Query[T]
     ↓                    ↓              ↓              ↓
  DDL 生成         连接/池管理    事务管理    链式查询构建
```

- **DatabaseDriver trait** — 统一的数据库驱动接口
- **Engine** — 驱动包装器，提供连接管理
- **Session** — 工作单元（Unit of Work），管理事务
- **Query[T]** — 链式查询构建器

## 快速开始

### 定义模型

```mojo
from nova.orm import NovaModel

struct User(NovaModel, Movable, Copyable):
    var id: Int
    var name: String
    var email: String
    var active: Bool

    @comptime
    def table_name() -> String:
        return "users"
```

### 创建引擎

```mojo
from nova.orm import SQLiteDriver, Engine

var driver = SQLiteDriver("sqlite:///app.db")
var engine = Engine(driver^)

# 自动建表
engine.create_tables(User)
```

### CRUD 操作

```mojo
# Create
var user = User(id=0, name="Alice", email="alice@example.com", active=True)
engine.save(user)

# Read
var users = engine.find_all(User)

# Update
user.name = "Alice Updated"
engine.save(user)

# Delete
var result = engine.delete(user)
```

## 支持的数据库

| 数据库 | URL 格式 | 驱动 |
|--------|----------|------|
| SQLite | `sqlite:///path/to/db` | SQLiteDriver |
| PostgreSQL | `postgresql://user:pass@host:port/db` | PostgresDriver |
| MySQL | `mysql://user:pass@host:port/db` | MySQLDriver |

```mojo
from nova.orm import PostgresDriver, Engine

var driver = PostgresDriver("postgresql://user:pass@localhost:5432/mydb")
var engine = Engine(driver^)
```

## 连接池

```mojo
from nova.orm.pool import ConnectionPool

# SQLite 连接池
var pool = ConnectionPool("sqlite:///app.db", max_size=5)

var conn = pool.acquire()
# ... 使用连接 ...
pool.release(conn)

# 通过池化会话
from nova.orm.pool_session import PooledSession

var session = PooledSession(pool)
var users = session.find_all(User)
# 连接自动获取和释放
```

## 异步 ORM（AsyncEngine）

`AsyncEngine` 基于 Python `asyncpg` 在独立后台 asyncio 事件循环上运行，
为 PostgreSQL 提供异步路径：连接池由 asyncpg 原生管理（单事件循环复用
连接、不占每连接一线程），SQL 生成复用 `NovaModel` 反射，`?` 占位符
自动转换为 asyncpg 的 `$1 $2 ...` 编号。API 形态与 `Engine` 平行，
带 `async_` 前缀。

```mojo
from nova.orm import AsyncEngine

# 连接（asyncpg DSN，支持 unix socket peer auth）
var engine = AsyncEngine.connect(
    "postgresql://user:pass@host:5432/mydb",
    min_size=2, max_size=10,
)

# 建表 + CRUD
engine.create_all[User]()
var uid = engine.async_save[User](user)
var rows = engine.async_find_all[User]()
var one = engine.async_find_by_id[User](uid)
engine.async_delete_by_id[User](uid)
var n = engine.async_count[User]()

# 原生 SQL + 占位符转换
var status = engine.async_exec(
    "INSERT INTO users (name, email) VALUES (?, ?)", params,
)

# 多语句原子事务（失败整体回滚）
var stmts = [(sql1, params1), (sql2, params2)]
engine.async_transaction(stmts)

engine.close()
```

依赖：`pip install asyncpg`（非 pixi 依赖）。CI 在 asyncpg 缺失或无
PostgreSQL 可达时自动 SKIP（`NOVA_TEST_PG_URL` 可指定测试 DSN）。

## 迁移

```mojo
from nova.orm import MigrationManager

var manager = MigrationManager(engine)

# 生成并应用迁移
manager.migrate_up(User)   # 创建表 / 添加列
manager.migrate_down(User) # 回滚
```
