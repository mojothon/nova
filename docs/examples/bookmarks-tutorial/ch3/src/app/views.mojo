"""第三章:注册、登录与登出.

会话原语在 ``auth``;本模块只管页面流程:
- ``index_page`` 根据登录态渲染首页
- ``register_*`` 注册(校验 + bcrypt 哈希 + 入库 + 自动登录)
- ``login_*`` 登录(核对 bcrypt)
- ``logout_post`` 登出

CSRF 尚未登场——表单先「裸奔」,第 5 章给它上 Synchronizer Token。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import FormData, Response
from nova.http.responses import redirect
from nova.http.template import TemplateResponse
from nova.security import hash_password, verify_password

from app.auth import (
    current_user_id,
    current_username,
    find_user_by_username,
    is_some,
    login_user,
    logout_user,
)
from app.db import get_engine
from app.models import User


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
    """每个页面的公共上下文:当前页标识 + 登录用户(未登录为空串)。"""
    var d = Python.dict()
    _dict_set(d, "page", PythonObject(page))
    _dict_set(d, "user", PythonObject(current_username(req)))
    return d


def _field(fd: FormData, name: String) raises -> String:
    """从解析好的表单里取单个字段值(缺省空串)。"""
    var vals = fd.get_all(name)
    if len(vals) == 0:
        return ""
    return vals[0]


def _valid_email(email: String) -> Bool:
    """最朴素的邮箱形状检查:有一个 @ 且 @ 后面有点。"""
    return email.find("@") >= 0 and email.find(".", email.find("@")) >= 0


# ── 页面 ─────────────────────────────────────────────────


def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 首页:根据登录态切换欢迎文案。"""
    var d = _ctx(req, "index")
    if current_user_id(req) == "":
        _dict_set(d, "signed_in", PythonObject(False))
    else:
        _dict_set(d, "signed_in", PythonObject(True))
    return _render("templates/index.html", d)


def register_page(req: NovaRequest) raises -> Response:
    """GET /register —— 注册表单。"""
    var d = _ctx(req, "register")
    return _render("templates/register.html", d)


def register_post(req: NovaRequest) raises -> Response:
    """POST /register —— 校验、建号、自动登录。"""
    var fd = req.form()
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
    return redirect("/", 303)


def login_page(req: NovaRequest) raises -> Response:
    """GET /login —— 登录表单。"""
    var d = _ctx(req, "login")
    return _render("templates/login.html", d)


def login_post(req: NovaRequest) raises -> Response:
    """POST /login —— 校验口令,成功则建立会话。"""
    var fd = req.form()
    var username = _field(fd, "username")
    var password = _field(fd, "password")
    var row = find_user_by_username(username)

    var ok = False
    var uid = 0
    if is_some(row):
        var uid_py = Python.int(row[0])
        uid = Int(py=uid_py)
        ok = verify_password(password, String(row[3]))

    if not ok:
        var d = _ctx(req, "login")
        var errs = Python.list()
        _ = errs.append(PythonObject("Wrong username or password."))
        _dict_set(d, "errors", errs)
        _dict_set(d, "old_username", PythonObject(username))
        return _render("templates/login.html", d, status=401)

    login_user(req, uid, username)
    return redirect("/", 303)


def logout_post(req: NovaRequest) raises -> Response:
    """POST /logout —— 销毁会话并回首页。"""
    logout_user(req)
    return redirect("/", 303)
