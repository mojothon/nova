"""第 5 章结束时的 main.mojo:接入自定义中间件."""

from nova.app import Nova

from nova.middlewares.pipeline import MiddlewareHandler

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

