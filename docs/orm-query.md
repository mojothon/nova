# ORM 查询构建器

`Query[T]` 提供链式 API 构建类型安全的数据库查询。

## 基础查询

```mojo
from nova.orm.query import Query

# 查询全部
var query = Query[User]()
var all_users = query.all_with(engine)

# 绑定 Engine（后续链式调用无需重复传入）
query = query.with_engine(engine)
all_users = query.all()
```

## Filter 链式查询

```mojo
var active_admin = Query[User]() \
    .with_engine(engine) \
    .filter_eq("active", "1") \
    .filter_eq("role", "admin") \
    .all()
```

支持的 filter 方法：

| 方法 | SQL | 示例 |
|------|-----|------|
| `filter_eq(col, val)` | `WHERE col = val` | `filter_eq("name", "Alice")` |
| `filter_ne(col, val)` | `WHERE col != val` | `filter_ne("status", "deleted")` |
| `filter_gt(col, val)` | `WHERE col > val` | `filter_gt("age", "18")` |
| `filter_lt(col, val)` | `WHERE col < val` | `filter_lt("price", "100")` |
| `filter_gte(col, val)` | `WHERE col >= val` | `filter_gte("score", "60")` |
| `filter_lte(col, val)` | `WHERE col <= val` | `filter_lte("limit", "50")` |
| `filter_like(col, pat)` | `WHERE col LIKE pat` | `filter_like("name", "%Bob%")` |

## 排序和分页

```mojo
var users = Query[User]() \
    .with_engine(engine) \
    .order_by("created_at", desc=True) \
    .limit(10) \
    .offset(20) \
    .all()
```

| 方法 | 说明 |
|------|------|
| `order_by(col, desc=False)` | 按列排序 |
| `limit(n)` | 限制返回行数 |
| `offset(n)` | 偏移量 |

## 单行查询

```mojo
# 获取第一条
var first = query.first()          # Optional[User]

# 按 ID 获取
var user = query.get(id=42)        # Optional[User]
```

## Session 集成

通过 `Session` 绑定引擎并自动管理事务：

```mojo
from nova.orm.session import Session

var session = Session(engine)

// 开始事务
session.begin()

var result = session.query[User]() \
    .filter_eq("active", "1") \
    .all()

// 提交事务
session.commit()

// 或回滚
// session.rollback()
```

## 全文查询

```mojo
var query = Query[User]()
var all_users = query.all_with(engine)
```

`all_with(engine)` 适用于未绑定 Engine 的 Query。

## 过滤链式组合

```mojo
# 多条件组合
var result = Query[Product]() \
    .with_engine(engine) \
    .filter_eq("category", "electronics") \
    .filter_gt("price", "100") \
    .filter_lte("price", "1000") \
    .filter_eq("in_stock", "1") \
    .order_by("price", desc=False) \
    .limit(20) \
    .all()
```
