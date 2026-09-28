# ORM 查询构建器

`Query[T]` 用**分步调用**构建类型安全的数据库查询：`filter_*` / `order_by*` / `limit` / `offset`
这类中间方法**原地修改 query、不返回 self**，所以不能写成一条链；终端方法（`all*` / `first*` /
`count*` / `update*` / `delete*` / `exists*`）才真正执行 SQL。

## 基础查询

```mojo
from nova.orm.query import Query

# 查询全部（引擎随终端方法传入）
var query = Query[User]()
var all_users = query.all_with(engine)

# 或者先绑定引擎，之后终端方法就不用再传了
var bound = Query[User]()
bound.bind(engine)
all_users = bound.all()
```

未绑定引擎就调 `all()` 会 raise（错误信息会提示改用 `bind(engine)` 或 `*_with(engine)`）。

## Filter 查询

```mojo
var q = Query[User]()
q.filter_eq("active", "1")
q.filter_eq("role", "admin")
var active_admin = q.all_with(engine)
```

支持的 filter 方法：

| 方法 | SQL | 示例 |
|------|-----|------|
| `filter_eq(col, val)` | `WHERE col = val` | `filter_eq("name", "Alice")` |
| `filter_neq(col, val)` | `WHERE col != val` | `filter_neq("status", "deleted")` |
| `filter_gt(col, val)` | `WHERE col > val` | `filter_gt("age", "18")` |
| `filter_lt(col, val)` | `WHERE col < val` | `filter_lt("price", "100")` |
| `filter_gte(col, val)` | `WHERE col >= val` | `filter_gte("score", "60")` |
| `filter_lte(col, val)` | `WHERE col <= val` | `filter_lte("limit", "50")` |
| `filter_like(col, pat)` | `WHERE col LIKE pat` | `filter_like("name", "%Bob%")` |

## 排序和分页

```mojo
var q = Query[User]()
q.order_by_desc("created_at")
q.limit(10)
q.offset(20)
var users = q.all_with(engine)
```

| 方法 | 说明 |
|------|------|
| `order_by(col)` | 按列升序 |
| `order_by_desc(col)` | 按列降序（`order_by` 本身不接受 `desc`，降序用这个） |
| `limit(n)` | 限制返回行数 |
| `offset(n)` | 偏移量 |

## 单行查询

```mojo
# 获取第一条
var q = Query[User]()
var first = q.first_with(engine)

# 按 ID 获取 —— Query 没有 get()，用 filter_eq + 终端方法
var q2 = Query[User]()
q2.filter_eq("id", 42)
var user = q2.first_with(engine)
```

## Session 集成

通过 `Session` 绑定引擎并自动管理事务：

```mojo
from nova.orm.session import Session

var session = Session(engine)

# 开始事务
session.begin()

# session.query[T]() 返回的 Query 已绑定引擎，终端方法不必再传
var q = session.query[User]()
q.filter_eq("active", "1")
var result = q.all()

# 提交事务
session.commit()

# 或回滚
# session.rollback()
```

## 全文查询

```mojo
var query = Query[User]()
var all_users = query.all_with(engine)
```

`all_with(engine)` 适用于未绑定 Engine 的 Query。

## 多条件组合

```mojo
var q = Query[Product]()
q.filter_eq("category", "electronics")
q.filter_gt("price", "100")
q.filter_lte("price", "1000")
q.filter_eq("in_stock", "1")
q.order_by("price")
q.limit(20)
var result = q.all_with(engine)
```
