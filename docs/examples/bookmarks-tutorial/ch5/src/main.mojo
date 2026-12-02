"""Nova Bookmarks —— 第五章:CSRF + 记住我.

在第四章「受保护的书签」之上,把密钥钉进 Python ``sys`` 槽位
(auth 模块的 app_secret() 从这里读),并新增 remember_me_auto
中间件:会话中间件之后、路由之前,会话缺失但 remember_me JWT
合法时自动重建登录态。

正文里这一章的重点是 auth.mojo(CSRF token + JWT)与 views 里
每个 POST 的 token 校验;这里的装配只是把它们串起来。
"""

from std.python import Python, PythonObject

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.static import StaticFiles
from nova.session import mount_session

from app.auth import remember_me_auto
from app.db import init_db
from app.views import (
    bookmarks_page,
    create_bookmark_post,
    delete_bookmark_post,
    index_page,
    login_page,
    login_post,
    logout_post,
    new_bookmark_page,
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
    except:
        print("[bookmarks] 未处理的异常 -> 500")
        return text("Something went wrong.", 500)


def build_app(dsn: String = "sqlite:///bookmarks.db") raises -> Nova:
    """组装应用:数据库、密钥、会话、记住我、静态与全部路由."""
    init_db(dsn)

    # auth 模块的 app_secret() 从 sys._bmk_secret 读密钥(CSRF/JWT 共用)。
    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_secret = PythonObject(_secret())

    var app = Nova()

    # 兜底在最外层。
    app.add_middleware(MiddlewareHandler(_recovery))

    # 会话中间件(signed cookie + 服务端存储)。
    _ = mount_session(app, secret=_secret())

    # 记住我:会话缺失时用 JWT cookie 自动登录,需在会话中间件之后。
    app.add_middleware(MiddlewareHandler(remember_me_auto))

    # 静态资产:/static/app.css 等。
    app.mount_static("/static", StaticFiles("static/"))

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

    return app^


def main() raises:
    var app = build_app()
    print("Nova Bookmarks(第五章)运行在 http://127.0.0.1:8000")
    app.run(
        host="127.0.0.1",
        port=8000,
        reuse_port=True,
        graceful_shutdown_ms=3_000,
    )
