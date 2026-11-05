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
# nova-smoke
from std.python import Python, PythonObject
from nova.orm import NovaModel

struct User(NovaModel):
    var id: Int
    var name: String
    var email: String
    var active: Bool

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""
        self.active = True

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        var v = Python.list()          # 列值，顺序与 columns() 一致
        _ = v.append(self.name)
        _ = v.append(self.email)
        _ = v.append(self.active)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()          # 不含主键 id
        _ = v.append("name")
        _ = v.append("email")
        _ = v.append("active")
        return v

    @staticmethod
    def id_column() -> String:
        return "id"
```

### 创建引擎

```mojo
# nova-smoke
from nova.orm import Engine

# 默认走 libsqlite3 FFI 驱动(不经 Python sqlite3)
var engine = Engine.connect("sqlite:///app.db")

# 自动建表 —— 模型类型是**泛型参数**，不是函数参数（没有 create_tables）
engine.create_table[User]()
```

`Engine` 是泛型的 —— `Engine[D: DatabaseDriver = SQLiteFFIDriver]`,驱动类型由
实参推出来,所以任何驱动都能直接进 Engine:

```mojo
# nova-smoke
from nova.orm import Engine, SQLiteDriver, PostgresDriver

var py_engine = Engine(SQLiteDriver.connect("sqlite:///app.db"))   # libsqlite3 FFI（不走 Python）
var pg_engine = Engine(PostgresDriver.connect(                     # psycopg2
    "postgresql://user:pass@localhost:5432/mydb"
))
```

> **构建须链接 libsqlite3**:只要用到默认(FFI)驱动,`mojo build -Xlinker -lsqlite3 ...`
> (`pixi run test` 已全局带上;`mojo run`/JIT 解析不了外部符号)。FFI 驱动用 `ArcPointer`
> 共享 `sqlite3*` 句柄,所以拷贝 Engine 仍是同一连接、同一事务 —— 与 Python 驱动
> 引用计数的语义一致。
>
> **已实测否决的一条退路:「运行时 dlopen,不再链接」**(2026-09-30,Mojo 1.0.0)。想法是
> `OwnedDLHandle` 打开 libsqlite3、把解析出的符号缓存成函数指针,顺带把 JIT 也救回来。
> 开销那一半确实成立(200 万次调用:`external_call` **1.61 ns/次** vs 缓存后的指针
> **1.12 ns/次**;每次重新 `get_function` 则要 **~71 ns/次**)—— 但正确性过不了:同一套机制
> 调 `sqlite3_open` **必崩**(崩溃地址不可访问),而 `strlen` / `strcmp` / `strtoul` /
> `sqlite3_libversion_number` 全都返回正确值 ⇒ 缺的不是我们的写法,而是「把运行时地址变成
> 可缓存的 C 函数值」这一步的语言支持。故 FFI 驱动维持 `external_call`;`mojo build` 请照旧
> 带 `-Xlinker -lsqlite3`。(社区同类绑定要求 `mojo>=1.1` 正是为此,升级后可重测。)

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
| SQLite | `sqlite:///path/to/db` | SQLiteFFIDriver(libsqlite3 FFI,默认)/ SQLiteDriver(Python sqlite3) |
| PostgreSQL | `postgresql://user:pass@host:port/db` | PostgresDriver |
| MySQL | `mysql://user:pass@host:port/db` | MySQLDriver |

```mojo
# nova-smoke
from nova.orm import PostgresDriver, Engine

var driver = PostgresDriver.connect("postgresql://user:pass@localhost:5432/mydb")
var engine = Engine(driver^)
```

> **SQLite 的双轨**:`Engine.connect()` 走 `SQLiteFFIDriver`(直接调 libsqlite3,
> 建连同样开 WAL 与外键约束);Python `sqlite3` 的 `SQLiteDriver` 仍在,既能直接交给
> `Engine`(见上),也继续供三处**结构性依赖 Python 连接对象**的地方使用 ——
> `ConnectionPool`(池化的是连接对象)、`AsyncEngine` 的 sqlite 后端(同步驱动跑在
> Python 线程池)、Agent 持久层(共享连接存在 `sys` 槽里)。PostgreSQL / MySQL 走
> Python 驱动(psycopg2 / mysql.connector)。泛型化之前 `Engine` 的字段写死为 SQLite
> 驱动,这两个驱动其实**编不进 Engine**,现在可以了。

## 连接池

```mojo
# nova-smoke
from nova.orm.pool import ConnectionPool

# SQLite 连接池 —— 先开 min_size 个，忙时按需增长到 max_size
var pool = ConnectionPool.connect(
    "sqlite:///app.db", min_size=2, max_size=5,
)

var conn = pool.acquire()
# ... 使用连接 ...
pool.release(conn)   # 还开着事务的话，先回滚再回到池里

# 通过池化会话
from nova.orm.pool_session import PooledSession

var session = PooledSession(pool)
var users = session.find_all[User]()
# 连接自动获取和释放
```

建池走 `ConnectionPool.connect()`——`ConnectionPool(...)` 是内部构造，
参数是已经建好的池对象，不是 URL。

两条语义值得先知道：

- 池从 `min_size` 个连接起步；都借出去时按需新建，直到 `max_size`。
  到顶之后 `acquire()` 才开始等，等 `timeout` 秒仍等不到就抛错。
- 归还前连接会被清理：还开着事务的先回滚。所以借到的连接总是干净的，
  不会带着上一个借用者没提交的写入和它的行锁。

## 异步 ORM（AsyncEngine）

`AsyncEngine` 是一个类、三个后端，由 `AsyncEngine.connect(url)` 的 URL
scheme 选择，统一提供带 `async_` 前缀、与 `Engine` 平行的 API：

| 后端 | URL | 运行时 |
|------|-----|--------|
| PostgreSQL | `postgresql://user:pass@host:5432/db` | Python `asyncpg` 于独立后台 asyncio 事件循环线程，asyncpg 原生连接池（单事件循环复用连接、不占每连接一线程），`?` 占位符自动转 `$1 $2 ...` |
| SQLite | `sqlite:///path/to/file.db` | Python `sqlite3`（标准库）于后台线程池，连接按工作线程独占，无跨线程共享 |
| MySQL | `mysql://user:pass@host:3306/db` | Python `mysql.connector`（同步驱动）于同款线程池，连接按线程独占，会话启用 ANSI_QUOTES 以支持 nova 全库统一的双引号标识符 |

SQL 生成统一复用 `NovaModel` 反射；`?` 占位符在任意后端都可用，由后端
翻译成本地惯例（`$1`/`?`/`%s`）。方言差异在引擎内部消化：DDL 列定义
按后端生成（PostgreSQL identity / SQLite AUTOINCREMENT / MySQL
AUTO_INCREMENT + PRIMARY KEY）；`async_save` 的返回值在 PostgreSQL 与
SQLite 经 `INSERT ... RETURNING` 取回，MySQL 无 `RETURNING`，改为在
同一连接上 `SELECT LAST_INSERT_ID()`；`async_delete_by_id` 同理。

```mojo
from nova.orm import AsyncEngine

# 连接（SQLite 无需任何外部驱动）
var engine = AsyncEngine.connect("sqlite:///app.db")

# 建表 + CRUD（async_create_all[User, Post]() 亦可用）
engine.async_create_table[User]()
var uid = engine.async_save[User](user)
var rows = engine.async_find_all[User]()        # list[tuple]
var one = engine.async_find_by_id[User](uid)    # tuple 或 None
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

诚实语义说明：

- `async_exec` / `async_transaction` 的逐语句返回值按后端惯例：
  PostgreSQL 返回 asyncpg 状态文本（如 `INSERT 0 1`），SQLite/MySQL
  返回 DBAPI 受影响行数（整数）。
- `sqlite:///:memory:` 被拒绝：池化引擎无法让各工作线程共享同一内存库；
  内存场景请用同步 `Engine`。
- SQLite 本身是文件库，异步收益在池复用与统一 API；写串行化由 SQLite
  自身完成（WAL + busy timeout）。
- Mojo 无语言级 async/await：每个 `async_*` 调用都会阻塞调用方直至
  完成；异步收益是结构性的——真连接池、DB 往返不再钉死调用方线程。

依赖（均非 pixi 依赖，测试缺失时自动 SKIP）：SQLite 后端零额外依赖
（标准库）；PostgreSQL 需 `pip install asyncpg`；MySQL 需
`pip install mysql-connector-python`。

外部数据库有三个 docker 化脚本，`NOVA_TEST_PG_URL` / `NOVA_TEST_MYSQL_URL`
指向 docker 化的 PostgreSQL 16 / MySQL 8，三者都挂在 CI 的 `external-db`
job 上（此前 CI 里没有这个 job，它们只在本地跑过）：

| 脚本 | 覆盖 |
|---|---|
| `scripts/db_smoke.sh` | happy path：连接 / DDL / CRUD / 事务 / close，同步 driver 与 async ORM |
| `scripts/db_faults.sh` | 故障注入 9 条：后端被杀、`statement_timeout`、事务中途被杀、端口不可达、池耗尽、租借期与空闲期死连接 |
| `scripts/db_soak.sh` | 长时间 + 高并发：多 worker 进程 × 数千轮借还，断言连接被复用、fd 平稳、服务端连接峰值触到且不越 `workers × max_size` |

`AsyncEngine` 的 `min_size` 在 SQLite / MySQL 后端按**工作线程**预热（一条连接绑一个线程）：
预热任务先全部提交、再用 barrier 各自钉住自己的线程，否则 `ThreadPoolExecutor` 会把它们
依次交给同一个空闲线程，`min_size=3` 实际只开出 1 条连接 —— 首次并发突发时才现开，恰好是
`min_size` 本来要提前付掉的成本（MySQL 每条都要 TCP 握手 + `SET SESSION sql_mode`）。开连接
本身串行化：`PRAGMA journal_mode=WAL` 要独占文件，两个线程同时开会让输家报
"database is locked"。

SQLite 后端在本机测试常跑（零外部依赖）。注意 soak 与池相关的一切只覆盖
PostgreSQL —— `ConnectionPool` 只实现了 sqlite 与 postgresql 两个方言，
MySQL 没有池。**这是有意边界，不是欠账**（2026-11-05 判定）：

- PG 池的可信度建立在**全套验证**上 —— 8 条故障注入（杀死后端、超时、租借期死亡连接的
  `release()` 回收……）+ soak（服务端峰值触到且不越、fd 平稳、连接真复用）+ CI 独立 job。
  给 MySQL 加一个方言分支而不补齐同等验证，就造出又一个「写着支持但没人验证过」的半截状态
  —— 这仓库刚把 LLM 四厂从那个坑里拉出来。
- MySQL 走的是可选的纯 Python 驱动（`mysql.connector`），池化节省的建连成本的上限就摆在
  解释器那里；真正吃重负载的生产路径是 PG（C 驱动 psycopg2）。
- 形状零变化：`mysql://` URL 的池化随时可以作为**纯加法**补上，不被 MAJOR 卡 —— 「现在做」
  与「以后做」之间没有窗口成本，只有验证成本。

在那之前 MySQL 走每进程长连接（`--workers N` 本就是每进程一份资源的生产模型）。若有一天
真实需求出现，按 PG 池的同一条标准做全套：方言分支 + 故障注入（`KILL CONNECTION` 已有
雏形）+ soak + CI。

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
