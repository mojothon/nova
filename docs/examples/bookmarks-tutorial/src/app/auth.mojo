"""认证与防护 —— 会话用户、CSRF(Synchronizer Token)、JWT「记住我」.

本模块提供机制(auth 原语与中间件),页面流程在 ``views``:
- 会话读写: ``current_user_id`` / ``current_username`` / ``login_user`` / ``logout_user``
- 用户查询: ``find_user_by_username``
- CSRF: Synchronizer Token —— token 存在服务端会话,表单以隐藏字段提交
- 记住我: 7 天 HS256 JWT 放进 ``remember_me`` cookie,``remember_me_auto``
  中间件在会话缺失时自动重建登录态
"""

from std.python import Python, PythonObject

from nova.middlewares.pipeline import Pipeline
from nova.core.rand import constant_time_compare, random_hex
from nova.core.request import NovaRequest
from nova.http import Response
from nova.orm import Query
from nova.orm.rowvalue import Row
from nova.security import jwt_create, jwt_verify
from nova.session import session_destroy, session_get, session_rotate, session_set

from app.db import get_engine
from app.models import User


# ── 应用级密钥(启动时由 main 写入 sys 槽位)──────────────


def app_secret() raises -> String:
    """读取挂在 Python ``sys`` 上的会话/签名密钥。"""
    var sys_mod = Python.import_module("sys")
    return String(sys_mod._bmk_secret)


# ── Python 小工具 ────────────────────────────────────────


def is_some(v: PythonObject) raises -> Bool:
    """判断 Python 对象不是 None。"""
    var hit = Python.evaluate("lambda x: x is not None")(v)
    return Int(py=Python.int(hit)) != 0


# ── 会话读写 ─────────────────────────────────────────────


def session_str(req: NovaRequest, key: String) raises -> String:
    """读会话里字符串值;键不存在时返回空串。"""
    var sess = session_get(req)
    var v = sess.get(key, PythonObject(""))
    return String(v)


def current_user_id(req: NovaRequest) raises -> String:
    """当前登录用户的 id(未登录为空串)。"""
    return session_str(req, "user_id")


def current_username(req: NovaRequest) raises -> String:
    return session_str(req, "username")


def login_user(req: NovaRequest, uid: Int, username: String) raises:
    """把登录态写进会话,并旋转 session id(防会话固定)。"""
    session_set(req, "user_id", PythonObject(String(uid)))
    session_set(req, "username", PythonObject(username))
    session_rotate(req)


def logout_user(req: NovaRequest) raises:
    """销毁服务端会话。"""
    session_destroy(req)


# ── 用户查询 ─────────────────────────────────────────────


def find_user_by_username(name: String) raises -> Row:
    """按用户名查用户;命中返回整行,查不到返回空行(``len(row) == 0``).

    第七章之前这里用 find_all + Python 全表过滤;现在改成 WHERE 查询,
    走 users(username) 唯一索引,而不是把所有行读进内存再筛。
    """
    var engine = get_engine()
    var q = Query[User]()
    q.bind(engine)
    q.filter_eq("username", PythonObject(name))
    return q.first()


# ── CSRF:Synchronizer Token ──────────────────────────────


def csrf_token_for(req: NovaRequest) raises -> String:
    """取(必要时生成)本会话的 CSRF token。"""
    var t = session_str(req, "csrf")
    if t == "":
        t = random_hex(32)
        session_set(req, "csrf", PythonObject(t))
    return t


def csrf_valid(req: NovaRequest, sent: String) raises -> Bool:
    """恒定时间比对表单提交值与服务端会话里的 token。"""
    var expected = session_str(req, "csrf")
    if expected == "" or sent == "":
        return False
    return constant_time_compare(expected, sent)


# ── 记住我(JWT)──────────────────────────────────────────


def build_remember_token(uid: Int, email: String) raises -> String:
    """签发 14 天的「记住我」JWT(role=user)。"""
    return jwt_create(app_secret(), String(uid), "user", email, 1209600)


def _remembered_username(sub: String) raises -> String:
    """JWT 里的用户 id 仍存在于库时返回其用户名,否则空串.

    主键查找用 find_by_id,一条 WHERE id = ? 就够,不必全表扫描。
    """
    var engine = get_engine()
    var row = engine.find_by_id[User](Int(sub))
    if len(row) == 0:
        return ""
    return row.get("username").as_text()


def remember_me_auto(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """会话缺失但携带合法 remember_me cookie 时自动重建登录态。

    放在 session 中间件之后、页面守卫之前。无效/过期 token 一律忽略,
    继续以匿名身份走完管线。
    """
    if current_user_id(req) != "":
        return pipeline.next(req^)
    var token = req.cookie("remember_me")
    if token == "":
        return pipeline.next(req^)
    try:
        var claims = jwt_verify(app_secret(), token)
        var sub = String(claims["sub"])
        var name = _remembered_username(sub)
        if name != "":
            login_user(req, Int(sub), name)
    except:
        # 签名无效 / 过期 / 用户已删除:按匿名继续,不阻断请求
        pass
    return pipeline.next(req^)
