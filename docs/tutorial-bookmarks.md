# Nova Bookmarks: 带登录的书签应用教程

这是 Nova 的第二篇实战教程,也是第一篇**浏览器侧**教程。你将用 Nova 从零写一个真正可以注册、登录、增删书签的 Web 应用,亲手把下面这些能力逐个点亮:

1. **页面**:Jinja2 模板 + 静态资源,渲染真正的 HTML;
2. **数据**:Nova ORM 定义模型、建表、增删查;
3. **会话**:signed cookie + 服务端存储,注册 / 登录 / 登出;
4. **CSRF**:给每个 POST 上 Synchronizer Token;
5. **记住我**:14 天 JWT cookie + 中间件自动登录;
6. **i18n**:中英文界面切换;
7. **数据完整性**:唯一索引 + 按列查询,「重名注册」由数据库说「不」——
   外加 13 项端到端断言收尾。

与第一篇(todo 教程,纯 API)不同,这一篇的代码在浏览器里可见、可点、可提交。它也是 Nova「全栈能力」的巡礼:ORM、会话、JWT、中间件、模板、i18n、测试,全都长在一个进程里。

## 你会需要什么

- 一个能跑 Nova 0.13 的环境。教程工程自带 `pixi.toml`,用 pixi 即可:
  `pixi install` 之后,所有命令走 `pixi run`。
- 基础知识:Mojo 1.0 语法(结构体、`fn`/`def`、`raises`)、Python 互操作
  (`Python.evaluate`、`PythonObject`)。如果你是从零开始,建议先读
  第一本 todo 教程建立感觉。
- 一个现代浏览器(看效果)和一个终端(跑服务、跑测试)。

## 你要构建什么

**Nova Bookmarks**:每个用户拥有自己的书签列表。七章走完,你有一个:

- 落地页:未登录看到「注册 / 登录」入口,已登录看到「去我的书签」;
- 注册页:用户名唯一性校验(应用层预检 + 数据库唯一索引双层防线)、
  邮箱形状校验、密码长度校验,错误回显表单;
- 登录页:密码校验、可勾选「记住我」(14 天免登录);
- 书签页:登录后可见,列出自己的书签,可新增、可删除;
- 中文 / English 界面一键切换,刷新保持;
- 13 项自动断言:注册 → 登录 → 增删书签 → 登出 → CSRF 拦截 → 记住我复活
  → 重复注册被拒,全部走真 HTTP(TestClient)验证。

完整工程与逐章快照都在 nova 仓库里:

```
docs/examples/bookmarks-tutorial/
├── pixi.toml            # 工程定义(nova 依赖 + run/build/test 任务)
├── ch1/src/             # 第一章快照:骨架(可独立编译)
├── ch2/src/             # 第二章快照:+ 模型/数据库/首页(可独立编译)
├── ch3/src/             # 第三章快照:+ 注册/登录/登出
├── ch4/src/             # 第四章快照:+ 书签 CRUD 与页面守卫
├── ch5/src/             # 第五章快照:+ CSRF 与记住我
├── ch6/src/             # 第六章快照:+ i18n 与端到端测试
├── src/                 # 终点态 = 第七章(+ 唯一索引/按列查询,含 test_bookmarks.mojo)
├── templates/           # Jinja2 模板(终版,i18n 词条版)
└── static/              # 静态资源(样式)
```

逐章快照只包含 `src/`,用来做「每章都编译得过去」的门禁;模板与静态资产在
教程中是渐进式改写的,仓库只保留终版。**建议读者跟着正文自己敲一遍**,
卡住时对照对应章的 `chN/src/`;想跑通全流程,直接看第七章的 `src/`。

## 七章地图

| 章 | 主题 | 你会点亮的能力 |
| --- | --- | --- |
| 1 | 骨架:第一个响应 | `Nova`、路由、中间件、错误兜底 |
| 2 | 数据与页面 | ORM 建表、Jinja2 模板、静态资源 |
| 3 | 账号:注册与登录 | 会话中间件、bcrypt 哈希、`redirect` |
| 4 | 我的书签 | 页面守卫、表单处理、外键归属 |
| 5 | 给 POST 上锁 | CSRF Synchronizer Token、JWT 记住我 |
| 6 | 多语言与回归 | i18n 词条、TestClient 端到端断言 |
| 7 | 数据完整性 | 唯一索引、`q.filter_eq` / `find_by_id` 精确查询 |

每一章结尾都有「现在运行它」与「常见坑」。

---

## 第一章 骨架:第一个响应

先不碰模板和数据库,把应用的「外壳」立起来:Nova 实例、一条兜底中间件、
一个返回纯文本的首页路由。它会告诉你 Nova 应用的最小形态,以及中间件
的洋葱模型长什么样。

### 1.1 工程文件

教程的 `pixi.toml` 声明了对 Nova 的依赖与三个任务:

```toml
[project]
name = "nova-bookmarks-tutorial"
version = "0.1.0"
channels = ["https://repo.prefix.dev/modular-community"]
platforms = ["linux-64"]

[dependencies]
nova = ">=0.13.0,<0.14"

[tasks]
run = "mojo run src/main.mojo"
build = "mojo build src/main.mojo -o build/bookmarks"
test = "mojo run src/test_bookmarks.mojo"
```

`pixi install` 之后,`pixi run mojo build` 使用的就是与教程兼容的 Nova
0.13。依赖本机内核源码开发的读者,也可以把仓库 `src/` 用 `-I` 指进来,
行为一致。

### 1.2 main.mojo:装配一切的地方

第一章的 `src/main.mojo` 只有三个部分:兜底中间件、一条路由、启动。

```mojo
"""Nova Bookmarks —— 第一章:骨架.

一个最小的 Nova 应用:一条兜底中间件(recovery),一个返回纯文本的首页。
数据库、模板、会话、账号都在后面的章节补上——先把「能跑起来」的形状定住。
"""

from nova.app import Nova
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text


def _recovery(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """最外层兜底:未捕获异常变成 500 页面,而不是裸崩溃。"""
    try:
        return pipeline.next(req^)
    except:
        print("[bookmarks] 未处理的异常 -> 500")
        return text("Something went wrong.", 500)


def build_app() raises -> Nova:
    """组装应用:兜底中间件 + 一条首页路由。"""
    var app = Nova()

    # 中间件按添加顺序包成洋葱,兜底在最外层。
    app.add_middleware(MiddlewareHandler(_recovery))

    # GET / -> index 处理器。
    app.get("/", lambda req: text("Bookmarks is coming."))

    return app^


def main() raises:
    var app = build_app()
    print("Nova Bookmarks(第一章)运行在 http://127.0.0.1:8000")
    app.run(
        host="127.0.0.1",
        port=8000,
        reuse_port=True,
        graceful_shutdown_ms=3_000,
    )
```

逐行看:

- `Nova()` 是应用的根。`app.get("/", handler)` 把 `GET /` 交给 handler;
  handler 的签名是 `(NovaRequest) raises -> Response`,这里直接用 lambda。
- `MiddlewareHandler(_recovery)` 把一个普通函数包装成中间件。Nova 的
  中间件是**洋葱模型**:请求从外层依次进入,响应从里层依次返回。
  `_recovery` 是洋葱最外层——它调 `pipeline.next(req^)` 放行,一旦里层
  有人抛异常,它兜住并返回 500 文本。
- 注意 handler 的中间件签名里 `req^` 是 move 语义:请求是值类型,放行
  时把它移交出去。
- `return app^`:`Nova` 不是隐式可拷贝类型,返回值要用 `^` 转移所有权。
- `app.run(...)`:`reuse_port=True` 允许多进程共享端口(那是多 worker 的事,
  教程里单进程即可);`graceful_shutdown_ms` 是收到退出信号后的优雅关闭窗口。

### 1.3 现在运行它

```bash
pixi run mojo run src/main.mojo
# Nova Bookmarks(第一章)运行在 http://127.0.0.1:8000
```

另开一个终端验证:

```bash
curl -i http://127.0.0.1:8000/
# HTTP/1.1 200 OK
# Bookmarks is coming.
```

如果你故意在 handler 里抛个异常(比如把 lambda 换成会 raise 的函数),
你会看到兜底中间件把它变成 `HTTP/1.1 500` + `Something went wrong.`,
进程不会崩。这就是 `_recovery` 的意义:浏览器用户永远不该看到裸错误页。

### 1.4 常见坑

- **`return app^` 写错成 `return app`**:编译器会告诉你
  `'Nova' is not implicitly copyable`。值类型跨函数返回一律 `^`。
- **中间件里 `pipeline.next(req^)` 之后就不能再用 `req`**:所有权已移交。
  需要读请求数据就提前拷贝出来。
- **handler 忘写 `raises -> Response`**:路由注册要求 handler 是
  `(NovaRequest) raises -> Response` 形状,签名不符编译不过。

第二章开始,响应将不再是纯文本。

---

## 第二章 数据与页面

书签应用的核心数据是「用户」和「书签」两张表。本章完成三件事:用 Nova
ORM 定义模型;写一个 `db` 模块负责建表与取连接;把首页从纯文本升级成
Jinja2 模板渲染的 HTML 页面(首次引入模板与静态资源)。

### 2.1 模型:models.mojo

Nova ORM 的模型是一个普通结构体,只要实现四个成员就可以被
`engine.save` / `engine.find_all` 使用:表名、列名、列值、以及给列表用的
追加方法。这里的 `t` 类型形参是列值的具体类型。

```mojo
"""数据模型:用户与书签.

Nova ORM 的模型就是普通 struct:提供 table_name / columns / values 三个
静态接口和一个 append 方法,engine 就能对任意模型做建表与增删查。
Bookmark.user_id 是外键(users.id),建表时用 create_table_with_fks 声明。
"""

from std.python import Python, PythonObject


class User:
    """已注册用户。password_hash 用 nova.security.hash_password 生成(bcrypt)。"""

    alias t = String

    var username: String
    var email: String
    var password_hash: String

    fn __init__(inout self):
        self.username = ""
        self.email = ""
        self.password_hash = ""

    @staticmethod
    fn table_name() -> String:
        return "users"

    @staticmethod
    fn columns() -> PythonObject:
        var cols = Python.list()
        _ = cols.append(PythonObject("username"))
        _ = cols.append(PythonObject("email"))
        _ = cols.append(PythonObject("password_hash"))
        return cols

    @staticmethod
    fn values(rec: Self) -> PythonObject:
        var vals = Python.list()
        _ = vals.append(PythonObject(rec.username))
        _ = vals.append(PythonObject(rec.email))
        _ = vals.append(PythonObject(rec.password_hash))
        return vals

    fn append(inout self, vals: PythonObject) raises:
        self.username = String(vals[0])
        self.email = String(vals[1])
        self.password_hash = String(vals[2])


class Bookmark:
    """一条书签。user_id 指向 users.id,查询与删除都以它为归属边界。"""

    alias t = String

    var user_id: Int
    var title: String
    var url: String

    fn __init__(inout self):
        self.user_id = 0
        self.title = ""
        self.url = ""

    @staticmethod
    fn table_name() -> String:
        return "bookmarks"

    @staticmethod
    fn columns() -> PythonObject:
        var cols = Python.list()
        _ = cols.append(PythonObject("user_id"))
        _ = cols.append(PythonObject("title"))
        _ = cols.append(PythonObject("url"))
        return cols

    @staticmethod
    fn values(rec: Self) -> PythonObject:
        var vals = Python.list()
        _ = vals.append(PythonObject(rec.user_id))
        _ = vals.append(PythonObject(rec.title))
        _ = vals.append(PythonObject(rec.url))
        return vals

    fn append(inout self, vals: PythonObject) raises:
        self.user_id = Int(py=vals[0])
        self.title = String(vals[1])
        self.url = String(vals[2])
```

要点:

- `table_name()` 决定表名,`columns()` 与 `values(rec)` 决定写哪几列;
  `append` 把一行查询结果回填进结构体(Nova ORM 内部用它把行变成对象)。
- id 列由 ORM 自动处理:主键自增,模型里不用声明。
- `User` 的 `alias t = String`:列值统一走字符串互操作。

### 2.2 数据库引导:db.mojo

Nova ORM 的 `Engine.connect(dsn)` 一条调用就完成连接。难点在**进程级状态**:
Mojo 1.0 不允许模块级可变 `var`,而数据库连接必须在多个 handler 之间共享。
解决方案是把它钉在 Python 的 `sys` 模块上——Python 模块是可变对象,可以
随时加属性,任何 Mojo 代码都能取回。

```mojo
"""数据库引导 —— 连接、建表,并把连接句柄钉在 Python sys 模块上.

为什么钉在 sys 上?Mojo 1.0 不允许模块级可变 var(没有进程级全局变量)。
但 Python 模块是可变对象——把连接存成 sys 的一个属性,任何 handler
都能取回它。

WAL 模式与外键由 SQLiteDriver.connect() 自动开启。bookmarks 表带
显式外键约束:先建 users 表,再以 create_table_with_fks 建 bookmarks。
"""

from std.python import Python, PythonObject

from nova.orm import Engine, SQLiteDriver

from app.models import User, Bookmark


def init_db(dsn: String = "sqlite:///bookmarks.db") raises:
    """启动时调用一次:连接、建表、钉住连接。"""
    var engine = Engine.connect(dsn)

    # isolation_level = None 表示 autocommit:每条 SQL 立即落盘。
    engine.driver._conn.isolation_level = Python.none()

    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。
    engine.create_all[User]()

    var fks = Python.list()
    _ = fks.append(PythonObject("FOREIGN KEY (user_id) REFERENCES users(id)"))
    engine.create_table_with_fks[Bookmark](fks)

    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_conn = engine.driver._conn
    sys_mod._bmk_path = engine.driver._db_path


def get_engine() raises -> Engine:
    """从钉住的连接重建一个轻量 Engine(零连接泄漏)。"""
    var sys_mod = Python.import_module("sys")
    var conn = sys_mod._bmk_conn
    var db_path = String(sys_mod._bmk_path)
    return Engine(SQLiteDriver(db_path, conn))
```

三个设计点值得记下:

- **autocommit**:`engine.driver._conn.isolation_level = Python.none()`
  让每条 SQL 立即生效。教程里用 Python 侧自带的 SQLite 驱动配合测试,
  这个设置保证注册后立刻能查到。
- **建表幂等**:`create_all[User]()` 内部是 `CREATE TABLE IF NOT EXISTS`;
  `create_table_with_fks[Bookmark](fks)` 声明外键约束,供数据库强制
  user_id 必须指向存在的用户。
- **get_engine() 每次重建**:从钉住的连接对象重新构造轻量 `Engine`。
  为什么不保存一个全局 engine?因为 `Engine` 的方法大多是 `inout`/mut 的,
  跨 handler 共享可变引擎容易踩所有权坑;每次按需重建既简单又无连接泄漏
  (SQLite 连接对象本身是钉住的)。

### 2.3 首页视图:views.mojo

`db` 只负责连接,页面逻辑进 `views`。第二章的 `views.mojo` 只有一个动作:
渲染首页。它确立了后续所有页面共享的三件套:`_dict_set`(给 Python dict
塞键值)、`_render`(Jinja2 渲染)、`_ctx`(公共上下文)。

```mojo
"""第二章:首页 —— 第一次使用 Jinja2 模板.

模型与数据库已就位;本章页面只渲染一个落地页,还没到登录分支
(第三章才有会话)。公共上下文 _ctx 固定包含 page 与 user 两个键,
之后每章往里加键,模板逐步长胖。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.template import TemplateResponse

from app.auth import current_username

from app.db import init_db


def _dict_set(d: PythonObject, k: String, v: PythonObject) raises:
    """往 Python dict 里放一个键值。"""
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        d, PythonObject(k), v
    )


def _render(name: String, ctx: PythonObject, status: Int = 200) raises -> Response:
    """渲染 templates/ 下的 Jinja2 模板为响应。"""
    return TemplateResponse.jinja2(name, ctx, status=status)


def _ctx(req: NovaRequest, page: String) raises -> PythonObject:
    """公共上下文:当前页标识 + 登录用户(第二章还没会话,恒为空)。"""
    var d = Python.dict()
    _dict_set(d, "page", PythonObject(page))
    _dict_set(d, "user", PythonObject(current_username(req)))
    return d


def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 落地页。"""
    var d = _ctx(req, "index")
    return _render("templates/index.html", d)
```

这里首次出现两个关键决策:

- **为什么用 Python dict 传上下文**:Nova 0.13 的
  `TemplateResponse.jinja2(name, ctx, status)` 接受 Python dict 作为模板
  上下文。Jinja2 在 Python 侧求值,Mojo 对象(尤其结构体属性)不能直接
  进模板,所以先包成 dict。
- **`_dict_set` 为什么这么绕**:`Python.evaluate` 只接受单个表达式,所以
  「给 dict 赋值」也得是一个 lambda。这句会伴随整个教程,每章都在用。

> 注意:第二章快照的 `views.mojo` 其实还没有 `auth` 模块 —— 正文为了
> 保持 6 章演进连贯,提前给出了最终形态的 `_ctx`。读者跟到第三章
> 自然明白 `current_username` 从哪来。第二章快照里对应的是简化版。

### 2.4 模板与静态资源

模板放在工程根 `templates/`。第二章只需要两个文件:`base.html`(全站
骨架)与 `index.html`(落地页)。这里给出第二章的初始版本 —— 英文硬编码,
没有 i18n,也没有登录分支(第三章加)。

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Nova Bookmarks</title>
  <link rel="stylesheet" href="/static/app.css">
</head>
<body>
  <nav class="topbar">
    <div class="wrap topbar-inner">
      <a class="brand" href="/">Nova Bookmarks</a>
      <div class="nav-actions">
        <a class="btn ghost" href="/register">Register</a>
        <a class="btn ghost" href="/login">Log in</a>
      </div>
    </div>
  </nav>
  <main class="wrap main">
    {% block content %}{% endblock %}
  </main>
  <footer class="wrap footer">A Nova tutorial app.</footer>
</body>
</html>
```

`base.html` 定义「页面骨架 + 内容插槽」:`{% block content %}` 是 Jinja2
的继承点,子模板用 `{% extends "base.html" %}` 填空。顶栏先写死两个按钮,
第三章出现会话后,`nav-actions` 会根据登录态切换成「登出」。

```html
{% extends "base.html" %}

{% block content %}
<div class="hero">
  <h1>Save what you want to read again.</h1>
  <p class="lead">
    Bookmarks lets you keep a personal list of links.
    Create an account to start.
  </p>
  <div class="hero-actions">
    <a class="btn" href="/register">Create an account</a>
    <a class="btn ghost" href="/login">Log in</a>
  </div>
</div>
{% endblock %}
```

静态样式在 `static/app.css`,`main.mojo` 里挂载:

```mojo
app.mount_static("/static", StaticFiles("static/"))
```

URL 前缀 `/static` 映射到磁盘目录 `static/`。因为模板里写的是
`/static/app.css`,浏览器请求 `/static/app.css` 时 Nova 直接从该目录吐文件。

### 2.5 main.mojo:第二章的装配

```mojo
"""Nova Bookmarks —— 第二章:数据与页面.

在第一章骨架之上:init_db 建表;首页改为 Jinja2 渲染;
挂载 /static 静态资源。会话与账号功能下一章登场。
"""

from nova.app import Nova
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.static import StaticFiles

from app.db import init_db
from app.views import index_page


def _recovery(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """最外层兜底:未捕获异常变成 500 页面,而不是裸崩溃。"""
    try:
        return pipeline.next(req^)
    except:
        print("[bookmarks] 未处理的异常 -> 500")
        return text("Something went wrong.", 500)


def build_app() raises -> Nova:
    """组装应用:建表、兜底、静态与首页路由。"""
    init_db()

    var app = Nova()
    app.add_middleware(MiddlewareHandler(_recovery))
    app.mount_static("/static", StaticFiles("static/"))

    app.get("/", index_page)
    return app^


def main() raises:
    var app = build_app()
    print("Nova Bookmarks(第二章)运行在 http://127.0.0.1:8000")
    app.run(
        host="127.0.0.1",
        port=8000,
        reuse_port=True,
        graceful_shutdown_ms=3_000,
    )
```

模板路径 `"templates/index.html"` 是**相对当前工作目录**的。运行教程工程时
cwd 在工程根,`templates/` 与 `static/` 都在那里,所以解析没问题。

### 2.6 现在运行它

```bash
pixi run mojo run src/main.mojo
```

浏览器打开 http://127.0.0.1:8000/:你看到带样式的落地页,顶栏有两个按钮。
同时工程根多出一个 `bookmarks.db` —— SQLite 数据库文件,`users` 与
`bookmarks` 两张表已建好:

```bash
sqlite3 bookmarks.db ".tables"
# bookmarks  users
```

### 2.7 常见坑

- **模板 404**:`TemplateResponse.jinja2("templates/index.html", ...)`
  路径写错、或 cwd 不在工程根,会得到模板找不到的错误。运行时务必让
  cwd 落在 `pixi.toml` 同级。
- **`Python.dict()` 塞不进对象**:dict 赋值必须走 `_dict_set` 那个 lambda,
  直接写 `d["k"] = v` 的 Python 语法在 Mojo 里不存在。
- **db 文件路径不对**:`sqlite:///bookmarks.db` 是相对 cwd 的。测试与
  服务必须从同一目录启动,否则各自建一个库,互相看不到数据。

第三章,页面开始「认人」。

---

## 第三章 账号:注册、会话与登录

第二章的页面谁都能看,但没有「你是谁」的概念。本章装上有状态 Web 应用
的核心:会话。你要做三件事——把会话中间件挂上;实现注册(校验 +
bcrypt 哈希 + 入库 + 自动登录);实现登录 / 登出;首页根据登录态切换文案。

### 3.1 会话是什么

HTTP 是无状态的,「登录了」需要一点东西让后续每个请求都记得你。Nova 的
做法是 **signed cookie + 服务端存储**:

- 登录成功后,服务端生成一条会话记录(存在内存/Redis),同时下发一个
  cookie,里面是会话 id + 签名;
- 之后的每个请求带着 cookie,会话中间件验签、取回会话对象,handler 就能
  通过 `session_get(req)` 读到会话内容;
- 会话内容默认不放在 cookie 里(避免客户端篡改与体积问题),真正敏感数据
  在服务端。

装配一行搞定:

```mojo
from nova.session import mount_session

_ = mount_session(app, secret=_secret())
```

`_secret()` 是签名密钥。密钥要稳定(重启服务后旧 cookie 仍可验签)、要保密
(谁拿到谁就能伪造会话)。教程里从环境变量 `BOOKMARKS_SECRET` 读,缺省用
演示兜底值。

```mojo
def _secret() raises -> String:
    """签名密钥:优先环境变量 BOOKMARKS_SECRET,本地演示用兜底值。"""
    var env = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return String(
        env(
            PythonObject("BOOKMARKS_SECRET"),
            PythonObject("dev-only-secret-change-me-0123456789abcdef"),
        )
    )
```

挂载之后,页面代码读会话、写会话的方式非常直接:

```mojo
from nova.session import session_get, session_set, session_rotate, session_destroy

var sess = session_get(req)
var v = sess.get("user_id", PythonObject(""))   # 读:不存在给默认值
session_set(req, "user_id", PythonObject("7"))  # 写
session_rotate(req)      # 换新的 session id(防会话固定攻击)
session_destroy(req)     # 登出:删掉服务端会话
```

### 3.2 auth.mojo:把「当前用户」封装成原语

`session_get` / `session_set` 是通用原语,业务层不该到处裸写键名。教程把
账号语义封装成 `auth` 模块,页面只管调 `current_user_id(req)` 这类函数:

```mojo
"""第三章:会话基础 —— 登录态读写与用户查询.

会话数据由 mount_session(main.mojo)挂载的签名 Cookie + 服务端存储
提供。本模块把「当前用户是谁」封装成几个原语,页面视图直接调用。

模块级可变状态在 Mojo 1.0 里不可行,因此会话状态全部挂在 req 上,
通过 nova.session 的 session_get / session_set 读写。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.session import session_destroy, session_get, session_rotate, session_set

from app.db import get_engine
from app.models import User


def is_some(v: PythonObject) raises -> Bool:
    """判断 Python 对象不是 None。"""
    var hit = Python.evaluate("lambda x: x is not None")(v)
    return Int(py=Python.int(hit)) != 0


def session_str(req: NovaRequest, key: String) raises -> String:
    """读会话里字符串值;键不存在时返回空串。"""
    var sess = session_get(req)
    var v = sess.get(key, PythonObject(""))
    return String(v)


def current_user_id(req: NovaRequest) raises -> String:
    """当前登录用户的 id(未登录为空串)。"""
    return session_str(req, "user_id")


def current_username(req: NovaRequest) raises -> String:
    """当前登录用户的用户名(未登录为空串)。"""
    return session_str(req, "username")


def login_user(req: NovaRequest, uid: Int, username: String) raises:
    """把登录态写进会话,并旋转 session id(防会话固定)。"""
    session_set(req, "user_id", PythonObject(String(uid)))
    session_set(req, "username", PythonObject(username))
    session_rotate(req)


def logout_user(req: NovaRequest) raises:
    """销毁服务端会话。"""
    session_destroy(req)


def find_user_by_username(name: String) raises -> PythonObject:
    """按用户名找用户;命中返回 (id, username, email, password_hash)。"""
    var engine = get_engine()
    var rows = engine.find_all[User]()
    return Python.evaluate(
        "lambda rows, n: next((r for r in rows if r[1] == n), None)"
    )(rows, PythonObject(name))
```

三个细节值得展开:

- **`is_some`**:`find_user_by_username` 用 `next(..., None)` 返回「命中或
  None」。判断「找到没」不能直接 `== None`(PythonObject 比较的坑),所以
  用 lambda 问 `x is not None`,再转 Int 判断。
- **`find_user_by_username` 为什么扫全表**:这是教程的诚实之处——没有教
  你假装写了索引。真实工程里这行应该换成按 username 的索引查询;
  Nova ORM 查询器(`q.filter_eq`)可以做到,后续教程会讲。
- **`login_user` 里 `session_rotate`**:登录成功(身份边界变化)时换掉
  session id,防会话固定攻击。这是教程里第一个「看起来多余但必须做」的安全
  动作,第五章的 CSRF 是第二个。

### 3.3 views.mojo:注册、登录、登出

`auth` 封装了状态,`views` 编排页面流程。注册是重点:校验三件事(用户名
非空且未被占用、邮箱形状、密码长度),全过才建号。密码永远只存哈希:

```mojo
from nova.security import hash_password, verify_password

def register_post(req: NovaRequest) raises -> Response:
    """POST /register —— 校验、建号、自动登录。"""
    var fd = req.form()
    var username = _field(fd, "username")
    var email = _field(fd, "email")
    var password = _field(fd, "password")

    var errors = Python.list()
    if username == "":
        _ = errors.append(PythonObject("Username is required."))
    elif is_some(find_user_by_username(username)):
        _ = errors.append(PythonObject("That username is already taken."))
    if not _valid_email(email):
        _ = errors.append(PythonObject("Please enter a valid email address."))
    if len(password.bytes()) < 6:
        _ = errors.append(PythonObject("Password must be at least 6 characters."))

    if len(errors) > 0:
        var d = _ctx(req, "register")
        _dict_set(d, "errors", errors)
        _dict_set(d, "old_username", PythonObject(username))
        _dict_set(d, "old_email", PythonObject(email))
        return _render("templates/register.html", d, status=422)

    var u = User()
    u.username = username
    u.email = email
    u.password_hash = hash_password(password)
    var engine = get_engine()
    var new_id = engine.save[User](u)

    login_user(req, new_id, username)
    return redirect("/", 303)
```

这个 handler 是后面所有 POST 的模板,先记下它的骨架:**取表单 → 校验 →
失败重渲染(带错误与旧值,422)→ 成功落库 → 改会话 → 303 重定向**。
等第五章加了 CSRF 后,唯一的变化是开头多一行 token 校验。

细节:

- `req.form()` 返回解析好的 `FormData`;`_field` 是封装,取不到就空串。
- `hash_password(password)` 返回 bcrypt 哈希 —— **永远不要存明文**。
- `_valid_email` 只做最朴素的形状检查(有一个 `@` 且其后有 `.`),够教学,
  不冒充生产级邮箱校验。
- `redirect("/", 303)`:`303 See Other` 是「POST 之后去 GET 别处」的
  标准语义,顺便防刷新重复提交。
- 失败分支返回 `status=422`(Unprocessable),并把用户填过的值回填给模板
  (`old_username` / `old_email`),表单不丢输入 —— 这是表单 UX 的基本功。

登录 handler 对称:查用户 → `verify_password` 核对哈希 → 失败 401 重渲染,
成功 `login_user` + 重定向。注意「用户名或密码错误」是**同一句文案**,
不告诉攻击者用户名是否存在:

```mojo
def login_post(req: NovaRequest) raises -> Response:
    """POST /login —— 校验口令,成功则建立会话。"""
    var fd = req.form()
    var username = _field(fd, "username")
    var password = _field(fd, "password")
    var row = find_user_by_username(username)

    var ok = False
    var uid = 0
    if is_some(row):
        var uid_py = Python.int(row[0])
        uid = Int(py=uid_py)
        ok = verify_password(password, String(row[3]))

    if not ok:
        var d = _ctx(req, "login")
        var errs = Python.list()
        _ = errs.append(PythonObject("Wrong username or password."))
        _dict_set(d, "errors", errs)
        _dict_set(d, "old_username", PythonObject(username))
        return _render("templates/login.html", d, status=401)

    login_user(req, uid, username)
    return redirect("/", 303)
```

登出是最短的 handler:销毁会话,回首页。

```mojo
def logout_post(req: NovaRequest) raises -> Response:
    """POST /logout —— 销毁会话并回首页。"""
    logout_user(req)
    return redirect("/", 303)
```

首页也升级了:根据登录态渲染不同内容(`signed_in` 交给模板分支):

```mojo
def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 首页:根据登录态切换欢迎文案。"""
    var d = _ctx(req, "index")
    if current_user_id(req) == "":
        _dict_set(d, "signed_in", PythonObject(False))
    else:
        _dict_set(d, "signed_in", PythonObject(True))
    return _render("templates/index.html", d)
```

### 3.4 表单模板

`register.html` 与 `login.html` 结构相同:输入框 + 错误列表 + 提交按钮。
要点是错误回显 —— 顶部的 `{% if errors %}` 区块列出所有校验错误,输入框
的 `value` 用 `old_username` / `old_email` 回填:

```html
{% extends "base.html" %}

{% block content %}
<div class="card">
  <h1>Create an account</h1>
  {% if errors %}
  <ul class="errors">
    {% for e in errors %}<li>{{ e }}</li>{% endfor %}
  </ul>
  {% endif %}
  <form method="post" action="/register" novalidate>
    <label>
      Username
      <input name="username" value="{{ old_username or '' }}" required>
    </label>
    <label>
      Email
      <input type="email" name="email" value="{{ old_email or '' }}" required>
    </label>
    <label>
      Password
      <input type="password" name="password" required>
    </label>
    <button type="submit" class="btn">Create account</button>
  </form>
  <p class="muted">Already have an account? <a href="/login">Log in</a>.</p>
</div>
{% endblock %}
```

`{{ old_username or '' }}`:第一次打开表单时上下文里没有 `old_username`
键,Jinja2 的 `or ''` 兜底为空串,避免把 `None` 写进 value。

### 3.5 main.mojo:第三章的装配

相比第二章只多了一行 `mount_session`(放在 `_recovery` 之后、路由之前),
再补上账号相关的六条路由:

```mojo
"""Nova Bookmarks —— 第三章:账号(注册/登录/登出).

数据库、首页与静态资产沿用第二章;本章挂上会话中间件,并实现
/register / /login / /logout 三组路由。

CSRF、书签、多语言分别在后续章节登场。
"""

from nova.app import Nova
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.static import StaticFiles
from nova.session import mount_session

from app.db import init_db
from app.views import (
    index_page,
    login_page,
    login_post,
    logout_post,
    register_page,
    register_post,
)


def _secret() raises -> String:
    """签名密钥:优先环境变量 BOOKMARKS_SECRET,本地演示用兜底值。"""
    var env = Python.evaluate("lambda k, d: __import__('os').environ.get(k, d)")
    return String(
        env(
            PythonObject("BOOKMARKS_SECRET"),
            PythonObject("dev-only-secret-change-me-0123456789abcdef"),
        )
    )


def _recovery(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """最外层兜底:未捕获异常变成 500 页面,而不是裸崩溃。"""
    try:
        return pipeline.next(req^)
    except:
        print("[bookmarks] 未处理的异常 -> 500")
        return text("Something went wrong.", 500)


def build_app() raises -> Nova:
    """组装应用:数据库、兜底、会话、静态与账号路由。"""
    init_db()

    var app = Nova()

    # 兜底在最外层。
    app.add_middleware(MiddlewareHandler(_recovery))

    # 会话中间件(signed cookie + 服务端存储),账号功能都靠它。
    _ = mount_session(app, secret=_secret())

    # 静态资产:/static/app.css 等。
    app.mount_static("/static", StaticFiles("static/"))

    # ── 页面路由 ──
    app.get("/", index_page)
    app.get("/register", register_page)
    app.post("/register", register_post)
    app.get("/login", login_page)
    app.post("/login", login_post)
    app.post("/logout", logout_post)

    return app^


def main() raises:
    var app = build_app()
    print("Nova Bookmarks(第三章)运行在 http://127.0.0.1:8000")
    app.run(
        host="127.0.0.1",
        port=8000,
        reuse_port=True,
        graceful_shutdown_ms=3_000,
    )
```

中间件顺序是洋葱的逆序:先注册的在最外层。`_recovery` 兜底一切,
`mount_session` 在它里面一层 —— 会话先被恢复,路由处理器才能读到
`user_id`。第五章你会看到记住我中间件插在它们之间。

### 3.6 现在运行它

```bash
pixi run mojo run src/main.mojo
```

浏览器走一遍:注册(先故意填错几次看错误回显)→ 注册成功自动登录 →
首页顶栏变成「Log out」→ 点登出回匿名态。数据库里多了一行:

```bash
sqlite3 bookmarks.db "select id, username, email from users;"
# 1|ada|ada@example.com
```

注意 `password_hash` 字段:不要 `select *` 把哈希贴到聊天软件里。

### 3.7 常见坑

- **`len(password)` 报错**:Mojo 的 `String` 带 UTF-8 语义,`len()` 可能
  因为编码歧义报错。数字节用 `len(password.bytes())`。
- **注册后没登录上**:`login_user` 要在 `engine.save` **之后**调用 —— 它
  需要刚生成的 id;顺序反了你会把一个空 id 写进会话。
- **重启服务后 cookie 失效**:`_secret()` 用了兜底密钥时是稳定的;如果你
  每次启动生成随机密钥,重启即全员掉线。教学起见用固定兜底 + 环境变量
  覆盖,生产环境务必配强随机密钥。
- **`mount_session` 返回值必须接住**:它返回中间件处理器,直接裸调会被
  编译器警告未使用 —— 用 `_ = mount_session(...)` 明确「我知道、不用」。

第四章,书签们登场。

---

## 第四章 我的书签:守卫与增删查

账号有了,现在做核心业务:每个人维护自己的书签列表。本章引入三个新东西:
**页面守卫**(未登录的重定向)、**表单处理**的完整形态、以及**按归属过滤**
(只能看到/删掉自己的书签)。注册登录成功后,落脚点从 `/` 改为 `/bookmarks`。

### 4.1 页面守卫

「受保护页面」在 Nova 里朴素得惊人:handler 第一行检查 `current_user_id`,
为空就 `redirect("/login")`,没有装饰器、没有魔法:

```mojo
def bookmarks_page(req: NovaRequest) raises -> Response:
    """GET /bookmarks —— 当前用户的书签列表。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var d = _ctx(req, "bookmarks")
    _dict_set(d, "bookmarks", _bookmarks_for(current_user_id(req)))
    return _render("templates/bookmarks.html", d)
```

这就是「守卫」:不是某个框架黑科技,而是每个受保护 handler 的第一行契约。
第四章先在四个书签 handler 里手动写这行(教学价值:看清守卫是什么);
生产里可以进一步封装成一个中间件/装饰器,把「必须登录」从业务代码里
抽走 —— 教程点到为止。

### 4.2 只查自己的书签

书签列表不能查全表展示 —— 否则所有用户的书签会互相看见。归属过滤在
`_bookmarks_for(uid)` 里完成:查全表后在 Python 侧按 `user_id` 过滤,
再包成模板可遍历的 dict 列表:

```mojo
def _bookmarks_for(uid: String) raises -> PythonObject:
    """取出属于 uid 的书签,包成模板可遍历的 dict 列表。"""
    var engine = get_engine()
    var rows = engine.find_all[Bookmark]()
    var mine = Python.evaluate(
        "lambda rows, u: [r for r in rows if r[1] == u]"
    )(rows, PythonObject(Int(uid)))
    var items = Python.list()
    for i in range(len(mine)):
        var r = mine[i]
        var dd = Python.dict()
        _dict_set(dd, "id", r[0])
        _dict_set(dd, "title", r[2])
        _dict_set(dd, "url", r[3])
        _ = items.append(dd)
    return items
```

行 `r` 是元组 `(id, user_id, title, url)`,下标对应列序。为什么查全表再
过滤?和第三章 `find_user_by_username` 一样,这是教学工程的诚实:业务上
应该用索引查询;但把「过滤 + 遍历 + 包 dict」这套 ORM 互操作讲透,比
假装有索引更重要。

### 4.3 新增书签

`new_bookmark_page`(GET 表单页)+ `create_bookmark_post`(POST 落库)。
POST 的骨架你已经在第三章见过:取表单 → 校验 → 失败 422 重渲染 → 成功
`engine.save[Bookmark]` → 303 回去:

```mojo
def create_bookmark_post(req: NovaRequest) raises -> Response:
    """POST /bookmarks/new —— 校验并保存新书签。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var fd = req.form()
    var title = _field(fd, "title")
    var url = _field(fd, "url")

    var errors = Python.list()
    if title == "":
        _ = errors.append(PythonObject("Title is required."))
    if url == "" or not (url.startswith("http://") or url.startswith("https://")):
        _ = errors.append(PythonObject("URL is required and must start with http:// or https://."))

    if len(errors) > 0:
        var d = _ctx(req, "new")
        _dict_set(d, "errors", errors)
        _dict_set(d, "old_title", PythonObject(title))
        _dict_set(d, "old_url", PythonObject(url))
        return _render("templates/bookmark_form.html", d, status=422)

    var b = Bookmark()
    b.user_id = Int(current_user_id(req))
    b.title = title
    b.url = url
    var engine = get_engine()
    _ = engine.save[Bookmark](b)
    return redirect("/bookmarks", 303)
```

`b.user_id` 取自会话里的 `current_user_id` —— **归属永远来自登录态,不
来自表单**。这是整章最重要的安全习惯:表单里如果有 `user_id` 字段让你
填,攻击者就能把书签记到别人名下。

URL 校验只认 `http://` / `https://` 开头 —— 阻止 `javascript:` 之类的
伪协议(虽然模板转义已经挡了 XSS,纵深防御不嫌多)。

### 4.4 删除书签:先验归属,再删除

删除是最容易出安全事故的 handler:必须确认「这条书签属于当前用户」才
动手。第四章用一条 Python 侧的 `any(...)` 做归属断言,不满足直接 404
(不告诉调用者「有这条但你不许删」—— 404 比 403 泄露更少):

```mojo
def delete_bookmark_post(req: NovaRequest) raises -> Response:
    """POST /bookmarks/delete —— 只能删除属于当前用户的书签。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var fd = req.form()
    var id_s = _field(fd, "bookmark_id")
    var engine = get_engine()
    var rows = engine.find_all[Bookmark]()
    var mine = Python.evaluate(
        "lambda rows, i, u: any(r[0] == int(i) and r[1] == int(u) for r in rows)"
    )(rows, PythonObject(id_s), PythonObject(current_user_id(req)))
    if Int(py=Python.int(mine)) == 0:
        return text("Not found", 404)
    _ = engine.delete_by_id[Bookmark](Int(id_s))
    return redirect("/bookmarks", 303)
```

`engine.delete_by_id[Bookmark](id)` 是 Nova ORM 提供的按主键删除。归属
校验(any)发生在删除之前 —— 顺序错了等于没校验。

### 4.5 书签模板

书签页列出自己的书签,空列表给一个友好空态:

```html
{% extends "base.html" %}

{% block content %}
<div class="page-head">
  <h1>My bookmarks</h1>
  <a class="btn" href="/bookmarks/new">Add bookmark</a>
</div>

{% if bookmarks %}
<ul class="bookmark-list">
  {% for b in bookmarks %}
  <li class="bookmark-item">
    <div class="bookmark-main">
      <a class="bookmark-title" href="{{ b.url }}" target="_blank" rel="noopener">
        {{ b.title }}
      </a>
      <span class="bookmark-url">{{ b.url }}</span>
    </div>
    <form method="post" action="/bookmarks/delete" class="inline-form"
          onsubmit="return confirm('Delete this bookmark?');">
      <input type="hidden" name="bookmark_id" value="{{ b.id }}">
      <button type="submit" class="btn danger">Delete</button>
    </form>
  </li>
  {% endfor %}
</ul>
{% else %}
<p class="empty">No bookmarks yet. Add your first one!</p>
{% endif %}
{% endblock %}
```

这里埋了第五章的引子:每行的删除是一个 **POST 表单**。它已经带了
`bookmark_id` 隐藏字段,但还没有 CSRF token —— 第五章你会看到,这种
「登录用户浏览器里自动发出的 POST」正是 CSRF 攻击的靶子。

新增表单页 `bookmark_form.html` 与注册页同构:标题 + URL 两个输入,错误
回显 + 旧值回填,不赘述。

### 4.6 main.mojo:第四章的装配

路由表比第三章多了四个书签路由;`login_user` 们的落脚点改了 ——
第四章的 views 里注册/登录成功都 `redirect("/bookmarks", 303)`(快照见
`ch4/src/app/views.mojo`)。`main.mojo` 其余不变:

```mojo
# ── 页面路由 ──
app.get("/", index_page)
app.get("/register", register_page)
app.post("/register", register_post)
app.get("/login", login_page)
app.post("/login", login_post)
app.post("/logout", logout_post)
app.get("/bookmarks", bookmarks_page)
app.get("/bookmarks/new", new_bookmark_page)
app.post("/bookmarks/new", create_bookmark_post)
app.post("/bookmarks/delete", delete_bookmark_post)
```

### 4.7 现在运行它

```bash
pixi run mojo run src/main.mojo
```

浏览器走完整流程:注册 → 直接落在 `/bookmarks`(空态)→ 加两条书签 →
刷新还在(落库了)→ 删一条 → 登出后直接访问 `/bookmarks` 会被弹回
`/login`。用 curl 验证守卫:

```bash
curl -i http://127.0.0.1:8000/bookmarks
# HTTP/1.1 303 See Other
# Location: /login
```

### 4.8 常见坑

- **所有人都能互相删书签**:守卫只查「登录没」,归属校验(4.4)才是
  「这条是不是你的」。两行都写,缺一行都是洞。
- **表单提交后刷新又提交一遍**:POST 成功必须 303 重定向到 GET;
  直接渲染结果页,刷新就会重复 POST。
- **`Int(py=...)` 转来转去**:会话里 `user_id` 是字符串,SQLite 行里是
  int,模板要 int —— 跨层转换别省略,写错类型 Nova 会抛异常给你看。

第四章的书签「能用」,但**不安全**:所有 POST 都没防跨站请求伪造。
第五章就干这件事。

---

## 第五章 给 POST 上锁:CSRF 与记住我

第四章的 POST 有一个致命弱点:攻击者只要做一个恶意网页,诱导已登录的
用户浏览器向 `/bookmarks/delete` 发一个 POST(表单自动提交或图片请求),
就能在用户不知情时删掉书签 —— 浏览器会自动带上用户的会话 cookie,服务端
无从分辨「这个请求是用户点的,还是被第三方骗的」。

这就是 **跨站请求伪造(CSRF)**。防御之道是让每个 POST 带一个攻击者读不到
的凭证:登录用户有一个服务端才知道的随机 token,表单里放一份,提交时
比对。本章同时做第二件事:**记住我** —— 用 JWT 签发 14 天 cookie,
会话过期后自动复活登录态。

### 5.1 CSRF 为什么表单里要放 token

防御的思路是「能不能区分本网站发出的请求与第三方发出的请求」。cookie
自动带上,区分不了;但**页面里生成的隐藏字段**能区分 —— 第三方页面
读不到我们服务端会话里的随机 token。所以:

1. 会话里存一个随机 token(登录后生成);
2. 渲染每个表单时把它放进隐藏字段 `<input type="hidden" name="csrf_token">`;
3. 每个 POST handler 先比对提交值与会话值,**恒定时间比较**防时序侧信道。

这套叫 **Synchronizer Token Pattern**,是教科书级 CSRF 防御。Nova 内建
的 `nova.security.csrf` 走的是 header 形态(适合 API);传统 HTML 表单
场景我们自实现这套 —— 教学价值在于看清它每一环。

### 5.2 auth.mojo:token 与 JWT 记住我

第五章的 `auth.mojo` 在第三章基础上新增三组函数。先看 CSRF 组:

```mojo
"""第五章:在第三章 auth 之上,新增 CSRF token 与 JWT 记住我.

- CSRF:会话里存随机 token,Synchronizer Token 模式;
  nova.security.csrf 走 header 形态(适合 API),传统表单用本实现。
- 记住我:登录可选签发 14 天 JWT cookie(remember_me),会话丢失时由
  remember_me_auto 中间件自动重建登录态。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.cookie import Cookie, SameSite
from nova.http.responses import set_cookie
from nova.security import constant_time_compare, jwt_create, jwt_verify
from nova.session import session_destroy, session_get, session_rotate, session_set

from app.db import get_engine
from app.models import User

# 会话里存 CSRF token 的键名。
comptime CSRF_SESSION_KEY = "csrf_token"

# 记住我 cookie 的名字与有效期(14 天,秒)。
comptime REMEMBER_COOKIE = "remember_me"
comptime REMEMBER_TTL_SEC = 14 * 24 * 60 * 60


def app_secret() raises -> String:
    """返回装配时钉在 sys._bmk_secret 上的签名密钥(CSRF/JWT 共用)。"""
    var sys_mod = Python.import_module("sys")
    return String(sys_mod._bmk_secret)


def _random_hex(nbytes: Int = 32) raises -> String:
    """生成 nbytes 字节的随机 hex 串。"""
    var token = Python.evaluate(
        "lambda n: __import__('secrets').token_hex(n)"
    )(PythonObject(nbytes))
    return String(token)


def csrf_token_for(req: NovaRequest) raises -> String:
    """取(或首次生成)本会话的 CSRF token,并写回会话。"""
    var sess = session_get(req)
    var tok = sess.get(CSRF_SESSION_KEY, PythonObject(""))
    var t = String(tok)
    if t == "":
        t = _random_hex(32)
        session_set(req, CSRF_SESSION_KEY, PythonObject(t))
    return t


def csrf_valid(req: NovaRequest, submitted: String) raises -> Bool:
    """恒定时间比较提交值与会话值;会话为空或提交为空都算失败。"""
    if submitted == "":
        return False
    var sess = session_get(req)
    var expected = String(sess.get(CSRF_SESSION_KEY, PythonObject("")))
    if expected == "":
        return False
    return constant_time_compare(submitted, expected)
```

`_random_hex` 用 Python `secrets.token_hex` —— 密码学安全的随机源,
不是 `random`。`csrf_token_for` 是「懒生成」:第一次渲染表单时建 token
并写回会话,之后的请求都复用同一个(否则开了两个标签页,一个提交会废掉
另一个的 token —— 一个可接受的教学取舍)。

接下来是记住我。登录勾选时,服务端签发一个带签名的 JWT,装进 cookie;
cookie 本身不可篡改(签名),但**可被复制** —— 所以它叫「记住我」凭证,
等价于一个 14 天有效期的弱会话,不存服务端:

```mojo
from nova.security import jwt_create, jwt_verify

def build_remember_token(uid: Int, email: String) raises -> String:
    """签发 14 天 JWT:subject 是用户 id,附带 email 便于将来展示。"""
    return jwt_create(
        app_secret(),
        sub=str(uid),
        role="user",
        email=email,
        ttl_sec=REMEMBER_TTL_SEC,
    )


def remember_me_auto(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """会话中间件之后运行:会话为空但有合法 remember_me JWT 时自动登录。

    只在「未登录」时尝试;用户已主动登出(remember_me 已被清除)时,
    cookie 不存在,直接放行 —— 不会把登出变回登录。
    """
    try:
        var in_sess = session_get(req)
        if String(in_sess.get("user_id", PythonObject(""))) != "":
            return pipeline.next(req^)  # 已登录,不折腾
        var cookie = req.cookie(REMEMBER_COOKIE)
        if cookie == "":
            return pipeline.next(req^)  # 没有记住我 cookie
        var claims = jwt_verify(app_secret(), cookie)
        var uid = String(claims["sub"])
        var engine = get_engine()
        var rows = engine.find_all[User]()
        var u = Python.evaluate(
            "lambda rows, i: next((r for r in rows if str(r[0]) == i), None)"
        )(rows, PythonObject(uid))
        if Int(py=Python.evaluate("lambda x: x is not None")(u)) == 0:
            return pipeline.next(req^)  # 用户已被删除
        var username = String(u[1])
        session_set(req, "user_id", PythonObject(uid))
        session_set(req, "username", PythonObject(username))
        session_rotate(req)
        return pipeline.next(req^)
    except:
        # 签名无效 / 过期 / 任何异常:按匿名继续,不阻断请求。
        return pipeline.next(req^)
```

逐段拆解 `remember_me_auto`:

- 它是**中间件**(签名是 `(var req, pipeline)`),main.mojo 里挂在
  `mount_session` 之后 —— 它自己要用 `session_get`/`session_set` 重建
  登录态,所以必须在会话中间件内层。
- 第一道闸:会话里已有 `user_id`,直接放行。**已登录就绝不动 cookie**。
- `req.cookie(REMEMBER_COOKIE)`:读 cookie;没有就直接放行 —— 主动登出
  的人 cookie 已被清除,这里不会把「登出」变回「登录」。
- `jwt_verify(app_secret(), cookie)`:验签 + 验过期。失败抛异常 → 被
  最外层 `except` 吞掉,按匿名继续 —— **记住我失败不该 500**,顶多
  回到登录页。
- 验用户还活着(可能已被删),然后 `session_set` 重建登录态 +
  `session_rotate`。到这里,浏览器里没会话但有合法 JWT 的请求,已被静默
  登录 —— 这就是「会话过期了但 14 天内访问一次就自动续上」。

### 5.3 views.mojo:每个 POST 的第一行

第五章的 views 相比第四章只改两类地方:

**第一,**每个 POST handler 第一行校验 token:

```mojo
def register_post(req: NovaRequest) raises -> Response:
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)
    # ...其余校验与建号逻辑与第四章完全一致...
```

**第二,**渲染表单时把 token 塞进上下文,模板输出成隐藏字段。比如注册页:

```mojo
def register_page(req: NovaRequest) raises -> Response:
    """GET /register —— 注册表单(带 CSRF 隐藏字段)。"""
    var d = _ctx(req, "register")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/register.html", d)
```

`_ctx` 也加了一条:已登录用户渲染任何页面时,把 token 放进上下文 ——
顶栏的登出按钮(任何页面都有)也是 POST 表单,它也要 token:

```mojo
def _ctx(req: NovaRequest, page: String) raises -> PythonObject:
    var d = Python.dict()
    _dict_set(d, "page", PythonObject(page))
    _dict_set(d, "user", PythonObject(current_username(req)))
    _dict_set(d, "errors", Python.list())
    if current_user_id(req) != "":
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return d
```

模板里,每个 POST 表单都多一行隐藏字段(以登出为例):

```html
<form method="post" action="/logout">
  <input type="hidden" name="csrf_token" value="{{ csrf_token }}">
  <button type="submit" class="btn ghost">Log out</button>
</form>
```

Jinja2 渲染 `value` 时自动转义 hex 值不受影响(十六进制串里没有 HTML
特殊字符),token 能干净地进入隐藏字段 —— 测试代码正是利用这点从 HTML
里提取 token。

### 5.4 登录时签发记住我 cookie

`login_post` 在密码校验通过后多了一段:勾了「Remember me」就发 cookie。
cookie 用 `set_cookie(resp, Cookie(...))` 附加到响应上 —— 注意它是改
**响应**对象,不是会话:

```mojo
def login_post(req: NovaRequest) raises -> Response:
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)
    # ...校验口令,失败分支同第四章...

    login_user(req, uid, username)
    var resp = redirect("/bookmarks", 303)
    if _field(fd, "remember") != "":
        var token = build_remember_token(uid, email)
        set_cookie(
            resp,
            Cookie(
                "remember_me",
                token,
                path="/",
                max_age=1209600,          # 14 天
                http_only=True,            # JS 读不到,防 XSS 偷 token
                same_site=SameSite.LAX,    # 第三方页面不携带,纵深防御
            ),
        )
    return resp^
```

`Cookie(...)` 的三个属性都是安全课:

- `http_only=True`:document.cookie 读不到它 —— XSS 即使得手也偷不走;
- `same_site=SameSite.LAX`:第三方网站发起的请求不携带该 cookie ——
  即便 CSRF token 出意外,浏览器这层还在;
- `max_age` 与 JWT 的 `ttl_sec` 同为 14 天,两边对齐。

登出时对称地**清掉** cookie(把 max_age 归零),否则会出现「登出后
remember_me_auto 又把你登回来」的灵异现场:

```mojo
def logout_post(req: NovaRequest) raises -> Response:
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)
    logout_user(req)
    var resp = redirect("/", 303)
    set_cookie(
        resp,
        Cookie(
            "remember_me",
            "",
            path="/",
            max_age=0,
            http_only=True,
            same_site=SameSite.LAX,
        ),
    )
    return resp^
```

### 5.5 main.mojo:密钥钉进 sys + 中间件入队

第五章的 main.mojo 有两个装配变化。第一,把密钥钉到 `sys._bmk_secret`:
第五章的 auth 自己也要用密钥(签 JWT、验 cookie),而密钥只有一个来源
(main 的 `_secret()`),所以装配时钉给 auth 读 —— 这就是第二章 db.mojo
那个「sys 槽位」模式的第二次使用:

```mojo
from std.python import Python, PythonObject

def build_app() raises -> Nova:
    init_db()

    # auth 模块的 app_secret() 从 sys._bmk_secret 读密钥(CSRF/JWT 共用)。
    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_secret = PythonObject(_secret())

    var app = Nova()
    app.add_middleware(MiddlewareHandler(_recovery))
    _ = mount_session(app, secret=_secret())

    # 记住我:会话缺失时用 JWT cookie 自动登录,需在会话中间件之后。
    app.add_middleware(MiddlewareHandler(remember_me_auto))

    app.mount_static("/static", StaticFiles("static/"))
    # ...路由表同第四章...
```

中间件最终顺序: `_recovery` → 会话 → 记住我 → 路由。请求进来,
recovery 兜底;会话中间件恢复(或新建)会话;记住我中间件看到会话里没人
但有合法 JWT,补上登录态;路由处理器再读 `current_user_id` 时,已经
「自动登录」完毕。

### 5.6 现在运行它

先做一次 CSRF 演练:手工构造一个不带 token 的删除请求,应该被拒:

```bash
# 先注册登录拿到 cookie(记为 $COOKIE),然后:
curl -i -X POST http://127.0.0.1:8000/bookmarks/delete \
  -H "Cookie: $COOKIE" \
  -d "bookmark_id=1"
# HTTP/1.1 403 Forbidden
# Bad CSRF token
```

浏览器的真实用户不受影响(表单里有 token),但攻击者的伪造请求进不来。
再验证记住我:登录勾选 Remember me,然后删掉浏览器里应用的会话 cookie
(不是 remember_me!),刷新 `/bookmarks` —— 你没被弹回登录页,
remember_me_auto 用 JWT 把你静默登回来了。

### 5.7 常见坑

- **记住我失效的三种死法**:cookie 名字拼错、`app_secret()` 与
  `mount_session` 的密钥不一致(换密钥 = 全体 JWT 与会话签名作废)、
  忘记在登出时清 cookie。排查先看这三处。
- **token 校验放错顺序**:`csrf_valid` 必须在**任何**副作用(建号、删除)
  之前。放在建号之后校验等于没校验。
- **`constant_time_compare` 别换 `==`**:直接字符串比较存在时序侧信道,
  攻击者能逐字节猜 token。框架给了恒定时间版本就用它。
- **`sys._bmk_secret` 没钉就启动**:auth 的 `app_secret()` 会抛
  AttributeError —— 但被 `_recovery` 兜成 500,症状是「注册页能开、
  一提交就 500」。装配时先钉密钥再起服务。

第五章结束,书签应用安全上已经完整。第六章做两件事:让界面说两种语言;
把整个流程固化成 11 条端到端断言。第七章还会把「用户名唯一」从应用层
预检升级成数据库规则——终点态 `src/` 会再往前推一步。

---

## 第六章 多语言与回归: i18n + 端到端测试

这一章有两块独立的内容,但都指向同一个目标:让这个教程工程「可以交付」。
i18n 把第五章里所有英文硬编码文案外置成词条,支持中英文切换;端到端测试
用 TestClient 走真实 HTTP,把注册 → 登录 → CRUD → 登出 → CSRF → 记住我
全流程固化成 11 条断言,一句 `pixi run test` 全绿。

这一章的代码收进快照 `docs/examples/bookmarks-tutorial/ch6/src/`;第七章
会在它的基础上把查询与约束下沉到数据库,再补两条断言。

### 6.1 i18n:词条、挂载、翻译

Nova 的 i18n 是轻量词条系统:一份 `{locale: {key: message}}` 目录,
一个中间件决定当前语言(cookie > query 参数 > 默认),模板里用 `t(key)`
取词。看装配(第六章 main.mojo):

```mojo
from nova.i18n import i18n_context, locale, mount_i18n

def _catalog() -> PythonObject:
    """词条表:en 是原文,zh 是译文。key 即模板里 t() 的参数。"""
    var en = Python.dict()
    _ = en.__setitem__("nav.login", "Log in")
    _ = en.__setitem__("nav.logout", "Log out")
    _ = en.__setitem__("nav.register", "Register")
    _ = en.__setitem__("nav.bookmarks", "My bookmarks")
    _ = en.__setitem__("home.title", "Save what you want to read again.")
    # ...(完整词条见 ch6/src/main.mojo)...

    var zh = Python.dict()
    _ = zh.__setitem__("nav.login", "登录")
    _ = zh.__setitem__("nav.logout", "退出登录")
    _ = zh.__setitem__("nav.register", "注册")
    _ = zh.__setitem__("nav.bookmarks", "我的书签")
    _ = zh.__setitem__("home.title", "把想再读一遍的东西存下来。")
    # ...

    var catalog = Python.dict()
    _ = catalog.__setitem__("en", en)
    _ = catalog.__setitem__("zh", zh)
    return catalog


def build_app(dsn: String = "sqlite:///bookmarks.db") raises -> Nova:
    init_db(dsn)

    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_secret = PythonObject(_secret())

    var app = Nova()
    app.add_middleware(MiddlewareHandler(_recovery))
    _ = mount_session(app, secret=_secret())
    app.add_middleware(MiddlewareHandler(remember_me_auto))

    # i18n:cookie 名 lang + query 参数 lang,默认 en。
    _ = mount_i18n(
        app,
        locales_List=Python.list("en", "zh"),
        default="en",
        catalog_dict=_catalog(),
        cookie_name="lang",
        query_param="lang",
    )

    app.mount_static("/static", StaticFiles("static/"))
    # ...路由表同第五章...
```

`mount_i18n` 之后,`i18n_context(req)` 返回带 `t` 和 `lang` 的 dict ——
views 的 `_ctx` 把它铺进每个模板的上下文,模板就能用 `{{ t("key") }}`:

```mojo
def _ctx(req: NovaRequest, page: String) raises -> PythonObject:
    """公共上下文 = i18n 词条环境 + 登录态 + 错误列表 + CSRF token。"""
    var d = i18n_context(req)          # 提供 t 与 lang
    _dict_set(d, "page", PythonObject(page))
    _dict_set(d, "user", PythonObject(current_username(req)))
    _dict_set(d, "errors", Python.list())
    if current_user_id(req) != "":
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return d
```

**词条化改造的本质是「值搬到哪」的问题**:第五章里错误文案是 views 里
的英文字符串字面量;第六章把它们换成 key,值统一进 `_catalog`:

```mojo
# 第五章(views 里):
#   _ = errors.append(PythonObject("That username is already taken."))
# 第六章(views 里):
_ = errors.append(PythonObject("err.username_taken"))
```

错误消息从「服务端决定语言」变成「客户端选择语言」:无论什么语言,
views 塞进上下文的都是同一个 key,模板渲染时由当前语言翻成对应文案。

### 6.2 语言切换是怎么发生的

i18n 中间件的语言决策链:**URL query 参数** > **cookie** > **默认**。
教程顶栏放了语言切换链接,把「切语言」做成一个 GET 请求:

```html
<div class="lang-switch">
  <a href="?lang=zh">中文</a> | <a href="?lang=en">English</a>
</div>
```

点「中文」→ 请求带 `?lang=zh` → 中间件把 `lang` 写进 cookie(名字叫
`lang`)→ 之后的所有请求都带这个 cookie → 界面一直说中文,刷新也不丢。
`{{ lang }}` 可以显示当前语言(顶栏常用来做「高亮当前语言」)。

模板里所有可见文案都换成了 `t()`:

```html
<nav class="topbar">
  <div class="wrap topbar-inner">
    <a class="brand" href="/">{{ t("nav.brand") }}</a>
    <div class="nav-actions">
      {% if user %}
      <a class="btn ghost" href="/bookmarks">{{ t("nav.bookmarks") }}</a>
      <form method="post" action="/logout" class="inline-form">
        <input type="hidden" name="csrf_token" value="{{ csrf_token }}">
        <button type="submit" class="btn ghost">{{ t("nav.logout") }}</button>
      </form>
      {% else %}
      <a class="btn ghost" href="/register">{{ t("nav.register") }}</a>
      <a class="btn ghost" href="/login">{{ t("nav.login") }}</a>
      {% endif %}
      <span class="lang-switch">
        <a href="?lang=zh">中文</a> | <a href="?lang=en">EN</a>
      </span>
    </div>
  </div>
</nav>
```

顶栏的 `{% if user %}` 分支正是第三章埋的伏笔:会话出现后,导航随登录态
切换;`user` 为空串时 Jinja2 视为 falsy。第六章的模板把「登出按钮需要
csrf_token」也一并收敛:它在 `_ctx` 里已保证(已登录才有),模板直接取。

### 6.3 端到端测试:11 条断言

第六章快照的 `ch6/src/test_bookmarks.mojo` 不测单元函数,而是用 Nova 的
TestClient 把整个应用当黑盒:建临时库、起 app、然后像真实浏览器一样发
HTTP 请求、追 cookie、解析 HTML。核心结构:

```mojo
"""书签教程终点态冒烟测试:11 项端到端断言.

用 TestClient 直接驱动 build_app():注册 → 登出 → 登录(错误口令被拒)
→ 加书签(无 CSRF token 被拒)→ 加书签 → 列表两条 → 删一条 → 只剩一条
→ 中文界面可切换 → 登出后自动登录(cookie 已被清,弹回 /login)。

与 todo 教程一样:断言失败会 print + abort(exit 非零),整串全绿才
打印结尾哨兵「书签教程冒烟测试全部通过:11 项断言 green」。
"""

from std.python import Python, PythonObject

from nova.testing import TestClient, check

from app.db import init_db
from app.main import build_app
```

测试帮手:发表单(POST + urlencoded body + cookie)、解析响应、从 HTML
里抠 CSRF token。Jinja2 不转义 hex 串,所以 token 可以从隐藏字段里
干净提取:

```mojo
def _csrf_from(html: String) raises -> String:
    """从渲染出的表单里抠出 csrf_token 隐藏字段值。"""
    var marker = "name=\"csrf_token\" value=\""
    var start = html.find(marker)
    if start < 0:
        return ""
    var rest = html[byte=start + len(marker):]
    var end = rest.find("\"")
    if end < 0:
        return ""
    return rest[byte=0:end]
```

然后是一串直白的断言序列(节选,完整见 `ch6/src/test_bookmarks.mojo`):

```mojo
# 注册 ada → 拿到会话 cookie,重定向到 /bookmarks
resp = _register(client, "ada", "ada@example.com", "hunter22")
check(resp.status == 303)

# 登出后再访问受保护页 → 弹回 /login(会话销毁生效)
# 错误口令 → 401;正确口令 + 记住我 → 303 且响应带 remember_me cookie
# 无 token 的删除请求 → 403(Bad CSRF token)
# 加两条书签 → 列表两条;删一条 → 列表一条
# 带 ?lang=zh 访问首页 → 响应体含「注册」(i18n 生效)
```

11 项断言覆盖了本教程几乎所有能力点:注册、登出守卫、错误口令拒绝、
正确登录、记住我 cookie、CSRF 拦截、书签增删查、归属过滤、i18n 切换。
最后打印中文哨兵:

```mojo
print("书签教程冒烟测试全部通过:11 项断言 green")
```

### 6.4 运行测试与手工验收

跑测试(注意 cwd 必须在工程根 —— 模板与 db 都相对 cwd):

```bash
pixi run mojo run ch6/src/test_bookmarks.mojo
# 书签教程冒烟测试全部通过:11 项断言 green
```

(第六章结束时是 11 条;第七章会给终点态 `src/` 的测试补到 13 条。)

手工验收第六章应用:

```bash
pixi run mojo run ch6/src/main.mojo
# Nova Bookmarks 运行在 http://127.0.0.1:8000
```

浏览器里完整走一遍:注册(中文界面下表单文案也是中文)→ 加书签 →
刷新保留 → 切到 English 再看一眼 → 登出 → 直接访问 /bookmarks 被弹回
登录页 → 重新登录勾选 Remember me → 开发者工具里删掉 sid cookie →
刷新 —— 被 remember_me_auto 静默登回。

### 6.5 常见坑

- **词条 key 打错**:`t("err.username_taken")` 的 key 在 `_catalog` 里
  不存在时,Jinja2 会原样输出 key(或抛错取决于配置)。出现「页面上冒出
  一串英文 key」就是拼写不一致 —— views 与 catalog 是两处维护点。
- **测试必须在工程根跑**:TestClient 驱动 `build_app()` 时,模板解析与
  `bookmarks.db` 都相对 cwd;在别的目录跑会模板 404 或连到错误库。
- **TestClient 的 base_url**:会话 cookie、`remember_me` cookie 的提取
  都依赖测试里固定的 host 与 cookie jar 管理;照 `ch6/src` 测试的帮手
  函数写,别手搓 cookie 解析。
- **语言 cookie 与测试隔离**:跑测试前删掉旧 `bookmarks.db`(测试开头
  会做);i18n cookie 是随 TestClient 客户端实例走的,每个客户端自带
  cookie jar,测试之间天然隔离。

---

## 第七章 数据完整性:唯一索引与精确查询

六章走完,书签应用功能完整、双语文案、11 条端到端断言全绿。但把代码
翻开,有两个「能跑,但没做对」的地方一直在那里:

1. **过滤在 Python 侧,不在数据库侧**。`find_user_by_username` 每次把
   `users` 全表 `find_all` 读进内存,再用 Python 逐行比对;`bookmarks`
   列表和删除前的归属校验也一样。表小无所谓,表大了就是「读一堆、丢
   一堆」。
2. **「用户名唯一」只有应用层检查,没有数据库保证**。第三章的预检是
   一段普通代码:它认真、它友好(能回显表单),但它不可能是保证——两条
   并发请求同时注册同名、或者将来另一个代码路径直接写库,预检都会漏。

第七章把这两笔债一起还掉:把过滤改造成数据库里的 WHERE 查询(顺手让
`users.username` 的索引真正被用上),再给 `users.username` 建唯一索引,
让「重名」从「我们检查了」变成「数据库不允许」。这一章的代码就是终点态
`docs/examples/bookmarks-tutorial/src/`。

### 7.1 按列查询:q.filter_eq 与 find_by_id

Nova ORM 的 `Query[T]` 是链式查询构造器:`bind` 一个 engine,用
`filter_eq(列, 值)` 加条件,最后用 `all()` / `first()` / `count()` /
`delete()` 收尾。它拼出来的是一条带占位符的 SQL(参数化查询,值永远不
拼进 SQL 字符串)。

把 `auth.mojo` 里的全表扫描换成按列查询:

```mojo
def find_user_by_username(name: String) raises -> PythonObject:
    """按用户名查用户;命中返回 (id, username, email, password_hash),否则 None.

    第七章之前这里用 find_all + Python 全表过滤;现在改成 WHERE 查询,
    走 users(username) 唯一索引,而不是把所有行读进内存再筛。
    """
    var engine = get_engine()
    var q = Query[User]()
    q.bind(engine)
    q.filter_eq("username", PythonObject(name))
    return q.first()
```

改动只有三行,语义却变了:`WHERE username = ?` 由数据库执行,`first()`
取第一行(没有就是 `None`)。行形状与 `find_all` 一致,`register_post`
和 `login_post` 里 `row[1]` / `row[3]` 的下标完全不用动——这就是「只改
数据访问,不改业务代码」的接口红利。

记住我中间件里那个「按 id 找用户名」的全表扫描,改成主键查找:

```mojo
def _remembered_username(sub: String) raises -> String:
    """JWT 里的用户 id 仍存在于库时返回其用户名,否则空串.

    主键查找用 find_by_id,一条 WHERE id = ? 就够,不必全表扫描。
    """
    var engine = get_engine()
    var row = engine.find_by_id[User](Int(sub))
    if not is_some(row):
        return ""
    return String(row[1])
```

`find_by_id` 是主键的直接通道:按用户 id 取一行,比 `filter_eq("id", …)`
更短,意图也更明确。

书签页同理——只取当前用户的书签:

```mojo
    var d = _ctx(req, "bookmarks")
    var engine = get_engine()
    # WHERE user_id = ?:只读当前用户的书签,而不是全表读入再在 Python 里筛。
    var q = Query[Bookmark]()
    q.bind(engine)
    q.filter_eq("user_id", PythonObject(Int(current_user_id(req))))
    var mine = q.all()
```

### 7.2 唯一索引:让数据库说「不」

现在处理第二笔债。第四章里注册重名靠 `register_post` 的预检;第五章
你给表单加了 CSRF;第六章词条化后错误文案来自 `err.username_taken`。
但它们都只是「应用层惯例」。数据库说「不」的方式是**唯一索引**:

```mojo
    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。
    engine.create_all[User]()

    # 唯一索引:username 全库唯一。ORM 从 struct 推断列,不表达约束语义,
    # 「用户名不重复」这种业务规则用原生 SQL 声明(幂等:IF NOT EXISTS)。
    _ = engine.driver.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_users_username ON users(username)",
        Python.list(),
    )
```

两件事值得拆开看。

第一,为什么是原生 SQL?Nova ORM 的表结构来自模型 struct(`id` /
`username` / `email` / `password_hash` 四列),它没有「唯一」这种约束
语义——第二章 `create_all` 只建表,不建索引。约束属于数据库 DDL,教程
用一段 SQL 直接表达,并把执行放在 `init_db` 里、建表之后。`IF NOT
EXISTS` 让它幂等:每次启动都执行,但只生效一次——数据库重启、重复
部署都不会炸。

第二,唯一索引同时是**约束**和**索引**:它既让重复值写不进去,也让
`WHERE username = ?`(7.1 改的那条查询)有路可走。如果只建了索引忘了
改查询,索引是死的;只改了查询没建索引,查询还是全表扫。两件事必须
配套——这正是 7.1 与 7.2 写在同一章的原因。

唯一约束是数据库级的:无论请求从哪来(浏览器、脚本、另一台服务器上的
代码)、同时来了几条,SQLite 都只让一条 INSERT 成功,其余撞上
`UNIQUE constraint failed`。它不依赖你的检查代码写得对不对。

### 7.3 双保险:预检 + 约束兜底

预检要保留吗?要。预检的意义是**即时、友好**:用户名一重,马上回显
表单、给出中文/英文错误,不用等数据库抛异常。但预检不可能是最后防线。

`register_post` 现在的形状——先预检,再 `save`:

```mojo
    # 双保险:上面的预检是给用户的即时反馈,唯一索引才是硬保证——
    # 并发注册同名时,两条 INSERT 只有一条能成功,败者在这里撞上 UNIQUE 约束。
    try:
        var engine = get_engine()
        var new_id = engine.save[User](u)
        login_user(req, new_id, username)
        return redirect("/bookmarks", 303)
    except:
        # 数据库拒绝了重复用户名:与预检给出同一个错误,表单回显旧值。
        var d2 = _ctx(req, "register")
        _dict_set(d2, "csrf_token", PythonObject(csrf_token_for(req)))
        var errs2 = Python.list()
        _ = errs2.append(PythonObject("err.username_taken"))
        _dict_set(d2, "errors", errs2)
        _dict_set(d2, "old_username", PythonObject(username))
        _dict_set(d2, "old_email", PythonObject(email))
        return _render("templates/register.html", d2, status=422)
```

`save` 撞上唯一索引时,SQLite 的异常会一路穿过 ORM 抛到 Mojo 层——被
`except` 接住后,渲染的正是预检失败时那个 422 页面:同一个错误词条、
同样的表单回显。用户完全无感:他能看到的唯一区别是「这次的重名是被
数据库拦下的,而不是被我们的代码猜中的」。

`login_user` 与重定向放进 `try` 里是因为它们依赖 `new_id`——Mojo 的
`try` 块里声明的变量块外不可见,把「保存 → 建会话 → 跳转」整段收进
块内,代码比预声明 `var new_id = 0` 更干净。

删除书签的归属校验也一样——第四章是「先扫全表验归属,再 `delete_by_id`」,
第七章把两步合成一条 SQL:

```mojo
    var id_s = _field(fd, "bookmark_id")
    var engine = get_engine()
    # 归属校验与删除合成一条 SQL:WHERE id = ? AND user_id = ?。
    # 别人的书签(或已不存在)命不中条件 → 0 行,统一 404,不泄露存在性。
    var q = Query[Bookmark]()
    q.bind(engine)
    q.filter_eq("id", PythonObject(Int(id_s)))
    q.filter_eq("user_id", PythonObject(Int(current_user_id(req))))
    var removed = q.delete()
    if removed == 0:
        return text("Not found", 404)
    return redirect("/bookmarks", 303)
```

两个条件取交集(`AND`):书签存在且属于当前用户,`delete()` 才删得掉一行。
`removed == 0` 同时覆盖「不存在」与「是别人的」——第四章学过的泄露控制
(404 而不是 403)原样保留,而且这次连「先查后删」的窗口都没有了。

### 7.4 端到端测试:13 条断言

第六章的测试是 11 条。第七章补两条,一条打应用层,一条打数据库层:

```mojo
    # 12) 重复注册同名:应用层预检直接挡下 → 422 + 已被占用文案
    r = client.get("/register")
    check(r.status == 200)
    csrf = _csrf_from(body_text(r))
    check(csrf != "")
    r = client.post(
        "/register",
        body=_form_body(_fields("alice", "alice@example.com", "secret123", csrf, "")),
        headers=_form_headers(),
    )
    check(r.status == 422)
    check(body_text(r).find("That username is already taken") >= 0)
    _ok("12 duplicate username rejected with 422")

    # 13) 数据库级兜底:绕过应用层直接 save 同名用户,唯一索引拒绝写入
    var engine = get_engine()
    var dup = User()
    dup.username = "alice"
    dup.email = "alice@example.com"
    dup.password_hash = "irrelevant"
    var rejected = False
    try:
        _ = engine.save[User](dup)
    except:
        rejected = True
    check(rejected)
    _ok("13 unique index rejects duplicate at the database")
```

第 12 条走 HTTP:用合法 CSRF token 再注册一次 `alice`,预检把它挡成
422,页面里出现 "That username is already taken."。这一条即使没有唯一
索引也会过——它验证的是「用户看到的是友好错误」。

第 13 条是给第七章专门写的:绕过应用层,直接 `engine.save` 一个同名
`User`。唯一索引存在,`save` 抛错,`rejected` 为真。这一条在第六章的
代码上会失败(那时没有索引,save 会成功)——它验证的是「数据库真的
说『不』」。两条合在一起,才把「双保险」钉死:体验归应用层,保证归
数据库。

跑终点态测试:

```bash
pixi run test
# 书签教程冒烟测试全部通过:13 项断言 green
```

### 7.5 现在运行它

```bash
pixi run mojo run src/main.mojo
# Nova Bookmarks 运行在 http://127.0.0.1:8000
```

浏览器里注册 `alice`,登出,再注册一次 `alice`——422,页面说用户名
已被占用。想亲眼看「数据库说不」,用 sqlite3 命令行直插一条重名:

```bash
sqlite3 bookmarks.db \
  "INSERT INTO users (username, email, password_hash)
   VALUES ('alice', 'x@example.com', 'irrelevant');"
# Error: UNIQUE constraint failed: users.username
```

或者查询索引是否存在:

```bash
sqlite3 bookmarks.db "PRAGMA index_list('users');"
# seq  name                unique  origin  partial
# 0    idx_users_username  1       c       0
```

`PRAGMA index_list` 里 `unique = 1` 的那一行,就是第七章的成果。

### 7.6 常见坑

- **只建索引不改查询**:索引是给查询用的;`find_all` + Python 过滤依然
  走全表。7.1 和 7.2 必须一起做,否则「优化」只是给数据库多留了一份
  要维护的冗余。
- **忘了 `IF NOT EXISTS`**:`init_db` 每次启动都会执行,没有
  `IF NOT EXISTS`,第二次启动直接报「index already exists」。
- **把 `except` 当万能兜底**:`register_post` 里 `save` 撞上的唯一约束
  只有 username 一个来源,所以「catch 到就按重名处理」是安全的。真实
  应用里 `save` 可能因别的原因失败(磁盘满、约束不止一个)——要看异常
  类型再决定渲染什么,而不是一律当重名。
- **`filter_eq` 列名拼错**:列名是运行时字符串,拼错不会编译报错,而是
  运行时 `no such column`。跟 6.5 的词条 key 一样,是字符串型错误——
  端到端测试(第 12、13 条)是它们的第一道哨兵。
- **`first()` 没命中返回 `None`**:还记得第三章的 `is_some` 吗?查询
  空结果在 Mojo 里是 Python `None`,别对空行直接下标。

第七章结束——终点态 `src/` 现在带着唯一索引、按列查询和 13 条断言。
往下翻,看看七章下来你手里攥着的东西。

---

## 七章之后,你手里有什么

七章走完,你亲手把 Nova 的浏览器侧全能力点亮了一遍:

- **页面**:Jinja2 模板继承(`base.html` + `{% block %}`)、错误回显、
  空态、跨页状态(顶栏登录态);
- **数据**:Nova ORM 的模型四件套、`create_all` / `create_table_with_fks`
  建表、`save` / `find_all` / `delete_by_id` 增删查,以及第七章的
  `q.filter_eq` / `find_by_id` 按列查询与原生 SQL 唯一索引;
- **会话**:`mount_session` + `session_get` / `session_set` /
  `session_rotate` / `session_destroy`,登录态封装成业务原语;
- **安全**:bcrypt 密码哈希、Synchronizer Token 自实现 CSRF、
  JWT 记住我 + 自动登录中间件、归属校验、404 而非 403 的泄露控制;
- **i18n**:`mount_i18n` 词条系统、query > cookie > 默认的语言决策链、
  cookie 持久化语言偏好;
- **测试**:TestClient 端到端黑盒断言,13 项覆盖全流程(第六章 11 条
  + 第七章重复注册两条)。

代码的完整形态在 `docs/examples/bookmarks-tutorial/`:

| 想看什么 | 去哪 |
| --- | --- |
| 每一章能独立编译的快照 | `ch1/src/` … `ch6/src/` |
| 终点态(含测试) | `src/` |
| 模板与静态资产(终版) | `templates/`、`static/` |
| 与正文配套的冒烟门禁 | nova 仓库 `scripts/tutorial_smoke.sh` |

想继续往前走,方向建议:

1. **第七章的作业**:给 `bookmarks` 表建 `(user_id, url)` 唯一索引,把
   「同一链接收藏两次」也变成数据库规则——建索引、处理冲突、补断言,
   照第七章的节奏完整走一遍;
2. **把页面守卫收进中间件**:第四章手动写的四行守卫,提炼成
   `require_login` 中间件,`req` 上打标记,handler 按需声明;
3. **Flash 消息**:注册成功、删除完成给一条「toast」,而不是干巴巴的
   303 —— 那是会话存储的又一次练习;
4. **给密码上强度**:zxcvbn 式强度条、bcrypt cost 参数、登录限速;
5. **回读第一篇 todo 教程**:把这里的 ORM / 会话 / i18n 经验搬回纯 API
   世界 —— 两篇合起来,就是 Nova 全栈的完整地图。
