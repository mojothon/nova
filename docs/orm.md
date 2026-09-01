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

### 手动迁移

`MigrationManager` 在 `_nova_migrations` 表中跟踪已应用的版本：

```mojo
from nova.orm import MigrationManager

var manager = MigrationManager(engine)

# 手动迁移：up/down + 版本跟踪
var mig = Migration("001_initial", "Create users table",
    up   = ["CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT)"],
    down = ["DROP TABLE IF EXISTS users"])
manager.apply(mig)

# 按模型生成 DDL 或直接执行
var sql = manager.generate_create_table[User]()   # CREATE TABLE
manager.auto_migrate[User, Post]()                # 直接执行 ADD COLUMN
manager.rollback_to("001_initial", mig_list)      # 回滚到指定版本
```

### 自动生成（Autogenerate，对齐 Alembic）

`autogenerate` 对比模型 struct 与数据库实际 schema，生成可逆的 up/down 迁移：

```mojo
var migs = manager.autogenerate[User]()
# 表缺失       → up: CREATE TABLE ...        down: DROP TABLE IF EXISTS ...
# 新列（模型有） → up: ADD COLUMN ...          down: DROP COLUMN ...
# 多余列（DB 有） → up: DROP COLUMN ...        down: ADD COLUMN ...（跳过主键）
```

新增列类型缺省为 `TEXT NOT NULL DEFAULT ''`（SQLite 安全默认），可用 `column_types` 覆盖：

```mojo
var types = {"email": "INTEGER"}  # Python dict: 列名 → SQL 类型
var migs = manager.autogenerate[User](column_types=types)
```

### 迁移文件组织（versions 目录）

`autogenerate_to_dir` 把自动生成的迁移写成版本化脚本文件，`migrate_dir` / `rollback_dir` 从目录加载并应用/回滚：

```mojo
manager.autogenerate_to_dir[*User, Post]("migrations")  # 写 001_users.up.sql / .down.sql

manager.migrate_dir("migrations")                 # 应用所有未应用的（按版本序）
manager.rollback_dir("migrations")                # 全部回滚（逆序）
manager.rollback_dir("migrations", "001_users")   # 只回滚 001_users 之后（target 保留）
```

文件布局：

```
migrations/
├── 001_users.up.sql      # 语句以 ; 分隔，每行一条
├── 001_users.down.sql
├── 002_posts.up.sql
└── 002_posts.down.sql
```

`load_migration_dir` / `next_migration_number` / `MigrationScript` 可从 `nova.orm` 直接使用，便于自定义编排与 CI 校验。
