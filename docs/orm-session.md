# ORM 会话与会话池

## Session — 工作单元

`Session` 封装事务管理，提供 `begin()` / `commit()` / `rollback()` 接口。

```mojo
from nova.orm import Engine
from nova.orm.session import Session

var engine = Engine.connect("sqlite:///app.db")
var session = Session(engine)

session.begin()
try:
    var user = User(id=0, name="Bob", email="bob@test.com", active=True)
    session.query[User]().save(user)
    session.commit()
except e:
    session.rollback()
```

### Session.query[T]()

`session.query[T]()` 自动绑定当前 session 的 engine，无需重复传入：

```mojo
var q = session.query[User]()
q.filter_eq("active", "1")
var users = q.all()
```

等价于（自己构造 `Query` 时显式绑定 engine）：

```mojo
var q2 = Query[User]()
q2.bind(engine)
q2.filter_eq("active", "1")
var users2 = q2.all()
```

## PooledSession — 连接池会话

`PooledSession` 每次操作自动从连接池获取和释放连接：

```mojo
from nova.orm.pool import ConnectionPool
from nova.orm.pool_session import PooledSession

var pool = ConnectionPool.connect("sqlite:///app.db", min_size=2, max_size=10)
var session = PooledSession(pool)

# 每次 find_all 自动获取/释放连接
var users = session.find_all(User)

# 同样支持 Query interface
var active = session.query[User]() \
    .filter_eq("active", "1") \
    .all()
```

## 建表与删表

`create_table[T]()` 建一个模型的表，`create_all[User, Post]()` 一次建多个，
`drop_table[T]()` 删掉一个模型的表 —— 与 `Engine` 上的同名方法一致。

```mojo
session.create_all[User, Post]()
session.drop_table[Post]()
```

## 事务

`begin()` 借到连接后**一直持有**，直到 `commit()` 或 `rollback()`：事务
和它打开的写入落在同一个连接上。

```mojo
session.begin()
# ... 写入 ...
session.commit()      # 或 session.rollback()
```

此前 `BEGIN` 之后连接立刻归还，`commit()` 因此可能提交到另一个连接上——
事务既不成其事务，还把开着的事务丢回池里给下一个借用者。

`in_transaction()` 看当前有没有开着的事务；事务开着时再 `begin()` 会报错，
而不是把前一个连接丢在池外。`close()` 会把没结束的事务回滚掉再关池。

事务开着时，期间的 CRUD / DDL 都跑在 `begin()` 持有的那条连接上——写入对
事务内的读可见，`rollback()` 也真的能把它们退回来。没有事务时每条语句依旧
各自借一条、还一条。

2026-09-20 之前，事务期间的 CRUD 仍然各自 `acquire()` 一条连接，而池里的
连接是 autocommit 的，那些写入因此当场就提交了：跨多条语句的原子性只覆盖
`begin()` 持有的那一条（空）连接，`rollback()` 一条都退不回来。

## 连接池

```mojo
from nova.orm.pool import ConnectionPool

# SQLite 连接池
var pool = ConnectionPool.connect("sqlite:///app.db", min_size=2, max_size=5)

# PostgreSQL 连接池
var pool = ConnectionPool.connect("postgresql://user:pass@localhost:5432/db", min_size=2, max_size=20)

# 获取连接
var conn = pool.acquire()

# 释放连接
pool.release(conn)

# 关闭池
pool.close()
```

**连接池特性**：
- SQLite：基于 Python `queue.Queue`，每连接启用 WAL + foreign_keys
- PostgreSQL：基于 `psycopg2.pool.ThreadedConnectionPool`
- 异常安全：`acquire()` / `release()` 保证连接不泄漏
- 支持 `close()` 后 `acquire()` 抛出异常

## 数据库驱动 API

### DatabaseDriver trait

所有驱动必须实现的接口：

| 方法 | 说明 |
|------|------|
| `connect(url)` | 建立数据库连接 |
| `execute(sql, params)` | 执行 SQL（带参数绑定） |
| `fetch_one(sql, params)` | 查询单行 |
| `fetch_all(sql, params)` | 查询多行 |
| `begin()` | 开始事务 |
| `commit()` | 提交事务 |
| `rollback()` | 回滚事务 |
| `last_row_id()` | 获取最后插入 ID |

### SQLite 驱动

- 默认 `SQLiteFFIDriver`：直接调 libsqlite3，不经 Python `sqlite3`
- 自动启用 WAL 模式和外键约束（与原先 Python 驱动一致）
- 完全控制事务（autocommit，显式 `BEGIN` / `COMMIT` / `ROLLBACK`）
- Python `sqlite3` 的 `SQLiteDriver` 仍保留：既能直接交给 `Engine`（`Engine` 是
  泛型的，驱动类型从实参推出），也继续供连接池 / AsyncEngine sqlite 后端 /
  Agent 持久层使用（后三者结构性依赖 Python 连接对象）
- `Session` / `Query[T]` / `MigrationManager` 同样按驱动泛型化，默认 FFI 驱动

### PostgresDriver

- 基于 Python `psycopg2` interop
- `?` → `%s` 占位符自动转换
- SAVEPOINT 实现嵌套事务

### MySQLDriver

- 基于 Python `mysql.connector` interop
- `?` → `%s` 占位符自动转换
- 支持 `LAST_INSERT_ID()` 回退
