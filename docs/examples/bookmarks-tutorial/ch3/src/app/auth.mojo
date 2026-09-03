"""第三章:会话基础 —— 登录态读写与用户查询.

会话数据由 ``mount_session``(main.mojo)挂载的签名 Cookie + 服务端存储
提供。本模块把「当前用户是谁」封装成几个原语,页面视图直接调用。

模块级可变状态在 Mojo 1.0 里不可行,因此会话状态全部挂在 ``req`` 上,
通过 ``nova.session`` 的 ``session_get`` / ``session_set`` 读写。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.session import session_destroy, session_get, session_rotate, session_set

from app.db import get_engine
from app.models import User


def is_some(v: PythonObject) raises -> Bool:
    """判断 Python 对象不是 None。"""
    var hit = Python.evaluate("lambda x: x is not None")(v)
    return Int(py=Python.int(hit)) != 0


def session_str(req: NovaRequest, key: String) raises -> String:
    """读会话里字符串值;键不存在时返回空串。"""
    var sess = session_get(req)
    var v = sess.get(key, PythonObject(""))
    return String(v)


def current_user_id(req: NovaRequest) raises -> String:
    """当前登录用户的 id(未登录为空串)。"""
    return session_str(req, "user_id")


def current_username(req: NovaRequest) raises -> String:
    """当前登录用户的用户名(未登录为空串)。"""
    return session_str(req, "username")


def login_user(req: NovaRequest, uid: Int, username: String) raises:
    """把登录态写进会话,并旋转 session id(防会话固定)。"""
    session_set(req, "user_id", PythonObject(String(uid)))
    session_set(req, "username", PythonObject(username))
    session_rotate(req)


def logout_user(req: NovaRequest) raises:
    """销毁服务端会话。"""
    session_destroy(req)


def find_user_by_username(name: String) raises -> PythonObject:
    """按用户名找用户;命中返回 (id, username, email, password_hash)。"""
    var engine = get_engine()
    var rows = engine.find_all[User]()
    return Python.evaluate(
        "lambda rows, n: next((r for r in rows if r[1] == n), None)"
    )(rows, PythonObject(name))
