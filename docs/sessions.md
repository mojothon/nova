# Server-Side Sessions(服务端会话)

Nova 自 0.11.0 起内置服务端会话:会话数据存放在服务器端(进程内存或 Redis),浏览器只持有一个不透明的**签名 Cookie**。Cookie 值形如 `<sid>.<b64url(hmac-sha256)>`,任何篡改都会在校验阶段被拒绝,不会触发存储查询。

## 启用

```python
from nova.app import Nova
from nova.session import mount_session

var app = Nova()

# secret 必须提供:建议 >= 32 字节随机值,来自环境变量/密钥管理服务,并定期轮换
mount_session(app, secret="change-me-to-a-long-random-value")
```

## 处理器内使用(Mojo,推荐)

会话状态存在 `req.scope` 里(请求级 Mojo 值槽),下面这几个函数一次 CPython 都不碰:

```python
from nova.session import (
    session_get_str, session_set_str, session_del_str, session_data,
    session_destroy, session_rotate, session_id,
)

# 写会话(首次写入才创建会话并下发 Cookie —— 惰性创建)
def login(req: NovaRequest) raises -> Response:
    session_set_str(req, "user", "42")
    session_set_str(req, "admin", "true")
    return text("logged in")

# 读会话:返回 Optional[String],缺键时 `opt` 为假
def me(req: NovaRequest) raises -> Response:
    var opt = session_get_str(req, "user")
    var user = String("guest")
    if opt:
        user = opt.value()          # Optional[String].value() 拿到的就是 String
    return text("hello " + user)

# 删键;整份读用 session_data(req) —— Dict[String, String] 的拷贝
def drop(req: NovaRequest) raises -> Response:
    session_del_str(req, "admin")
    return text("dropped")
```

## 处理器内使用(1.0 Python 桥)

`session_get` / `session_set` 仍在,但它们是**架在同一份 Mojo 状态上的桥**,不是第二份真相:
读回来的是文本(`"42"`、`"True"`,因为存储里存的就是文本);通过它写的会在持久化时折回(同样
需要 `session_touch`);**通过它删的键不会折回** —— 删除请用 `session_del_str`。

```python
from nova.session import (
    session_get, session_set,
    session_destroy, session_rotate, session_id,
)

# 写会话(首次写入时才创建会话并下发 Cookie——惰性创建)
def login(req: NovaRequest) raises -> Response:
    session_set(req, "user", PythonObject("42"))
    session_set(req, "admin", PythonObject(True))
    return text("logged in")

# 读会话
def me(req: NovaRequest) raises -> Response:
    var sess = session_get(req)   # dict 风格 PythonObject
    var user = "guest"
    try:
        user = String(sess["user"])
    except:
        pass
    return text("hello " + user)

# 登出
def logout(req: NovaRequest) raises -> Response:
    session_destroy(req)          # 删除存储条目 + 使 Cookie 过期
    return text("bye")

# 轮换会话 id(防会话固定;登录成功/提权后建议调用)
def elevate(req: NovaRequest) raises -> Response:
    session_rotate(req)
    return text("ok")
```

## API 一览

| 函数 | 说明 |
| --- | --- |
| `mount_session(app, ...)` | 注册会话中间件,返回 `MiddlewareHandler` |
| `session_get_str(req, key)` | 读一个值,`Optional[String]`(缺键为空);**不碰 CPython** |
| `session_set_str(req, key, value)` | 写文本值并标记修改 |
| `session_del_str(req, key)` | 删除一个键并标记修改 |
| `session_data(req)` | 整份会话的 `Dict[String, String]` 拷贝 |
| `session_get(req)` | 返回会话数据 dict(惰性创建,读写皆可;1.0 桥) |
| `session_set(req, key, value)` | 写入键值并标记修改 |
| `session_touch(req)` | 仅标记修改(手动改过 dict 后调用) |
| `session_destroy(req)` | 销毁会话:删存储 + 下发过期 Cookie |
| `session_rotate(req)` | 更换会话 id(旧 id 立即失效,数据保留) |
| `session_id(req)` | 当前会话 id(无会话时为 `""`) |

## 配置参数

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `cookie_name` | `"sid"` | Cookie 名 |
| `secret` | 必填 | 签名密钥(>=32 字符随机值) |
| `max_age` | `604800`(7 天) | 会话 TTL,秒 |
| `secure` | `true` | 仅 HTTPS 下发 Cookie |
| `http_only` | `true` | 禁止 JS 读取(`HttpOnly`) |
| `same_site` | `"Lax"` | SameSite 策略 |
| `backend` | `"memory"` | `"memory"` 或 `"redis"` |
| `redis` | `"127.0.0.1:6379"` | Redis 地址(`host:port`) |

`secure` 自 2.0 起默认 `true`（V2-15 的安全默认值翻转）：**代价写在前面** —— 纯 HTTP 的开发环境收不到会话 Cookie（浏览器不回传，`localhost` 上表现为「登录不上」），本地开发请 `mount_session(app, secret=..., secure=False)`。生产请保留默认，并与 `SameSite=Strict/Lax` 组合使用。

## 后端选型

**memory(默认)**:会话存于**本次 `mount_session` 自己那份**内存存储,TTL 按**单调时钟**计量:
读取时惰性过期,写入时顺带清扫(每 64 次写入扫一次;表超过 4096 条时按几何阈值再扫,
`SessionMemory.sweep()` 可手动触发)。清扫不是可选项 —— 被遗弃的会话(不再回访的访客、
不带 cookie 却持续 touch 的机器人)永远等不到那次「读取时过期」,光靠惰性过期会一直占着内存
直到进程退出,增长完全由流量驱动。按单调时钟则是为了让过期不受墙上时钟回拨(NTP 校正、
虚机快照还原)影响 —— 回拨曾让已过期的会话继续有效,过期是安全控制,不能跟着墙上时钟走。它是
install 级而不是进程级 —— 同进程里挂两个 app(哪怕共用同一个 secret)也读不到对方的会话。
进程重启即失效,多 worker 之间不共享。适合单进程部署与测试。

**redis**:会话写入 `nova:session:<sid>` 键,TTL 由 Redis 原生管理。连接复用方式与 `RedisResponseCache` 一致(连接 fd 停靠 `sys._nova_session_redis_fd`)。**多 worker / 多节点部署必须使用 Redis 后端**,否则同一用户在不同 worker 上会被视为不同会话。

```python
mount_session(app, secret=..., backend="redis", redis="10.0.0.5:6379")
```

## 安全说明

- Cookie 签名使用 HMAC-SHA256(`flare.crypto.hmac`),验签失败直接按新会话处理,不查询存储。
- 会话 id 为 128 位随机值(`/dev/urandom`),不可预测。
- `secret` 泄露 = 会话伪造能力。请从环境变量注入,并建立轮换机制(轮换后旧会话自然失效)。
- 内存后端不做主动清理(惰性过期),高并发写会话场景建议使用 Redis 后端或调低 `max_age`。

## 与其它中间件

`mount_session` 返回的 `MiddlewareHandler` 可按 `app.add_middleware` 的既有顺序与其他中间件组合;`session_*` 助手函数在处理器内可用,不依赖处理器签名。
