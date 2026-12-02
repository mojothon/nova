"""Nova Bookmarks —— 第二篇教程的最终形态(第 7 章).

带登录(会话 + 密码哈希 + JWT 记住我)、书签增/查/删(Jinja2 页面 +
表单 + CSRF)、多语言(en/zh),以及唯一索引与按列查询(第七章)。
路由与装配都在 ``build_app()``。
"""

from std.python import Python, PythonObject

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.http.static import StaticFiles
from nova.i18n import mount_i18n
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


def _catalog() raises -> PythonObject:
    """i18n 文案表:{locale: {key: message}}。占位符用 ``{name}``。"""
    var setk = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")

    var en = Python.dict()
    _ = setk(en, PythonObject("app.name"), PythonObject("Nova Bookmarks"))
    _ = setk(en, PythonObject("nav.home"), PythonObject("Home"))
    _ = setk(en, PythonObject("nav.bookmarks"), PythonObject("My Bookmarks"))
    _ = setk(en, PythonObject("nav.new"), PythonObject("Add Bookmark"))
    _ = setk(en, PythonObject("nav.login"), PythonObject("Log in"))
    _ = setk(en, PythonObject("nav.register"), PythonObject("Register"))
    _ = setk(en, PythonObject("nav.logout"), PythonObject("Log out"))
    _ = setk(en, PythonObject("home.title"), PythonObject("Bookmark anything worth reading again."))
    _ = setk(en, PythonObject("home.lead"), PythonObject("Sign in to keep a personal list of links you want to revisit."))
    _ = setk(en, PythonObject("auth.welcome"), PythonObject("Welcome back, {name}!"))
    _ = setk(en, PythonObject("auth.register_prompt"), PythonObject("Create an account to start saving links."))
    _ = setk(en, PythonObject("auth.remember"), PythonObject("Keep me signed in on this device"))
    _ = setk(en, PythonObject("form.username"), PythonObject("Username"))
    _ = setk(en, PythonObject("form.email"), PythonObject("Email"))
    _ = setk(en, PythonObject("form.password"), PythonObject("Password"))
    _ = setk(en, PythonObject("form.title"), PythonObject("Title"))
    _ = setk(en, PythonObject("form.url"), PythonObject("URL"))
    _ = setk(en, PythonObject("action.login"), PythonObject("Log in"))
    _ = setk(en, PythonObject("action.register"), PythonObject("Create account"))
    _ = setk(en, PythonObject("action.logout"), PythonObject("Log out"))
    _ = setk(en, PythonObject("action.delete"), PythonObject("Remove"))
    _ = setk(en, PythonObject("action.save"), PythonObject("Save bookmark"))
    _ = setk(en, PythonObject("err.username_required"), PythonObject("Username is required."))
    _ = setk(en, PythonObject("err.email_invalid"), PythonObject("Please enter a valid email address."))
    _ = setk(en, PythonObject("err.password_short"), PythonObject("Password must be at least 6 characters."))
    _ = setk(en, PythonObject("err.username_taken"), PythonObject("That username is already taken."))
    _ = setk(en, PythonObject("err.bad_login"), PythonObject("Wrong username or password."))
    _ = setk(en, PythonObject("err.title_required"), PythonObject("Title is required."))
    _ = setk(en, PythonObject("err.url_required"), PythonObject("URL is required and must start with http:// or https://."))
    _ = setk(en, PythonObject("err.csrf"), PythonObject("Form expired, please try again."))
    _ = setk(en, PythonObject("empty.bookmarks"), PythonObject("No bookmarks yet — add your first one."))
    _ = setk(en, PythonObject("bookmarks.heading"), PythonObject("My Bookmarks"))
    _ = setk(en, PythonObject("new.heading"), PythonObject("Add a Bookmark"))
    _ = setk(en, PythonObject("footer.msg"), PythonObject("Built with Nova."))

    var zh = Python.dict()
    _ = setk(zh, PythonObject("app.name"), PythonObject("Nova 书签"))
    _ = setk(zh, PythonObject("nav.home"), PythonObject("首页"))
    _ = setk(zh, PythonObject("nav.bookmarks"), PythonObject("我的书签"))
    _ = setk(zh, PythonObject("nav.new"), PythonObject("添加书签"))
    _ = setk(zh, PythonObject("nav.login"), PythonObject("登录"))
    _ = setk(zh, PythonObject("nav.register"), PythonObject("注册"))
    _ = setk(zh, PythonObject("nav.logout"), PythonObject("退出"))
    _ = setk(zh, PythonObject("home.title"), PythonObject("收藏一切值得再读的链接。"))
    _ = setk(zh, PythonObject("home.lead"), PythonObject("登录后保存你的专属链接清单。"))
    _ = setk(zh, PythonObject("auth.welcome"), PythonObject("欢迎回来,{name}!"))
    _ = setk(zh, PythonObject("auth.register_prompt"), PythonObject("创建账号,开始收藏链接。"))
    _ = setk(zh, PythonObject("auth.remember"), PythonObject("在此设备上保持登录"))
    _ = setk(zh, PythonObject("form.username"), PythonObject("用户名"))
    _ = setk(zh, PythonObject("form.email"), PythonObject("邮箱"))
    _ = setk(zh, PythonObject("form.password"), PythonObject("密码"))
    _ = setk(zh, PythonObject("form.title"), PythonObject("标题"))
    _ = setk(zh, PythonObject("form.url"), PythonObject("网址"))
    _ = setk(zh, PythonObject("action.login"), PythonObject("登录"))
    _ = setk(zh, PythonObject("action.register"), PythonObject("创建账号"))
    _ = setk(zh, PythonObject("action.logout"), PythonObject("退出"))
    _ = setk(zh, PythonObject("action.delete"), PythonObject("删除"))
    _ = setk(zh, PythonObject("action.save"), PythonObject("保存书签"))
    _ = setk(zh, PythonObject("err.username_required"), PythonObject("请输入用户名。"))
    _ = setk(zh, PythonObject("err.email_invalid"), PythonObject("请输入有效的邮箱地址。"))
    _ = setk(zh, PythonObject("err.password_short"), PythonObject("密码至少需要 6 个字符。"))
    _ = setk(zh, PythonObject("err.username_taken"), PythonObject("该用户名已被占用。"))
    _ = setk(zh, PythonObject("err.bad_login"), PythonObject("用户名或密码错误。"))
    _ = setk(zh, PythonObject("err.title_required"), PythonObject("请输入标题。"))
    _ = setk(zh, PythonObject("err.url_required"), PythonObject("请输入网址(http:// 或 https:// 开头)。"))
    _ = setk(zh, PythonObject("err.csrf"), PythonObject("表单已过期,请重试。"))
    _ = setk(zh, PythonObject("empty.bookmarks"), PythonObject("还没有书签——从上方添加第一条吧。"))
    _ = setk(zh, PythonObject("bookmarks.heading"), PythonObject("我的书签"))
    _ = setk(zh, PythonObject("new.heading"), PythonObject("添加书签"))
    _ = setk(zh, PythonObject("footer.msg"), PythonObject("由 Nova 构建。"))

    var cat = Python.dict()
    _ = setk(cat, PythonObject("en"), en)
    _ = setk(cat, PythonObject("zh"), zh)
    return cat


def build_app(dsn: String = "sqlite:///bookmarks.db") raises -> Nova:
    """组装完整应用:数据库、密钥、中间件、静态、路由."""
    init_db(dsn)

    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_secret = PythonObject(_secret())

    var app = Nova()

    # 兜底在最外层。
    app.add_middleware(MiddlewareHandler(_recovery))

    # 会话中间件(signed cookie + 服务端存储)。
    _ = mount_session(app, secret=_secret())

    # 记住我:会话缺失时用 JWT cookie 自动登录,需在会话中间件之后。
    app.add_middleware(MiddlewareHandler(remember_me_auto))

    # 多语言:?lang= 优先,其次 cookie,再 Accept-Language。
    _ = mount_i18n(
        app,
        ["en", "zh"],
        "en",
        _catalog(),
        cookie_name="lang",
        query_param="lang",
    )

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
    print("Nova Bookmarks 运行在 http://127.0.0.1:8000")
    app.run(
        host="127.0.0.1",
        port=8000,
        reuse_port=True,
        graceful_shutdown_ms=3_000,
    )
