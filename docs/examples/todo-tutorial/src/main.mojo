"""Todo API —— 从零教程的最终形态.



按章节渐进构建的完整应用:

第 6 章结束后的 main.mojo。

"""

from std.collections import List



from nova.app import Nova

from nova.middlewares.pipeline import MiddlewareHandler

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

