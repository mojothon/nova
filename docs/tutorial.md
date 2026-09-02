# 教程：代办事项 API

本教程通过构建一个完整的 Todo API 来演示 Nova 的核心功能。

> 注：内核仓库(`src/`)只包含库与极简入口。本教程构建的完整示例应用
> 对应独立仓库 **nova-demo**(`/home/rontom/mojo_project/nova-demo`)——
> 教程中的 `src/app/...` 路径指 `nova-demo/src/...`,在其中构建与运行。

## 目标

构建以下 API：

- `GET /todos` — 获取所有待办事项
- `GET /todos/{id}` — 获取单个待办事项
- `POST /todos` — 创建待办事项
- `PUT /todos/{id}` — 更新待办事项
- `DELETE /todos/{id}` — 删除待办事项

## 步骤 1：定义模型

```mojo
# src/app/models/todo.mojo
from nova.orm import NovaModel

struct Todo(NovaModel, Movable, Copyable):
    var id: Int
    var title: String
    var completed: Bool
    var created_at: String

    @comptime
    def table_name() -> String:
        return "todos"
```

## 步骤 2：初始化数据库

```mojo
# src/app/database.mojo
from std.python import Python
from nova.orm import SQLiteDriver, Engine
from app.models.todo import Todo

def init_db() raises -> Engine:
    var driver = SQLiteDriver("sqlite:///todos.db")
    var engine = Engine(driver^)
    engine.create_tables(Todo)
    return engine^
```

## 步骤 3：编写 Handler

```mojo
# src/app/controllers/todo.mojo
from std.python import Python
from nova.core.request import NovaRequest
from nova.core.exception import http_exception
from nova.http.responses import json_response, json_response_list
from nova.orm.engine import Engine
from app.models.todo import Todo

var db_engine: Optional[Engine] = Optional.none()


def list_todos(req: NovaRequest) raises -> Response:
    var todos = db_engine.value().find_all(Todo)
    return json_response_list(todos)


def get_todo(req: NovaRequest) raises -> Response:
    var tid = req.param("id")
    var todo = db_engine.value().find_by_id(Todo, tid)
    return json_response(todo)


def create_todo(req: NovaRequest) raises -> Response:
    # 解析请求体
    var body = ""
    for b in req.body:
        body += chr(Int(b))

    var py_json = Python.import_module("json")
    var data = py_json.loads(body)
    var title = String(data["title"])

    var todo = Todo(
        id=0, title=title, completed=False,
        created_at=String(py_json.dumps("2024-01-01")),
    )
    db_engine.value().save(todo)
    return json_response(todo, 201)


def update_todo(req: NovaRequest) raises -> Response:
    var tid = req.param("id")
    var todo = db_engine.value().find_by_id(Todo, tid)

    var body = ""
    for b in req.body:
        body += chr(Int(b))
    var py_json = Python.import_module("json")
    var data = py_json.loads(body)

    if "title" in data:
        todo.title = String(data["title"])
    if "completed" in data:
        todo.completed = data["completed"]

    db_engine.value().save(todo)
    return json_response(todo)


def delete_todo(req: NovaRequest) raises -> Response:
    var tid = req.param("id")
    var todo = db_engine.value().find_by_id(Todo, tid)
    db_engine.value().delete(todo)
    return json_response(todo)
```

## 步骤 4：组装应用

```mojo
# src/main.mojo
from nova import Nova
from nova.middlewares import LoggerMiddleware, RequestIDMiddleware
from app.database import init_db
from app.controllers import todo

def main() raises:
    # 初始化数据库
    todo.db_engine = Optional(init_db())

    # 创建应用
    var app = Nova()

    # 添加中间件
    app.add_middleware(LoggerMiddleware())
    app.add_middleware(RequestIDMiddleware())

    # 注册 Todo 路由
    app.get("/todos", todo.list_todos)
    app.get("/todos/{id}", todo.get_todo)
    app.post("/todos", todo.create_todo)
    app.put("/todos/{id}", todo.update_todo)
    app.delete("/todos/{id}", todo.delete_todo)

    # 启动
    print("Todo API running on http://localhost:8080")
    app.run(port=8080)
```

## 步骤 5：运行

在独立示例仓库 nova-demo 中运行本教程的完整应用:

```bash
cd /home/rontom/mojo_project/nova-demo
pixi run build && ./nova_demo
```

(内核仓库的 `src/main.mojo` 是极简演示入口,仅含 `GET /` 与 `GET /health`,
可直接 `pixi run mojo run -I src src/main.mojo` 启动,但不含本教程的路由。)

## 测试 API

```bash
# 创建 Todo
curl -X POST http://localhost:8080/todos \
  -H "Content-Type: application/json" \
  -d '{"title": "学习 Mojo"}'

# 获取所有 Todo
curl http://localhost:8080/todos

# 更新 Todo
curl -X PUT http://localhost:8080/todos/1 \
  -H "Content-Type: application/json" \
  -d '{"completed": true}'

# 删除 Todo
curl -X DELETE http://localhost:8080/todos/1
```

## 扩展

- **添加认证**：添加 JWT 认证中间件保护 `/todos` 路由
- **添加 CORS**：添加 `CORSMiddleware` 支持跨域访问
- **添加异常处理**：注册 404/422 异常处理器
- **添加 OpenAPI**：导出 `/openapi.json` API 文档
