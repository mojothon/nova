"""第五章:给所有 POST 上锁 —— CSRF 与「记住我」.

第四章的书签能增删查,但每个 POST 都是裸奔的:攻击者可以用一段
恶意网页借你已登录的浏览器会话偷偷提交删除(跨站请求伪造,CSRF)。
本章给每个写操作补上 Synchronizer Token(服务端会话存 token、表单
带隐藏字段、handler 恒定时间比对),并在登录页加上「记住我」——
14 天 JWT cookie,会话过期后由 remember_me_auto 中间件自动重建登录态。

错误文案仍是英文硬编码(第六章整体外置成 i18n 词条)。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import Cookie, FormData, Response, SameSite
from nova.http.responses import redirect, set_cookie, text
from nova.http.template import TemplateResponse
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
    """每个页面的公共上下文:当前页标识 + 登录用户 + 错误列表。

    已登录时额外带上 CSRF token —— 顶栏的退出按钮需要它。
    """
    var d = Python.dict()
    _dict_set(d, "page", PythonObject(page))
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


# ── 页面 ─────────────────────────────────────────────────


def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 落地页:未登录引导注册,已登录引导去书签。"""
    var d = _ctx(req, "index")
    return _render("templates/index.html", d)


def register_page(req: NovaRequest) raises -> Response:
    """GET /register —— 注册表单(带 CSRF 隐藏字段)。"""
    var d = _ctx(req, "register")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/register.html", d)


def _valid_email(email: String) -> Bool:
    """最朴素的邮箱形状检查:有一个 @ 且 @ 后面有点。"""
    return email.find("@") >= 0 and email.find(".", email.find("@")) >= 0


def register_post(req: NovaRequest) raises -> Response:
    """POST /register —— 校验、建号、自动登录,然后进书签页。"""
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var username = _field(fd, "username")
    var email = _field(fd, "email")
    var password = _field(fd, "password")

    var errors = Python.list()
    if username == "":
        _ = errors.append(PythonObject("Username is required."))
    elif is_some(find_user_by_username(username)):
        _ = errors.append(PythonObject("That username is already taken."))
    if not _valid_email(email):
        _ = errors.append(PythonObject("Please enter a valid email address."))
    if len(password.bytes()) < 6:
        _ = errors.append(PythonObject("Password must be at least 6 characters."))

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
    var engine = get_engine()
    var new_id = engine.save[User](u)

    login_user(req, new_id, username)
    return redirect("/bookmarks", 303)


def login_page(req: NovaRequest) raises -> Response:
    """GET /login —— 登录表单(带 CSRF 隐藏字段 + 记住我勾选)。"""
    var d = _ctx(req, "login")
    _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
    return _render("templates/login.html", d)


def login_post(req: NovaRequest) raises -> Response:
    """POST /login —— 校验口令;勾选记住我则签发 14 天 JWT cookie。"""
    var fd = req.form()
    if not csrf_valid(req, _field(fd, "csrf_token")):
        return text("Bad CSRF token", 403)

    var username = _field(fd, "username")
    var password = _field(fd, "password")
    var row = find_user_by_username(username)

    var ok = False
    var uid = 0
    var email = ""
    if is_some(row):
        var uid_py = Python.int(row[0])
        uid = Int(py=uid_py)
        email = String(row[2])
        ok = verify_password(password, String(row[3]))

    if not ok:
        var d = _ctx(req, "login")
        _dict_set(d, "csrf_token", PythonObject(csrf_token_for(req)))
        var errs = Python.list()
        _ = errs.append(PythonObject("Wrong username or password."))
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


# ── 书签(受保护) ─────────────────────────────────────────


def bookmarks_page(req: NovaRequest) raises -> Response:
    """GET /bookmarks —— 当前用户的书签列表。"""
    if current_user_id(req) == "":
        return redirect("/login")
    var d = _ctx(req, "bookmarks")
    var engine = get_engine()
    var rows = engine.find_all[Bookmark]()
    var mine = Python.evaluate(
        "lambda rows, u: [r for r in rows if r[1] == u]"
    )(rows, PythonObject(Int(current_user_id(req))))
    var items = Python.list()
    for i in range(len(mine)):
        var r = mine[i]
        var dd = Python.dict()
        _dict_set(dd, "id", r[0])
        _dict_set(dd, "title", r[2])
        _dict_set(dd, "url", r[3])
        _ = items.append(dd)
    _dict_set(d, "bookmarks", items)
    return _render("templates/bookmarks.html", d)


def new_bookmark_page(req: NovaRequest) raises -> Response:
    """GET /bookmarks/new —— 添加书签表单(带 CSRF 隐藏字段)。"""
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
        _ = errors.append(PythonObject("Title is required."))
    if url == "" or not (url.startswith("http://") or url.startswith("https://")):
        _ = errors.append(PythonObject("URL is required and must start with http:// or https://."))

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
    var rows = engine.find_all[Bookmark]()
    var mine = Python.evaluate(
        "lambda rows, i, u: any(r[0] == int(i) and r[1] == int(u) for r in rows)"
    )(rows, PythonObject(id_s), PythonObject(current_user_id(req)))
    if Int(py=Python.int(mine)) == 0:
        return text("Not found", 404)
    _ = engine.delete_by_id[Bookmark](Int(id_s))
    return redirect("/bookmarks", 303)
