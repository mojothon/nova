"""Nova Bookmarks —— 第三章:账号(注册/登录/登出).

数据库、首页与静态资产沿用第二章;本章挂上会话中间件,并实现
``/register`` / ``/login`` / ``/logout`` 三组路由。

CSRF、书签、多语言分别在后续章节登场。
"""

from std.python import Python, PythonObject

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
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
    """签名密钥:优先环境变量 ``BOOKMARKS_SECRET``,本地演示用兜底值。"""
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
    except e:
        print("[bookmarks] 未处理的异常 -> 500 | " + String(e))
        return text("Something went wrong.", 500)


def build_app(dsn: String = "sqlite:///bookmarks.db") raises -> Nova:
    """组装应用:数据库、兜底、会话、静态与账号路由."""
    init_db(dsn)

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
