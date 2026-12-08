# 请求体校验（`nova.validation`）

FastAPI 风格的字段校验：`Field` 描述每个字段的规则，`Schema` 把它们收起来对一个 JSON 对象做校验，失败时直接给出 422 响应。

```mojo
from nova import Nova, NovaRequest, Response, Schema, Field
from nova.http.responses import json
from std.collections import List

def create_user(req: NovaRequest) raises -> Response:
    # Schema 的 builder 都带 `mut self`,不适合塞进模块级变量复用
    # (那需要一个可变模块级值);handler 里现搭一份是最省事的写法。
    var schema = Schema()

    var name = Field.required()          # 工厂返回一个新实例
    name.min_length(1)                   # 约束是原地改 self,不成链
    name.max_length(32)
    schema.field("name", name)

    var role = Field.optional("user")    # 缺失时兜底为 "user"
    var roles = List[String]()
    roles.append("admin")
    roles.append("user")
    roles.append("viewer")
    role.enum_values(roles^)             # 接走所有权 —— List 不能隐式拷贝
    schema.field("role", role)

    var result = schema.validate(req.json())
    if not result.is_ok():
        return result.error_response()   # 422 + FastAPI 风格 detail
    var data = result.unwrap()           # Dict[String, String]
    return json('{"name":"' + data["name"] + '","role":"' + data["role"] + '"}')

def main() raises:
    var app = Nova()
    app.post("/users", create_user)
    app.run(port=8080)
```

## 推荐：把 Schema 交给分发器（`schema=`）

上面的写法要 handler 自己 `validate` / `is_ok` / `unwrap`。更省事的做法是在**注册路由时**声明 schema：分发器会在 handler 执行前自动校验请求体，失败直接返回 422（handler 根本不会被调用），成功则把校验后的字段值注入 `req.validated`：

```mojo
from nova import Nova, NovaRequest, Response, Schema, Field
from nova.http.responses import json


def build_user_schema() raises -> Schema:
    var schema = Schema()
    var name = Field.required()
    name.min_length(1)
    name.max_length(32)
    schema.field("name", name)
    return schema^


# handler 里不再有 validate/is_ok/unwrap —— 分发器已经做完并注入 req.validated
def create_user(req: NovaRequest) raises -> Response:
    return json('{"name":"' + req.validated["name"] + '"}')


def main() raises:
    var app = Nova()
    app.post("/users", create_user, schema=build_user_schema())
    app.run(port=8080)
```

要点：

- `schema=` 对 `get` / `post` / `put` / `delete` / `patch` / `options` / `head` / `any` 全部可用，缺省不传时行为与以前完全一致；
- 校验失败返回 RFC 9457 风格的 422（`errors[]` 扩展成员），错误形状与手写 `result.error_response()` 相同；
- 非法 JSON（解析失败）也返回 422，不会变成 500；
- `req.validated` 是 `Dict[String, String]`，值是校验时统一后的字符串（数字/布尔按其 JSON 文本读取）；
- 需要按类型反序列化成 struct 时，用 `nova.serialization.parse_body[T](req)` —— 它做同样的校验，额外把字段转成目标类型，返回 `BodyResult[T]`（`unwrap()` / `error_response()`）。



## `Field`（即 `FieldConfig`）

工厂方法（`required()` / `optional(default)`）返回新实例，**约束方法是在原地改 `self` 的，不成链**：

| 调用 | 作用 |
|------|------|
| `Field.required()` | 必填，缺失即报"field required" |
| `Field.optional(default="")` | 选填，缺失时用 *default* 填进结果 |
| `.min_length(n)` / `.max_length(n)` | 字符串长度上下界 |
| `.enum_values(allowed^)` | 取值必须落在这批字符串里（`List[String]`，**按所有权传入**） |
| `.of_type("string"\|"int"\|"float"\|"bool")` | 期望的 JSON 类型，默认 `string` |

字段名由 `schema.field("name", cfg)` 在注册时写进去，所以同一个 `FieldConfig` 可以被多个 Schema 复用。

## `Schema`

- `field(name, cfg)` 注册一条规则；注册顺序就是**报错顺序**。
- `validate(value)` 接收 `req.json()`（一个 JSON `Value`）。非对象体直接返回一条 `_body` 错误。
- **JSON 里有、Schema 里没声明的字段会被忽略**——这是刻意的向前兼容，不是宽松：多余的键不会报错，但也**不会**出现在 `unwrap()` 的结果里。

## 结果与错误形状

`ValidationResult`：`is_ok()` / `unwrap()`（返回 `Dict[String, String]` 副本）/ `error_response()`。

注意 `unwrap()` 拿到的是**字符串字典**——数字与布尔走原始 JSON 文本、字符串去掉引号后才落进去。如果你的字段声明的是 `int`，拿到手还是 `String`，转换自己做。

失败时 `error_response()` 给的是 FastAPI 风格的 422：

```json
{"detail": [
  {"loc": ["body", "name"], "msg": "field required", "type": "missing"}
]}
```

`type` 与 `msg` 的对应关系：

| `type` | `msg` | 触发 |
|--------|-------|------|
| `missing` | `field required` | 必填字段缺失，或显式为 `null` |
| `type_error` | `Request body must be a JSON object` | 传入的不是 JSON 对象（`loc` 里的字段名是 `_body`） |
| `type_error` | `invalid field — unable to read` | 取值抛错 |
| `type_error` | `not an int` / `not a float` | `of_type("int")` / `of_type("float")` 对不上 |
| `min_length` | `must be at least N characters` | 字符串太短 |
| `max_length` | `must be at most N characters` | 字符串太长 |
| `enum` | `must be one of: admin, user, viewer` | 不在取值列表里 |

一个字段只会报第一条命中的错误——检查到不符就 `continue` 到下一个字段。

!!! warning "长度与枚举只对字符串字段生效"
    这两项检查在源码里位于 `if fc.type_name == "string"` 分支内。声明了 `of_type("int")` 还想限制位数或取值范围是做不到的，只能自己再判一次。

## 什么时候不用它

`nova.validation` 面向的是**扁平的、以字符串为出口**的 JSON 对象：嵌套结构、数组、带格式的类型（邮箱、日期）都得先自己解开。用 `schema=` 在注册路由时声明时，这份校验也会成为 `/docs` 里该接口 `requestBody` 的数据源（校验与文档同源，见 [openapi.md](openapi.md)）；若只在 handler 内手动 `validate()`，则不参与文档生成。
