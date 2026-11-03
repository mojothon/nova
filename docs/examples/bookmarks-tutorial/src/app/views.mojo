"""页面流程 —— 每个路由 handler 对应一页或一次表单提交。

页面用 Jinja2 渲染(``TemplateResponse.jinja2``),模板上下文是 Python
dict:i18n 的 ``t()`` 绑定在里,渲染前把页面变量 ``__setitem__`` 进去。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import Cookie, FormData, Response, SameSite
from nova.http.responses import redirect, set_cookie, text
from nova.http.template import TemplateResponse
from nova.i18n import i18n_context, locale
from nova.security import hash_password, verify_password

from app.auth import (
    build_remember_token,
    csrf_token_for,
    csrf_valid,
    current_user_id,
    current_username,
    find_user_by_username,
    is_some,
    login_user,
    logout_user,
)
from app.db import get_engine
from app.models import Bookmark, User
from nova.orm import Query


# ── 模板与上下文小工具 ───────────────────────────────────


def _dict_set(d: PythonObject, k: String, v: PythonObject) raises:
    """往 Python dict 里放一个键值。"""
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        d, PythonObject(k), v
    )


def _render(name: String, ctx: PythonObject, status: Int = 200) raises -> Response:
    """渲染 templates/ 下的 Jinja2 模板为响应。"""
    return TemplateResponse.jinja2(name, ctx, status=status)


def _ctx(req: NovaRequest, page: String) raises -> PythonObject:
    """每个页面的公共上下文:语言、翻译函数、当前用户、错误列表。

    已登录时额外带上 CSRF token —— 顶栏的退出按钮需要它。
    """
    var d = i18n_context(req)
    _dict_set(d, "page", PythonObject(page))
    _dict_set(d, "lang", PythonObject(locale(req)))
    _dict_set(d, "user", PythonObject(current_username(req)))
    _dict_set(d, "errors", Python.list())
    if current_user_id(req) != "":
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return d


def _field(fd: FormData, name: String) raises -> String:
    """从解析好的表单里取单个字段值(缺省空串)。"""
    var vals = fd.get_all(name)
    if len(vals) == 0:
        return ""
    return vals[0]


# ── 公共页面 ─────────────────────────────────────────────


def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 落地页:未登录引导注册,已登录引导去书签。"""
    var d = _ctx(req, "index")
    return _render("templates/index.html", d)


# ── 注册 ─────────────────────────────────────────────────


def register_page(req: NovaRequest) raises -> Response:
    """GET /register —— 注册表单。"""
    var d = _ctx(req, "register")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/register.html", d)


def _valid_email(email: String) -> Bool:
    return email.find("@") >= 0 and email.find(".", email.find("@")) >= 0


def register_post(req: NovaRequest) raises -> Response:
    """POST /register —— 校验、建号、自动登录。"""
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var username = _field(fd, "username")
    var email = _field(fd, "email")
    var password = _field(fd, "password")

    var errors = Python.list()
    if username == "":
        _ = errors.append(PythonObject("err.username_required"))
    elif len(find_user_by_username(username)) > 0:
        _ = errors.append(PythonObject("err.username_taken"))
    if not _valid_email(email):
        _ = errors.append(PythonObject("err.email_invalid"))
    if len(password.bytes()) < 6:
        _ = errors.append(PythonObject("err.password_short"))

    if len(errors) > 0:
        var d = _ctx(req, "register")
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
        _dict_set(d, "errors", errors)
        _dict_set(d, "old_username", PythonObject(username))
        _dict_set(d, "old_email", PythonObject(email))
        return _render("templates/register.html", d, status=422)

    var u = User()
    u.username = username
    u.email = email
    u.password_hash = hash_password(password)

    # 双保险:上面的预检是给用户的即时反馈,唯一索引才是硬保证——
    # 并发注册同名时,两条 INSERT 只有一条能成功,败者在这里撞上 UNIQUE 约束。
    try:
        var engine = get_engine()
        var new_id = engine.save[User](u)
        login_user(req, new_id, username)
        return redirect("/bookmarks", 303)
    except:
        # 数据库拒绝了重复用户名:与预检给出同一个错误,表单回显旧值。
        var d2 = _ctx(req, "register")
        _dict_set(d2, "csrf_token", PythonObject(csrf_token_for(req)))
        var errs2 = Python.list()
        _ = errs2.append(PythonObject("err.username_taken"))
        _dict_set(d2, "errors", errs2)
        _dict_set(d2, "old_username", PythonObject(username))
        _dict_set(d2, "old_email", PythonObject(email))
        return _render("templates/register.html", d2, status=422)


# ── 登录 / 登出 ──────────────────────────────────────────


def login_page(req: NovaRequest) raises -> Response:
    """GET /login —— 登录表单。"""
    var d = _ctx(req, "login")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/login.html", d)


def login_post(req: NovaRequest) raises -> Response:
    """POST /login —— 校验口令;勾选记住我则签发 JWT cookie。"""
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var username = _field(fd, "username")
    var password = _field(fd, "password")
    var row = find_user_by_username(username)

    var ok = False
    var uid = 0
    var email = ""
    if len(row) > 0:
        uid = row.get("id").as_int()
        email = row.get("email").as_text()
        ok = verify_password(password, row.get("password_hash").as_text())

    if not ok:
        var d = _ctx(req, "login")
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
        var errs = Python.list()
        _ = errs.append(PythonObject("err.bad_login"))
        _dict_set(d, "errors", errs)
        _dict_set(d, "old_username", PythonObject(username))
        return _render("templates/login.html", d, status=401)

    login_user(req, uid, username)
    var resp = redirect("/bookmarks", 303)
    if _field(fd, "remember") != "":
        var token = build_remember_token(uid, email)
        set_cookie(
            resp,
            Cookie(
                "remember_me",
                token,
                path="/",
                max_age=1209600,
                http_only=True,
                same_site=SameSite.LAX,
            ),
        )
    return resp^


def logout_post(req: NovaRequest) raises -> Response:
    """POST /logout —— 销毁会话并清掉 remember_me cookie。"""
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)
    logout_user(req)
    var resp = redirect("/", 303)
    set_cookie(
        resp,
        Cookie(
            "remember_me",
            "",
            path="/",
            max_age=0,
            http_only=True,
            same_site=SameSite.LAX,
        ),
    )
    return resp^


# ── 书签 ─────────────────────────────────────────────────


def bookmarks_page(req: NovaRequest) raises -> Response:
    """GET /bookmarks —— 当前用户的书签列表。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var d = _ctx(req, "bookmarks")
    var engine = get_engine()
    # WHERE user_id = ?:只读当前用户的书签,而不是全表读入再在 Python 里筛。
    var q = Query[Bookmark]()
    q.bind(engine)
    q.filter_eq("user_id", PythonObject(Int(current_user_id(req))))
    var mine = q.all()
    var items = Python.list()
    for i in range(len(mine)):
        var r = mine[i].copy()
        var dd = Python.dict()
        _dict_set(dd, "id", PythonObject(r[0].as_text()))
        _dict_set(dd, "title", PythonObject(r[2].as_text()))
        _dict_set(dd, "url", PythonObject(r[3].as_text()))
        _ = items.append(dd)
    _dict_set(d, "bookmarks", items)
    return _render("templates/bookmarks.html", d)


def new_bookmark_page(req: NovaRequest) raises -> Response:
    """GET /bookmarks/new —— 添加书签表单。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var d = _ctx(req, "new")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/bookmark_form.html", d)


def create_bookmark_post(req: NovaRequest) raises -> Response:
    """POST /bookmarks/new —— 校验并保存新书签。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var title = _field(fd, "title")
    var url = _field(fd, "url")

    var errors = Python.list()
    if title == "":
        _ = errors.append(PythonObject("err.title_required"))
    if url == "" or not (url.startswith("http://") or url.startswith("https://")):
        _ = errors.append(PythonObject("err.url_required"))

    if len(errors) > 0:
        var d = _ctx(req, "new")
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
        _dict_set(d, "errors", errors)
        _dict_set(d, "old_title", PythonObject(title))
        _dict_set(d, "old_url", PythonObject(url))
        return _render("templates/bookmark_form.html", d, status=422)

    var b = Bookmark()
    b.user_id = Int(current_user_id(req))
    b.title = title
    b.url = url
    var engine = get_engine()
    _ = engine.save[Bookmark](b)
    return redirect("/bookmarks", 303)


def delete_bookmark_post(req: NovaRequest) raises -> Response:
    """POST /bookmarks/delete —— 只能删除属于当前用户的书签。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var id_s = _field(fd, "bookmark_id")
    var engine = get_engine()
    # 归属校验与删除合成一条 SQL:WHERE id = ? AND user_id = ?。
    # 别人的书签(或已不存在)命不中条件 → 0 行,统一 404,不泄露存在性。
    var q = Query[Bookmark]()
    q.bind(engine)
    q.filter_eq("id", PythonObject(Int(id_s)))
    q.filter_eq("user_id", PythonObject(Int(current_user_id(req))))
    var removed = q.delete()
    if removed == 0:
        return text("Not found", 404)
    return redirect("/bookmarks", 303)
