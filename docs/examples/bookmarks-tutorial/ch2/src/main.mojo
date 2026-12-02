"""第二章:数据库与第一张 Jinja2 页面.

表结构先行:users + bookmarks 两张表,bookmarks 外键指向 users。
随后挂上 /static 与 Jinja2 首页(templates/ 与 static/ 在工程根,
资产代码见正文)。

运行: pixi run run(等价于 mojo run src/main.mojo)
"""

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.static import StaticFiles

from app.db import init_db
from app.views import index_page


def _recovery(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """最外层兜底:未捕获异常变成 500,而不是裸崩溃。"""
    try:
        return pipeline.next(req^)
    except e:
        print("[bookmarks] unhandled exception -> 500 | " + String(e))
        return text("Something went wrong.", 500)


def build_app() raises -> Nova:
    init_db()
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_recovery))
    app.mount_static("/static", StaticFiles("static/"))
    app.get("/", index_page)
    return app^


def main() raises:
    var app = build_app()
    print("Nova Bookmarks 运行在 http://127.0.0.1:8000")
    app.run(host="127.0.0.1", port=8000, reuse_port=True, graceful_shutdown_ms=3_000)
