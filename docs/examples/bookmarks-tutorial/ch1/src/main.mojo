"""第一章:一个能跑的骨架.

后续章节会在这个骨架上长出页面、数据库和登录。本章只回答一个问题:
nova 项目怎么搭起来、怎么跑?

运行: pixi run run(等价于 mojo run src/main.mojo)
"""

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text


def _recovery(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """最外层兜底:未捕获异常变成 500,而不是裸崩溃。"""
    try:
        return pipeline.next(req^)
    except e:
        print("[bookmarks] unhandled exception -> 500 | " + String(e))
        return text("Something went wrong.", 500)


def build_app() raises -> Nova:
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_recovery))
    app.get("/", home)
    return app^


def home(req: NovaRequest) raises -> Response:
    """GET / —— 占位首页."""
    return text("Nova Bookmarks is running.")


def main() raises:
    var app = build_app()
    print("Nova Bookmarks 运行在 http://127.0.0.1:8000")
    app.run(host="127.0.0.1", port=8000, reuse_port=True, graceful_shutdown_ms=3_000)
