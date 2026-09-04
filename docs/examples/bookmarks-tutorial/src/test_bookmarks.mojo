"""第 7 章收尾:用 TestClient 从进程内完整验证书签应用.

运行: pixi run test

TestClient 直接在内存里驱动应用,不需要起 HTTP 服务器;它自带 cookie
jar,登录态、remember_me 都与真实浏览器行为一致。第七章新增两条断言:
重复注册同名被拒(应用层与数据库层各一条)。
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http import HeaderMap
from nova.testing import TestClient, body_text
from nova.testing.check import check

from app.db import get_engine
from app.models import User
from main import build_app


def _str_to_bytes(s: String) raises -> List[UInt8]:
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _urlencode(d: PythonObject) raises -> String:
    """把字段 dict 编码成 application/x-www-form-urlencoded。"""
    var enc = Python.evaluate("lambda d: __import__('urllib.parse', fromlist=['urlencode']).urlencode(d)")
    return String(enc(d))


def _form_body(d: PythonObject) raises -> List[UInt8]:
    return _str_to_bytes(_urlencode(d))


def _form_headers() raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Content-Type", "application/x-www-form-urlencoded")
    return h^


def _fields(username: String, email: String, password: String, csrf: String, remember: String) raises -> PythonObject:
    var d = Python.dict()
    var setk = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
    _ = setk(d, PythonObject("csrf_token"), PythonObject(csrf))
    _ = setk(d, PythonObject("username"), PythonObject(username))
    _ = setk(d, PythonObject("email"), PythonObject(email))
    _ = setk(d, PythonObject("password"), PythonObject(password))
    _ = setk(d, PythonObject("remember"), PythonObject(remember))
    return d


def _bookmark_fields(csrf: String, title: String, url: String) raises -> PythonObject:
    var d = Python.dict()
    var setk = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
    _ = setk(d, PythonObject("csrf_token"), PythonObject(csrf))
    _ = setk(d, PythonObject("title"), PythonObject(title))
    _ = setk(d, PythonObject("url"), PythonObject(url))
    return d


def _csrf_from(html_body: String) -> String:
    """从渲染好的表单里提取 CSRF token(Jinja2 转义不改变十六进制值)。"""
    var marker = 'name="csrf_token" value="'
    var i = html_body.find(marker)
    if i < 0:
        return ""
    var start = i + len(marker.bytes())
    var end = html_body.find('"', start)
    if end < 0:
        return ""
    return String(html_body[byte=start:end])


def _ok(name: String) raises:
    print("[ok]", name)


def main() raises:
    # 每次测试用干净的库。
    _ = Python.evaluate(
        "lambda f: __import__('os').path.exists(f) and __import__('os').remove(f)"
    )(PythonObject("bookmarks.db"))

    var app = build_app("sqlite:///bookmarks.db")
    var client = TestClient.from_app(app)

    # 1) 首页:默认英文
    var r = client.get("/")
    check(r.status == 200)
    check(body_text(r).find("Nova Bookmarks") >= 0)
    _ok("1 home renders in English")

    # 2) 注册页:表单带 CSRF token
    r = client.get("/register")
    check(r.status == 200)
    var html = body_text(r)
    var csrf = _csrf_from(html)
    check(csrf != "")
    _ok("2 register form carries csrf")

    # 3) 密码过短 → 422 + 错误文案
    r = client.post(
        "/register",
        body=_form_body(_fields("alice", "alice@example.com", "123", csrf, "")),
        headers=_form_headers(),
    )
    check(r.status == 422)
    check(body_text(r).find("at least 6") >= 0)
    _ok("3 short password rejected with 422")

    # 4) 正常注册 → 303 到 /bookmarks,拿到会话 cookie
    r = client.post(
        "/register",
        body=_form_body(_fields("alice", "alice@example.com", "secret123", csrf, "")),
        headers=_form_headers(),
    )
    check(r.status == 303)
    check(client.cookie("sid") != "")
    _ok("4 register auto-login sets session cookie")

    # 5) 我的书签:空态文案
    r = client.get("/bookmarks")
    check(r.status == 200)
    html = body_text(r)
    check(html.find("My Bookmarks") >= 0)
    check(html.find("No bookmarks yet") >= 0)
    _ok("5 bookmarks list shows empty state")

    # 6) 添加书签:非法 URL 被拒,合法 URL 成功
    r = client.post(
        "/bookmarks/new",
        body=_form_body(_bookmark_fields(csrf, "Nova docs", "ftp://bad")),
        headers=_form_headers(),
    )
    check(r.status == 422)

    r = client.post(
        "/bookmarks/new",
        body=_form_body(_bookmark_fields(csrf, "Nova docs", "https://nova.example")),
        headers=_form_headers(),
    )
    check(r.status == 303)

    r = client.get("/bookmarks")
    html = body_text(r)
    check(html.find("Nova docs") >= 0)
    _ok("6 add bookmark creates + lists it")

    # 7) 删除书签
    r = client.post(
        "/bookmarks/delete",
        body=_form_body(_urlencode_fields("1", csrf)),
        headers=_form_headers(),
    )
    check(r.status == 303)
    r = client.get("/bookmarks")
    check(body_text(r).find("No bookmarks yet") >= 0)
    _ok("7 delete bookmark works")

    # 8) 多语言:?lang=zh 渲染中文
    r = client.get("/?lang=zh")
    check(r.status == 200)
    html = body_text(r)
    check(html.find("收藏一切值得再读的链接") >= 0)
    check(html.find("我的书签") >= 0)
    _ok("8 zh locale renders Chinese copy")

    # 9) 登出:会话销毁,受保护页回到登录
    r = client.post("/logout", body=_form_body(_urlencode_fields("", csrf)), headers=_form_headers())
    check(r.status == 303)
    r = client.get("/bookmarks")
    check(r.status == 302)
    _ok("9 logout clears session; guard redirects")

    # 10) 登录 + 记住我 → 清掉会话后仅凭 remember_me 自动登录
    r = client.get("/login")
    check(r.status == 200)
    csrf = _csrf_from(body_text(r))
    check(csrf != "")
    r = client.post(
        "/login",
        body=_form_body(_fields("alice", "", "secret123", csrf, "on")),
        headers=_form_headers(),
    )
    check(r.status == 303)
    var remember = client.cookie("remember_me")
    check(remember != "")
    _ok("10a login with remember sets jwt cookie")

    client.clear_cookies()
    client.set_cookie("remember_me", remember)
    r = client.get("/bookmarks")
    check(r.status == 200)
    check(body_text(r).find("My Bookmarks") >= 0)
    _ok("10b remember-me restores session after cookie wipe")

    # 11) CSRF:无 token 的写请求被拒,状态 403
    var stripped = Python.dict()
    var setk = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
    _ = setk(stripped, PythonObject("username"), PythonObject("bob"))
    _ = setk(stripped, PythonObject("email"), PythonObject("bob@example.com"))
    _ = setk(stripped, PythonObject("password"), PythonObject("secret123"))
    r = client.post("/register", body=_form_body(stripped), headers=_form_headers())
    check(r.status == 403)
    _ok("11 csrf-less POST rejected with 403")

    # 12) 重复注册同名:应用层预检直接挡下 → 422 + 已被占用文案
    r = client.get("/register")
    check(r.status == 200)
    csrf = _csrf_from(body_text(r))
    check(csrf != "")
    r = client.post(
        "/register",
        body=_form_body(_fields("alice", "alice@example.com", "secret123", csrf, "")),
        headers=_form_headers(),
    )
    check(r.status == 422)
    check(body_text(r).find("That username is already taken") >= 0)
    _ok("12 duplicate username rejected with 422")

    # 13) 数据库级兜底:绕过应用层直接 save 同名用户,唯一索引拒绝写入
    var engine = get_engine()
    var dup = User()
    dup.username = "alice"
    dup.email = "alice@example.com"
    dup.password_hash = "irrelevant"
    var rejected = False
    try:
        _ = engine.save[User](dup)
    except:
        rejected = True
    check(rejected)
    _ok("13 unique index rejects duplicate at the database")

    print("书签教程冒烟测试全部通过:13 项断言 green")


def _urlencode_fields(id_s: String, csrf: String) raises -> PythonObject:
    """bookmark_id + csrf 的小字段表。"""
    var d = Python.dict()
    var setk = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")
    _ = setk(d, PythonObject("csrf_token"), PythonObject(csrf))
    _ = setk(d, PythonObject("bookmark_id"), PythonObject(id_s))
    return d
