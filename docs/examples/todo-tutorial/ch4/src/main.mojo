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

