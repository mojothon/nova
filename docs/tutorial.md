# 从零开始:构建你的第一个 Nova 应用



本教程带你从一行代码都没有,到拥有一个**完整可运行**的 REST 服务:一个带持久化(SQLite)、请求体校验、错误处理、自定义中间件、OpenAPI 文档和自动化测试的待办事项 API(Todo API)。



这不是 API 参考文档。参考文档回答"某个函数怎么用",本教程回答"一个应用是怎么长出来的"。请从头到尾亲手敲一遍——每章的代码都是**完整的可运行状态**,复制粘贴或逐字输入都可以,我们会给每一章配上"你现在应该看到什么"的验证步骤。



预计用时:40–60 分钟。完成六章后,你可以回去看参考文档,会发现大部分页面都已经有了感性认识。



## 你会需要什么



- 一点 Python 经验(HTTP 与 Web 概念了解得越多越轻松,但不是必需)。

- 本机装好 Mojo 1.0 及以上,以及发布渠道里的 nova 0.12+(`nova` 包),并有一个 pixi 项目能正常 `pixi run mojo`。可以参考快速入门页面完成环境准备。

- 一个终端,以及(可选)`curl`,用于手工验证。每章的验证步骤也都能用浏览器或测试客户端完成。



## 六章地图



| 章节 | 你结束时能做什么 |

| --- | --- |

| 1 Hello, Nova | 跑起第一个服务,理解"请求进、响应出"的最小结构 |

| 2 数据从哪来 | 定义模型,数据落进 SQLite,列表接口返回真实数据 |

| 3 让数据进来 | POST 创建待办,请求体结构化校验(422) |

| 4 参数与错误 | 路径参数、单条查询、删除、404/400 语义 |

| 5 让它成体系 | 自定义中间件:兜底 recovery + 访问日志 |

| 6 收尾 | OpenAPI 文档、Swagger UI、TestClient 自动化测试 |



教程里我们按"方式 B(依赖已发布的 nova 包)"建一个**独立项目**,也就是真实用户使用框架的方式。项目结构一路会长成:



```text

todo-api/

├── pixi.toml

└── src/

    ├── main.mojo            # 装配:数据库 + 中间件 + 路由 + 启动

    ├── test_todo.mojo       # 第 6 章:自动化测试

    └── app/

        ├── db.mojo          # 数据库引导:连接、建表、取引擎

        ├── models.mojo      # ORM 模型 + 请求体契约

        ├── todos.mojo       # /api/todos 的处理器

        └── middlewares.mojo # 第 5 章:自写中间件

```



> 本仓库的 `docs/examples/todo-tutorial/` 附有与正文逐字对应的完整代码:每章快照在 `ch1/`–`ch5/`(各自 `src/main.mojo`),第 6 章终点全量在 `src/`。卡在某一步时可以直接对照,但建议先亲手敲一遍再翻答案。



---



## 第 1 章 Hello, Nova



**你将做**:建项目、写一个会响应请求的最小服务、跑起来,用浏览器或 curl 看到"Hello"。



**你将学到**:处理器(handler)是什么、响应助手是什么、为什么 `main.mojo` 把"装配"和"启动"分开。



**你需要**:一个空的 pixi 项目。



### 1.1 项目骨架



新建目录 `todo-api`,在里面放一份 `pixi.toml`:



```toml

[workspace]

name = "nova-todo-tutorial"

version = "0.1.0"

channels = [

  "https://conda.modular.com/max",

  "https://conda.anaconda.org/conda-forge",

  "https://repo.prefix.dev/modular-community",

  "https://prefix.dev/mojo-force",

]

platforms = ["linux-64"]



[dependencies]

mojo = ">=1.0.0"

nova = ">=1.0.0,<1.1"

python = ">=3.10,<=3.14"



[tasks]

run = "mojo run src/main.mojo"

build = "mojo build src/main.mojo -o todo-api"

test = "mojo run src/test_todo.mojo"

```



> 如果安装页推荐了不同的渠道组合,以它为准——渠道顺序影响包的解析优先级。



在项目里执行 `pixi install`,然后创建 `src/main.mojo`,内容如下:



```mojo

"""第 1 章结束时的 main.mojo:Hello World + 健康检查."""

from nova.app import Nova

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app() raises -> Nova:

    var app = Nova()

    app.get("/", hello)

    app.get("/health", health)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



### 1.2 跑起来



```bash

pixi run run

```



看到 `Todo API 运行在 http://127.0.0.1:8000` 后,开另一个终端:



```bash

curl http://127.0.0.1:8000/

curl http://127.0.0.1:8000/health

```



预期输出分别是 `Hello from Nova!` 和 `{"status": "ok"}`。用 Ctrl-C 停掉服务。



### 1.3 这段代码在讲什么



**处理器就是一个普通函数。** 签名是 `def xxx(req: NovaRequest) raises -> Response`:收一个请求对象,返回一个响应对象。`raises` 是 Mojo 的显式错误标记——你的处理器将来要读写文件、数据库,凡是可能失败的操作都要标 `raises`,错误才能被安全地传播给框架处理。



**响应助手帮你少写样板。** `text(...)` 返回纯文本响应,`json(...)` 返回带 `Content-Type: application/json` 的 JSON 响应(默认状态码 200,也可以显式传,比如 `json(body, 404)`)。第 3 章起你会频繁用到它。



**路由注册就是把 URL 和处理器绑起来。** `app.get("/", hello)` 表示:收到 `GET /` 就调用 `hello`。框架内部完成解析、匹配、参数提取(第 4 章)和调度的全部工作。



**为什么要把 `build_app()` 单独拆出来?** 现在是两个函数:装配(`build_app`)和启动(`main`)。第 6 章你会看到,测试可以直接构造 `build_app()` 的结果而不必真的监听端口——这就是拆开的原因。`Nova` 是个值,函数返回时用 `^` 转移所有权(第 6 章的 `TestClient` 会接管它)。



**`run` 的几个参数**:`host`/`port` 是监听地址;`reuse_port=True` 允许多个 worker 进程共享同一个端口(第 6 章末尾提);`graceful_shutdown_ms` 让服务收到停止信号后先等 3 秒,把在途请求处理完再退出。



### 1.4 常见坑



- **端口被占用**:换一个端口(比如 8001),或者先找到占用进程。

- **报 `No module named 'nova'`**:说明 pixi 环境里没有 nova 包,检查渠道与 `pixi install` 是否成功。

- **编译时有 `doc string summary ...` 样式提示**:这是 Mojo 对文档字符串标点的风格建议,本章代码注释里的中文句号会触发它。**无害**,可以忽略;介意的话把 docstring 换成英文句点结尾。



---



## 第 2 章 数据从哪来:模型与数据库



**你将做**:定义第一个 ORM 模型 `Todo`,把数据存进 SQLite;`GET /api/todos` 从"空列表"变成"读数据库"。



**你将学到**:`NovaModel` 模型要写什么、为什么 nova 把数据库连接"钉在 Python 的 sys 模块上"、为什么序列化交给 Python 的 `json`。



**你需要**:第 1 章结束时的工程。



目前 `GET /api/todos` 还不存在。一个真正的待办应用,数据必须落盘——重启不丢。这一步引入数据库。



### 2.1 模型:`src/app/models.mojo`



新建 `src/app/models.mojo`:



```mojo

"""第 2 章:Todo 模型(一张 todos 表)."""

from std.python import Python, PythonObject



from nova.orm import NovaModel





struct Todo(NovaModel):

    var id: Int

    var title: String

    var done: Bool



    def __init__(out self):

        self.id = 0

        self.title = ""

        self.done = False



    @staticmethod

    def table_name() -> String:

        return "todos"



    @staticmethod

    def columns() raises -> PythonObject:

        """INSERT 用到的列(排除自增 id)."""

        var cols = Python.list()

        _ = cols.append(PythonObject("title"))

        _ = cols.append(PythonObject("done"))

        return cols



    def values(self) raises -> PythonObject:

        """与 columns() 一一对应的值."""

        var vals = Python.list()

        _ = vals.append(PythonObject(self.title))

        _ = vals.append(PythonObject(Bool(self.done)))

        return vals

```



**一个 struct 就是一张表。** 字段 `id`/`title`/`done` 对应数据库列;Mojo 的字段顺序就是建表时的列顺序,`id` 会被识别为自增主键。



**三个必须实现的方法**:`table_name()` 告诉 ORM 表名;`columns()` 告诉它"插入时写哪些列"(自增的 `id` 不写);`values()` 按相同顺序给出当前值。为什么这样绕?Mojo 1.0 还不能对结构体字段做完整的运行时反射——模型把"列名"和"值"显式交出来,换取零魔法、编译期可验证。你会在第 3 章看到,这正是它的类型安全的来源。



**`PythonObject` 无处不在**:nova 的 ORM 驱动与 SQLite 走的是 Python 桥(引用计数管理,零拷贝共享)。`PythonObject(self.done)` 把 Mojo 的 `Bool` 转成 Python 布尔值再交给驱动。



### 2.2 数据库引导:`src/app/db.mojo`



新建 `src/app/db.mojo`:



```mojo

"""数据库引导 —— 连接、建表,并把连接句柄钉在 Python sys 模块上.



为什么钉在 ``sys`` 上?Mojo 1.0 不允许模块级可变 ``var``(没有进程级

全局变量)。但 Python 模块是可变对象——把 SQLite 连接存成 ``sys`` 的

一个属性,任何 handler 都能取回它,这是官方认可的 workaround。



WAL 模式与外键由 ``SQLiteDriver.connect()`` 自动开启。

"""

from std.python import Python, PythonObject



from nova.orm import Engine, SQLiteDriver



from app.models import Todo





def init_db(dsn: String = "sqlite:///todo.db") raises:

    """启动时调用一次:连接、开启自动提交、建表、钉住连接."""

    var engine = Engine.connect(dsn)

    # isolation_level = None 表示 autocommit:每条 SQL 立即落盘,

    # 避免 Python sqlite3 驱动默认的隐式事务悬挂问题。

    engine.driver._conn.isolation_level = Python.none()



    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。

    engine.create_all[Todo]()



    var sys_mod = Python.import_module("sys")

    sys_mod._todo_conn = engine.driver._conn

    sys_mod._todo_path = engine.driver._db_path





def get_engine() raises -> Engine:

    """从全局连接重建一个轻量 Engine(零连接泄漏)."""

    var sys_mod = Python.import_module("sys")

    var conn = sys_mod._todo_conn

    var db_path = String(sys_mod._todo_path)

    return Engine(SQLiteDriver(db_path, conn))

```



这一段藏着三个"为什么",值得停下来:



**为什么把连接钉在 `sys` 模块上?** Mojo 1.0 没有模块级可变变量——你不能写 `var global_conn = ...`。但 Python 模块是可变对象,而 nova 的驱动本身就和 Python 共享连接句柄,所以把连接存成 `sys` 模块的一个属性,是这个约束下的官方 workaround:任何 handler、任何线程都能取回它。启动时 `init_db()` 建一次,请求时 `get_engine()` 取回——重建的 `Engine` 是轻量包装,共享同一条底层连接,没有连接泄漏。



**为什么要手动关掉隐式事务?** Python 的 `sqlite3` 驱动默认在 INSERT/UPDATE 时自动开启事务,直到 commit/rollback。如果某个 handler 忘了提交,事务会悬挂。设 `isolation_level = None`(autocommit)让每条语句立即生效——小应用最省心的姿势。



**`create_all[Todo]()` 幂等吗?** 幂等。内部是 `CREATE TABLE IF NOT EXISTS`,每次启动跑一遍都安全;表结构有演进需求时,用迁移工具(参考数据库章节)。



### 2.3 第一个真实处理器:`src/app/todos.mojo`



新建 `src/app/todos.mojo`:



```mojo

"""``/api/todos`` 资源的路由处理器(第 2 章:只有列表)."""

from std.python import Python, PythonObject



from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json



from app.db import get_engine

from app.models import Todo





def _to_list(rows: PythonObject) raises -> PythonObject:

    """把 SQLite 的行(元组)变成带列名的 dict 列表.



    整个转换交给 Python 一行 lambda:干净、避免手写 JSON 转义。

    """

    var convert = Python.evaluate(

        "lambda rows: [{'id': r[0], 'title': r[1], 'done': bool(r[2])} for r in rows]"

    )

    return convert(rows)





def _dumps(v: PythonObject) raises -> String:

    """Python json.dumps:自动处理转义与 Unicode."""

    return String(Python.import_module("json").dumps(v, ensure_ascii=False))





def list_todos(req: NovaRequest) raises -> Response:

    """GET /api/todos —— 返回全部待办."""

    var engine = get_engine()

    var rows = engine.find_all[Todo]()

    return json(_dumps(_to_list(rows)) + "\n")

```



**`engine.find_all[Todo]()` 返回什么?** 返回一个 Python 对象:SQLite 行列表,每行是元组,列序就是建表顺序 `(id, title, done)`。第 4 章的"按 id 查单条"同理会返回一行或 `None`。



**为什么用 Python 一行 lambda 转 dict?** 你的 API 要输出带字段名的 JSON。手动拼字符串就得自己处理转义、Unicode,而 `json.dumps` 替你做完了。这里顺便展示了 nova 的一个核心设计:框架运行时本来就是 Python 桥,把这类"数据整形"交给 Python 标准库,干净、零依赖,而且快得可以忽略。



### 2.4 更新 `src/main.mojo`



把 `main.mojo` 整体替换为:



```mojo

"""第 2 章结束时的 main.mojo:接入数据库与列表接口."""

from nova.app import Nova

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text



from app.db import init_db

from app.todos import list_todos





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app(dsn: String = "sqlite:///todo.db") raises -> Nova:

    init_db(dsn)

    var app = Nova()

    app.get("/", hello)

    app.get("/health", health)

    app.get("/api/todos", list_todos)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



注意 `build_app` 多了一个参数 `dsn`(数据库连接串,默认 `sqlite:///todo.db`)。默认值让正常启动不用写参数,又给第 6 章的测试留了"指向自己的临时库"的口子。



### 2.5 验证



```bash

pixi run run

```



另开终端:



```bash

curl http://127.0.0.1:8000/api/todos

```



预期输出 `[]`——空列表,但这次是从 SQLite 里读出来的。停掉服务,再启动一次,`[]` 依然存在(文件 `todo.db` 已生成)。直接看数据库:



```bash

sqlite3 todo.db '.tables'    # 应看到 todos

sqlite3 todo.db '.schema todos'

```



### 2.6 常见坑



- **`find_all` 的行列序搞错**:列序等于建表列序,也就是 struct 字段顺序 `(id, title, done)`。改模型字段顺序会连带改这里——这是显式模型的小代价。

- **改了 `main.mojo` 不生效**:Mojo 是编译型语言,`pixi run run` 每次都会重新编译,看到编译日志是正常的,不是报错。

- **想清空表**:`sqlite3 todo.db 'DROP TABLE todos;'` 后重启即可(下次启动 `create_all` 会重建)。



---



## 第 3 章 让数据进来:POST 与请求体校验



**你将做**:让 `POST /api/todos` 能创建待办,并通过一个"请求体契约"自动校验输入。



**你将学到**:`Validatable` 契约模型(`schema()`)、`parse_body` 如何把 JSON 变成类型安全的对象、为什么非法输入返回 422。



**你需要**:第 2 章结束时的工程。



空 API 没有意义。这一章让它"能写"。



### 3.1 请求体契约:`TodoIn`



REST 的做法:创建走 `POST`,把新资源的描述放在请求体(JSON)里。nova 的做法:给请求体定义一个**契约 struct**,声明字段与规则,框架负责解析和校验。在 `src/app/models.mojo` 末尾追加:



```mojo

struct TodoIn(Defaultable, Movable, Validatable, Deinitable):

    var title: String



    def __init__(out self):

        self.title = ""



    def schema(self) raises -> Schema:

        """声明字段规则:title 必填且至少 1 个字符."""

        var s = Schema()

        var f = Field.required()

        f.min_length(1)

        s.field("title", f)

        return s^

```



对应的 `import` 行也要加:



```mojo

from nova.orm import NovaModel

from nova.validation import Schema, Field

from nova.serialization.body import Validatable

```



**契约 struct 和 ORM 模型是两回事。** `Todo`(表模型)回答"一行数据长什么样";`TodoIn`(请求契约)回答"客户端发来的 JSON 必须长什么样"。两者分开,是"输入"和"存储"解耦的起点——将来字段会不一样(比如创建时不需要 `id`)。`Validatable` 要求你实现 `schema()`:声明每个字段的规则。这里 `title` 是必填、至少 1 个字符;违规的请求会被框架挡下。



**为什么要有 `Defaultable`/`Movable`?** Mojo 的值语义需要构造方式与所有权说明:`Defaultable` 表示"可以用默认值构造"(解析器先造一个空对象再填字段),`Movable` 表示可以移动传递。照抄即可,别删。



### 3.2 处理器:`src/app/todos.mojo`



整体替换为:



```mojo

"""``/api/todos`` 资源的路由处理器(第 3 章:列表 + 创建)."""

from std.python import Python, PythonObject



from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json

from nova.serialization.body import parse_body



from app.db import get_engine

from app.models import Todo, TodoIn





def _py_json() raises -> PythonObject:

    """获取 Python json 模块(import_module 本身有缓存,开销可忽略)."""

    return Python.import_module("json")





def _to_list(rows: PythonObject) raises -> PythonObject:

    """把 SQLite 的行(元组)变成带列名的 dict 列表.



    整个转换交给 Python 一行 lambda:干净、避免手写 JSON 转义。

    """

    var convert = Python.evaluate(

        "lambda rows: [{'id': r[0], 'title': r[1], 'done': bool(r[2])} for r in rows]"

    )

    return convert(rows)





def _dumps(v: PythonObject) raises -> String:

    """Python json.dumps:自动处理转义与 Unicode."""

    return String(_py_json().dumps(v, ensure_ascii=False))





def list_todos(req: NovaRequest) raises -> Response:

    """GET /api/todos —— 返回全部待办."""

    var engine = get_engine()

    var rows = engine.find_all[Todo]()

    return json(_dumps(_to_list(rows)) + "\n")





def create_todo(req: NovaRequest) raises -> Response:

    """POST /api/todos —— 新建一条待办.



    请求体经 ``TodoIn`` 校验;不合规则自动返回 422。

    """

    var result = parse_body[TodoIn](req)

    if result.is_err():

        return result.error_response()



    var input = result.unwrap()

    var todo = Todo()

    todo.title = input.title  # done 保持默认 False



    var engine = get_engine()

    var new_id = engine.save[Todo](todo)



    var body = (

        '{"id": ' + String(new_id)

        + ', "title": ' + String(_py_json().dumps(PythonObject(todo.title), ensure_ascii=False))

        + ', "done": false}\n'

    )

    return json(body, 201)

```



`create_todo` 的四步就是"写接口"的标准舞步:



`parse_body[TodoIn](req)` 读请求体、按 `TodoIn` 契约解析校验,返回一个 `result`。`result.is_err()` 为真时,`result.error_response()` 已经是一个构造好的 422 响应(含错误详情)——你一行都不用写,校验规则就生效了。通过后 `unwrap()` 拿到填好的 `TodoIn`,把 `title` 搬进 ORM 模型 `Todo`,`done` 用默认值 `False`。



`engine.save[Todo](todo)` 执行 INSERT,返回自增主键。注意 **`save` 是纯插入,不是"有则更新"**(upsert)——"更新"走另一条路(参考数据库章节的 Query/update),这里先埋个印象,避免第 6 章练习时踩坑。



最后拼 201 响应。为什么手工拼而不是复用 `_dumps`?因为新 `id` 在 Mojo 侧、是整数,而拼 JSON 时只需要 `title` 走 `dumps`(它会处理引号与转义),数字直接 `String(new_id)` 是安全的。



### 3.3 注册路由



`src/main.mojo` 整体替换为:



```mojo

"""第 3 章结束时的 main.mojo:新增 POST 创建接口."""

from nova.app import Nova

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text



from app.db import init_db

from app.todos import list_todos, create_todo





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app(dsn: String = "sqlite:///todo.db") raises -> Nova:

    init_db(dsn)

    var app = Nova()

    app.get("/", hello)

    app.get("/health", health)

    app.get("/api/todos", list_todos)

    app.post("/api/todos", create_todo)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



### 3.4 验证



```bash

pixi run run

```



创建一条:



```bash

curl -X POST http://127.0.0.1:8000/api/todos \

  -H 'Content-Type: application/json' \

  -d '{"title": "buy milk"}'

```



预期:状态 201,响应体类似 `{"id": 1, "title": "buy milk", "done": false}`。



现在列表能看到它了:



```bash

curl http://127.0.0.1:8000/api/todos

# [{"done": false, "id": 1, "title": "buy milk"}]

```



再试两个"错误姿势":



```bash

curl -X POST http://127.0.0.1:8000/api/todos \

  -H 'Content-Type: application/json' \

  -d '{"title": ""}'          # 空标题 → 422

curl -X POST http://127.0.0.1:8000/api/todos \

  -H 'Content-Type: application/json' \

  -d 'not json at all'        # 非法 JSON → 422

```



### 3.5 概念:422 与"契约即文档"



你可能见过别的框架对"缺字段"返回 400。nova 沿用 WebDAV/OpenAPI 语义:**请求体本身合法但语义不合规(空标题、类型错)是 422 Unprocessable Entity**,HTTP 语法坏掉才是 400。区分开的好处:客户端能精确知道"这次失败是因为我发的数据不对",而契约 struct 本身就是一份机器可读的字段文档(第 6 章 OpenAPI 会引用它)。



### 3.6 常见坑



- **忘了 `schema()` 里给字段配规则** → 任何字段都会被接受,空标题也能入库。

- **请求体里的 `title` 带引号或中文**:不要手工转义,交给 `dumps`(教程代码已这样写)。

- **`save` 之后想改数据再用 `save`**:不行,`save` 只插入。第 6 章练习里我们会做"把待办标记为完成",那一步要用更新语义,别用错 API。



---



## 第 4 章 参数、404 与真正的错误



**你将做**:`GET /api/todos/{id}` 查单条、`DELETE /api/todos/{id}` 删除,并学会正确地表达"不存在"(404)与"参数非法"(400)。



**你将学到**:路径参数、从 Python 桥安全地转换类型、区分 400/404/422。



**你需要**:第 3 章结束时的工程。



"列出全部"和"创建"都有了,但一个资源还需要"按 id 取单个"和"删掉"。这两个端点一起把 HTTP 错误语义讲透。



### 4.1 处理器:`src/app/todos.mojo`



整体替换为:



```mojo

"""``/api/todos`` 资源的路由处理器(第 4 章:完整 CRUD-读删)."""

from std.python import Python, PythonObject



from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json

from nova.serialization.body import parse_body



from app.db import get_engine

from app.models import Todo, TodoIn





def _py_json() raises -> PythonObject:

    """获取 Python json 模块(import_module 本身有缓存,开销可忽略)."""

    return Python.import_module("json")





def _is_none(obj: PythonObject) raises -> Bool:

    """Python 侧判 None:``obj is None``."""

    var r = Python.evaluate("lambda v: v is None")(obj)

    return Int(py=Python.int(r)) != 0





def _to_list(rows: PythonObject) raises -> PythonObject:

    """把 SQLite 的行(元组)变成带列名的 dict 列表."""

    var convert = Python.evaluate(

        "lambda rows: [{'id': r[0], 'title': r[1], 'done': bool(r[2])} for r in rows]"

    )

    return convert(rows)





def _to_item(row: PythonObject) raises -> PythonObject:

    """把单行变成 dict."""

    var convert = Python.evaluate(

        "lambda r: {'id': r[0], 'title': r[1], 'done': bool(r[2])}"

    )

    return convert(row)





def _dumps(v: PythonObject) raises -> String:

    """Python json.dumps:自动处理转义与 Unicode."""

    return String(_py_json().dumps(v, ensure_ascii=False))





def list_todos(req: NovaRequest) raises -> Response:

    """GET /api/todos —— 返回全部待办."""

    var engine = get_engine()

    var rows = engine.find_all[Todo]()

    return json(_dumps(_to_list(rows)) + "\n")





def create_todo(req: NovaRequest) raises -> Response:

    """POST /api/todos —— 新建一条待办."""

    var result = parse_body[TodoIn](req)

    if result.is_err():

        return result.error_response()



    var input = result.unwrap()

    var todo = Todo()

    todo.title = input.title



    var engine = get_engine()

    var new_id = engine.save[Todo](todo)



    var body = (

        '{"id": ' + String(new_id)

        + ', "title": ' + String(_py_json().dumps(PythonObject(todo.title), ensure_ascii=False))

        + ', "done": false}\n'

    )

    return json(body, 201)





def _parse_id(raw: String) raises -> Int:

    """把路径参数转成 Int;不是整数时抛错(handler 转 400)."""

    return Int(py=Python.int(raw))





def get_todo(req: NovaRequest) raises -> Response:

    """GET /api/todos/{id} —— 返回单条待办或 404."""

    var tid: Int

    try:

        tid = _parse_id(req.param("id"))

    except:

        return json('{"error": "id must be an integer"}', 400)



    var engine = get_engine()

    var row = engine.find_by_id[Todo](tid)

    if _is_none(row):

        return json('{"error": "todo not found"}', 404)

    return json(_dumps(_to_item(row)) + "\n")





def delete_todo(req: NovaRequest) raises -> Response:

    """DELETE /api/todos/{id} —— 删除一条待办."""

    var tid: Int

    try:

        tid = _parse_id(req.param("id"))

    except:

        return json('{"error": "id must be an integer"}', 400)



    var engine = get_engine()

    var deleted = engine.delete_by_id[Todo](tid)

    if deleted == 0:

        return json('{"error": "todo not found"}', 404)

    return json('{"ok": true}\n')

```



两个新知识点:



**路径参数**。路由里写 `{id}`,处理器里 `req.param("id")` 取出字符串。`/api/todos/999` 的 `id` 就是 `"999"`。注意它永远是字符串——转成整数是你自己的事:`Python.int(raw)` 是 nova 栈里"字符串 → 整数"的惯用桥(纯 Mojo 侧没有到处的 `parse`),不是数字时抛异常,被 `try/except` 接住变成 400。



**"不存在"怎么表达**。`find_by_id` 查不到时返回 Python 的 `None`(不是空对象),用 `_is_none(...)` 判断后回 404。`delete_by_id` 返回受影响行数,`0` 行意味着本来就不存在,同样回 404。这里的三条规则请记牢:**请求格式坏 = 400,资源不存在 = 404,数据语义不合规 = 422**(第 3 章)。一个 API 把这三个表达清楚,调用方就不用猜。



### 4.2 注册路由



`src/main.mojo` 整体替换为:



```mojo

"""第 4 章结束时的 main.mojo:单条查询与删除."""

from nova.app import Nova

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text



from app.db import init_db

from app.todos import list_todos, create_todo, get_todo, delete_todo





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app(dsn: String = "sqlite:///todo.db") raises -> Nova:

    init_db(dsn)

    var app = Nova()

    app.get("/", hello)

    app.get("/health", health)

    app.get("/api/todos", list_todos)

    app.post("/api/todos", create_todo)

    app.get("/api/todos/{id}", get_todo)

    app.delete("/api/todos/{id}", delete_todo)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



### 4.3 验证



```bash

pixi run run

curl http://127.0.0.1:8000/api/todos/1     # 200,单条

curl http://127.0.0.1:8000/api/todos/999   # 404 {"error": "todo not found"}

curl http://127.0.0.1:8000/api/todos/abc   # 400 {"error": "id must be an integer"}

curl -X DELETE http://127.0.0.1:8000/api/todos/1   # 200 {"ok": true}

curl http://127.0.0.1:8000/api/todos/1     # 404(已经删了)

```



### 4.4 出错时怎么读信息



你已经见过两种错误来源:一种是框架的 `parse_body` 返回的 422(带校验详情),一种是你自己 `json(..., 4xx)` 返回的错误体。将来真正跑起来,你还会遇到"没被接住"的异常——比如数据库被锁。先别慌,看三样东西:终端里 Mojo 打印的堆栈(它一定会指出抛出点在哪个文件的哪一行)、响应里的 `{"error": ...}`(本教程的约定,框架的默认错误页也类似)、以及状态码(5xx 都是服务端问题,4xx 都是请求的问题)。把错误变成 JSON 而不是裸崩溃,是第 5 章 `recovery` 中间件要替你做的事。



### 4.5 常见坑



- **`/api/todos/{id}` 与 `/api/todos` 顺序**:nova 的路由匹配会区分静态段与参数段,两者共存没有问题;但别把 `{id}` 写成 `{id}/`(尾斜杠不一致会不匹配)。

- **`req.param("id")` 拼错键名**:抛错(键不存在),说明路径占位符与代码不一致,检查路由注册。

- **把"不存在"当成 500 或 422**:查不到就 404,别让框架以为服务坏了。



---



## 第 5 章 让它成体系:中间件



**你将做**:手写两个中间件——`recovery`(兜底 500,避免裸崩溃)与 `logger`(给每个请求打印访问日志),并理解中间件链的执行顺序。



**你将学到**:中间件就是 `(req, pipeline) -> Response` 的函数;`pipeline.next(req)` 把请求继续往下传。



**你需要**:第 4 章结束时的工程。



先制造一个痛点。假如 `list_todos` 里数据库操作抛异常(比如表被删了),现在会发生什么?终端会吐一个 Mojo 异常,客户端收到一个不太友好的响应。没有日志、没有兜底。第 5 章的中间件解决这两件事。



### 5.1 中间件:`src/app/middlewares.mojo`



新建 `src/app/middlewares.mojo`:



```mojo

"""教程手写的两个中间件:兜底 recovery 与访问日志 logger.



中间件就是一个函数:``(NovaRequest, Pipeline) -> Response``。

``pipeline.next(req)`` 把请求继续往下传,返回值是最终响应。

"""

from std.python import Python

from std.time import perf_counter_ns



from nova.core.request import NovaRequest

from nova.core.middleware import Pipeline

from nova.http import Response

from nova.http.responses import json





def _s(v: Int) raises -> String:

    """Int -> String(经 Python str,避免手写)."""

    return String(Python.evaluate("lambda x: str(x)")(Python.int(v)))





def recovery_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:

    """最外层:任何未捕获异常都变成 500 JSON,而不是裸崩溃."""

    try:

        return pipeline.next(req^)

    except:

        print("[recovery] 未处理的异常 -> 返回 500")

        return json('{"error": "internal server error"}', 500)





def logger_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:

    """逐条记录访问日志(方法、路径、状态码、耗时)."""

    # req 会在 pipeline.next(req^) 中被转移,先把要用的字段拷出来。

    var method = req.method

    var url = req.url

    var t0 = perf_counter_ns()

    var resp = pipeline.next(req^)

    var ms = (perf_counter_ns() - t0) // 1_000_000

    print("[logger] " + method + " " + url + " -> " + _s(resp.status) + " (" + _s(ms) + " ms)")

    return resp^

```



**中间件就是一个函数,不是类。** 签名与处理器几乎一样,只是多了一个 `pipeline`:调用 `pipeline.next(req)` 就是把请求**交到下一层**。`next` 返回的响应沿原路返回,所以你可以在"放行前"(记录开始时间)和"返回后"(打印状态码)各做各的事。



**顺序就是洋葱。** 你在 `main` 里先注册 `recovery`、再注册 `logger`,那么一个请求的路径是:recovery → logger → 路由处理器 →(返回)logger → recovery。所以 `recovery` 是**最外层**,任何更内层(包括 logger 和处理器)抛出的异常都会落到它手里,变成 500 JSON——这正是"兜底"的意义。想让某个中间件只管某一段 URL?在函数里判断 `req.url` 再决定放行或短路即可。



**注意 `req` 的所有权**:`pipeline.next(req^)` 会转移 `req`,之后就不能再读它了——所以 `logger` 先把 `method`/`url` 拷出来。这是 Mojo 所有权语义在写框架时的常态:谁传出去,谁就别再用。



### 5.2 注册并验证



`src/main.mojo` 整体替换为:



```mojo

"""第 5 章结束时的 main.mojo:接入自定义中间件."""

from nova.app import Nova

from nova.core.middleware import MiddlewareHandler

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text



from app.db import init_db

from app.todos import list_todos, create_todo, get_todo, delete_todo

from app.middlewares import recovery_middleware, logger_middleware





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app(dsn: String = "sqlite:///todo.db") raises -> Nova:

    init_db(dsn)

    var app = Nova()

    # 中间件按注册顺序执行:recovery 在最外层兜底。

    app.add_middleware(MiddlewareHandler(recovery_middleware))

    app.add_middleware(MiddlewareHandler(logger_middleware))

    app.get("/", hello)

    app.get("/health", health)

    app.get("/api/todos", list_todos)

    app.post("/api/todos", create_todo)

    app.get("/api/todos/{id}", get_todo)

    app.delete("/api/todos/{id}", delete_todo)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



`MiddlewareHandler(...)` 是把中间件函数"包"成框架认识的形式(框架用 trait 统一调度)。验证:



```bash

pixi run run

curl http://127.0.0.1:8000/api/todos

curl http://127.0.0.1:8000/api/todos/999

```



服务终端会输出类似:



```text

[logger] GET /api/todos -> 200 (0 ms)

[logger] GET /api/todos/999 -> 404 (0 ms)

```



想亲眼看 `recovery` 生效?临时让某个处理器抛个异常(比如在 `list_todos` 里加一行 `raise Error("boom")`),请求会得到 500 JSON,而终端打出 `[recovery] 未处理的异常 -> 返回 500`——服务进程没有崩溃,还在正常响应其它请求。验证完删掉那行。



### 5.3 常见坑



- **中间件里抛了异常但没被外层接住**:保证 `recovery` 是最先注册的那个,否则它兜不住前面的异常。

- **`pipeline.next(req^)` 之后再读 `req`**:编译报"use of uninitialized value",把要用的字段提前拷出来(见 `logger`)。

- **想给响应加自定义响应头**:在 `next` 返回的 `resp` 上改 `resp.headers` 再返回,和记录日志是同一个位置。



---



## 第 6 章 收尾:OpenAPI、测试与运行形态



**你将做**:给 API 一份机器可读的 OpenAPI 描述和 Swagger UI 页面;用 `TestClient` 写一组自动化测试;最后用正确的姿势运行服务。



**你将学到**:`RouteDesc` 手写路由描述、`TestClient` 进程内测试(不起真实端口)、测试用独立数据库。



**你需要**:第 5 章结束时的工程。



到这一步,功能已经完整。这一章让它"可交接、可回归、可上线"。



### 6.1 一份 API 描述:`/openapi.json` 与 `/docs`



> 省事的做法:Nova 能从路由表派生这两条 —— `app.enable_openapi_docs()` 之后
> `run()` 就托管 `GET /openapi.json` 与 `GET /docs`(见 `docs/openapi.md`),
> 一行不用多写。本章仍然手工构建,目的是让你看到 OpenAPI 文档从哪来——
> `RouteDesc` 描述 + `emit_openapi_json` 生成 + `swagger_ui_html` 渲染,
> 托管入口只是把这条管线搬进了 `run()`。需要精确的请求/响应体 schema 或
> 自定义 `servers` 时,手工管线依然是正路。



`src/main.mojo` 整体替换为:



```mojo

"""Todo API —— 从零教程的最终形态."""

from std.collections import List



from nova.app import Nova

from nova.core.middleware import MiddlewareHandler

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text, html

from nova.openapi import RouteDesc, emit_openapi_json, swagger_ui_html



from app.db import init_db

from app.todos import list_todos, create_todo, get_todo, delete_todo

from app.middlewares import recovery_middleware, logger_middleware





def hello(req: NovaRequest) raises -> Response:

    """GET / —— 验证服务活着."""

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    """GET /health —— 健康检查(部署探针用)."""

    return json('{"status": "ok"}')





def build_app(dsn: String = "sqlite:///todo.db") raises -> Nova:

    """组装应用:初始化数据库 + 中间件 + 路由.



    dsn 参数化让测试能指向自己的临时数据库。

    """

    init_db(dsn)



    var app = Nova()

    # 中间件按注册顺序执行:recovery 在最外层兜底。

    app.add_middleware(MiddlewareHandler(recovery_middleware))

    app.add_middleware(MiddlewareHandler(logger_middleware))



    app.get("/", hello)

    app.get("/health", health)



    app.get("/api/todos", list_todos)

    app.post("/api/todos", create_todo)

    app.get("/api/todos/{id}", get_todo)

    app.delete("/api/todos/{id}", delete_todo)



    app.get("/openapi.json", openapi_json)

    app.get("/docs", docs_ui)

    return app^





def openapi_json(req: NovaRequest) raises -> Response:

    """GET /openapi.json —— 机器可读的 OpenAPI 3.0 描述."""

    return json(

        emit_openapi_json(_openapi_routes(), "Todo API", "1.0.0", "A todo API from the Nova tutorial.")

    )





def docs_ui(req: NovaRequest) raises -> Response:

    """GET /docs —— Swagger UI 页面."""

    return html(swagger_ui_html())





def _openapi_routes() raises -> List[RouteDesc]:

    """描述我们公开的每个端点(供 /openapi.json 使用)."""

    var routes = List[RouteDesc]()

    routes.append(RouteDesc.new("get", "/", "Service root", "meta"))

    routes.append(RouteDesc.new("get", "/api/todos", "List all todos", "todos"))

    routes.append(RouteDesc.new("post", "/api/todos", "Create a todo", "todos"))

    routes.append(RouteDesc.new("get", "/api/todos/{id}", "Get one todo", "todos"))

    routes.append(RouteDesc.new("delete", "/api/todos/{id}", "Delete a todo", "todos"))

    return routes^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000 (交互文档: /docs)")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

```



`RouteDesc` 就是"路由的自述":方法、路径、一句话摘要、分组标签。把所有端点收进 `_openapi_routes()`,`emit_openapi_json(...)` 生成标准 OpenAPI 3.0 文档,`swagger_ui_html()` 生成一个加载 `/openapi.json` 的交互页面。浏览器打开 `http://127.0.0.1:8000/docs`,你会看到一个可点击调用的 API 文档——这是给协作方和未来的自己最好的礼物。



### 6.2 自动化测试:`src/test_todo.mojo`



新建 `src/test_todo.mojo`:



```mojo

"""第 6 章:用 TestClient 从进程内完整验证 Todo API.



运行: pixi run test

不需要真的启动 HTTP 服务器——TestClient 直接在内存里驱动应用。

"""

from std.collections import List

from std.python import Python, PythonObject



from nova.testing import TestClient, body_text

from nova.testing.check import check



from main import build_app





def _str_to_bytes(s: String) raises -> List[UInt8]:

    """把请求体字符串变成 HTTP 层要的字节列表."""

    var out = List[UInt8]()

    var p = s.unsafe_ptr()

    for i in range(s.byte_length()):

        out.append(p.unsafe_offset(i)[])

    return out^





def _remove_if_exists(path: String) raises:

    _ = Python.evaluate(

        "lambda p: __import__('os').remove(p) if __import__('os').path.exists(p) else None"

    )(PythonObject(path))





def main() raises:

    # 每个测试进程一个干净数据库。

    _remove_if_exists("test_todo.db")

    var app = build_app("sqlite:///test_todo.db")

    var client = TestClient.from_app(app)



    # 1. 健康检查

    var r0 = client.get("/health")

    check(r0.status == 200, "/health 应该 200")

    check(body_text(r0).find('"status": "ok"') >= 0, "/health 响应体")



    # 2. 空列表

    var r1 = client.get("/api/todos")

    check(r1.status == 200, "GET /api/todos 应该 200")

    check(body_text(r1).find("[]") >= 0, "初始列表为空")



    # 3. 创建

    var r2 = client.post("/api/todos", body=_str_to_bytes('{"title": "buy milk"}'))

    check(r2.status == 201, "POST 应返回 201")

    var b2 = body_text(r2)

    check(b2.find('"id": 1') >= 0, "创建结果带自增 id=1")

    check(b2.find('"title": "buy milk"') >= 0, "创建结果回显 title")



    # 4. 列表现在有数据了

    var r3 = client.get("/api/todos")

    check(body_text(r3).find('"title": "buy milk"') >= 0, "列表包含新创建的待办")



    # 5. 查单条

    var r4 = client.get("/api/todos/1")

    check(r4.status == 200, "GET /api/todos/1 应该 200")

    check(body_text(r4).find('"done": false') >= 0, "done 默认是 false")



    # 6. 不存在的 id -> 404

    var r5 = client.get("/api/todos/999")

    check(r5.status == 404, "查不到应返回 404")



    # 7. 空标题 -> 422(被 TodoIn 的 schema 拦下)

    var r6 = client.post("/api/todos", body=_str_to_bytes('{"title": ""}'))

    check(r6.status == 422, "空 title 应 422")



    # 8. 删除后再查 -> 404

    var r7 = client.delete("/api/todos/1")

    check(r7.status == 200, "DELETE 应该 200")

    var r8 = client.get("/api/todos/1")

    check(r8.status == 404, "删除后应 404")



    print("教程冒烟测试全部通过 ✓")

```



这次我们没有起真实端口——`TestClient.from_app(app)` 在**进程内**直接驱动应用,快且不需要端口,CI 里跑最稳。测试里两次调用 `build_app` 的地方注意:每次用独立的 `dsn`(这里是 `test_todo.db`)并先删旧文件,保证可重复执行。



测试断言用 `nova.testing.check.check(条件, 描述)`:失败会立刻打印原因并让进程以非零码退出——这正是 CI 需要的"失败要看得见"。跑起来:



```bash

pixi run test

```



预期输出(节选):



```text

[logger] GET /health -> 200 (0 ms)

[logger] GET /api/todos -> 200 (0 ms)

[logger] POST /api/todos -> 201 (0 ms)

...

教程冒烟测试全部通过 ✓

```



### 6.3 运行形态与下一步



**本地开发**:`pixi run run`,打开 `/docs` 点着玩。**多进程(生产)**:nova 内置多 worker 运行模式——用 `--workers 4` 启动,多个进程共享端口(这正是第 1 章 `reuse_port=True` 的意义),配合 `/health` 做负载均衡与探针。想用几进程、怎么优雅重启,参考部署与运行章节。



**练习(强烈建议动手)**:给 API 加 `PATCH /api/todos/{id}`(把 `done` 翻转为 `true`)。提示:新增字段时的输入契约怎么做、`save` 是纯插入而"更新"要走 Query 的 filter + update(参考数据库章节),更新完再用 `TypedRow` 读回来。做出来后,顺手给 `test_todo.mojo` 补一个用例。做完这一题,你对 nova 的 ORM 就真正入门了。



**你已经拥有的**:一个带持久化、校验、错误语义、中间件、OpenAPI 文档和自动化测试的 REST 服务。对照文档菜单,现在你能看懂这些页面在说什么:核心功能里的"路由/请求/响应"、"中间件";数据库章节的"模型/引擎/查询";测试章节;以及发布部署的 worker 模式。



下一站,把 UI 加进来(模板、静态文件、会话、登录)会走向"完整应用"的教程;直接啃 `nova-demo` 或 `nova-starter` 仓库则是看"生产级参考实现"的捷径。祝你写下一个应用时,还记得今天每一章的"为什么"。

