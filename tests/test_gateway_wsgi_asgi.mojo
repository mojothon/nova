# Nova gateway adapters (WSGI / ASGI) test suite.
#
# Exercises:
#   * WSGIApp — environ population (method, path, query, headers, body),
#     start_response status/headers, iterable body collection
#   * ASGIApp — scope construction, receive() body, send() reassembly
#   * Response mapping back into native flare Response


from std.python import Python, PythonObject
from std.collections import List, Dict
from std.os import abort
from nova.http import Request
from nova.http import Response
from nova.core.request import NovaRequest
from nova.gateway import WSGIApp, ASGIApp
from nova.http.responses import _string_to_bytes, text
from nova.app import Nova
from nova.routing.group import RouterGroup
from nova.testing.client import TestClient


# ── Helpers ──────────────────────────────────────────────────────────────


def _bytes_to_str(bytes: List[UInt8]) -> String:
    var s = String(capacity_bytes=len(bytes) + 1)
    var p = bytes.unsafe_ptr()
    for i in range(len(bytes)):
        s += chr(Int(p[unsafe_offset=i]))
    return s


def _make_request(
    method: String, url: String, body: List[UInt8] = List[UInt8](),
) raises -> NovaRequest:
    """Build a NovaRequest with optional header injection."""
    var req = NovaRequest(
        Request(method, url, body.copy()), Dict[String, String](),
    )
    return req^


def _inject(src: String) raises -> PythonObject:
    """exec() *src* into a fresh namespace and return it."""
    var ns = Python.evaluate("lambda: dict()")()
    var _exec = Python.evaluate("lambda c, n: exec(c, n)")
    _ = _exec(PythonObject(src), ns)
    return ns


def _get(ns: PythonObject, name: String) raises -> PythonObject:
    return Python.evaluate("lambda d, k: d[k]")(ns, PythonObject(name))


def _assert_true(cond: Bool, msg: String):
    if not cond:
        print("FAIL:", msg)
        abort()
    else:
        print("PASS:", msg)


def _status(resp: Response) -> Int:
    return resp.status


# ── WSGI ─────────────────────────────────────────────────────────────────


def _wsgi_source() -> String:
    return """
def _test_wsgi_app(environ, start_response):
    path = environ.get('PATH_INFO', '')
    query = environ.get('QUERY_STRING', '')
    xh = environ.get('HTTP_X_CUSTOM', '')
    ct = environ.get('CONTENT_TYPE', '')
    body = environ['wsgi.input'].read()
    start_response('201 Created', [
        ('Content-Type', 'text/plain'),
        ('X-Python', 'yes'),
    ])
    out = ('path=' + path + ';query=' + query + ';x=' + xh
           + ';ct=' + ct).encode('utf-8') + b';body=' + body
    return [out]
"""


def test_wsgi_get() raises:
    """WSGI app receives method/path/query/headers; response mapped back."""
    var ns = _inject(_wsgi_source())
    var wsgi_app = _get(ns, "_test_wsgi_app")
    var gw = WSGIApp(wsgi_app)

    var req = _make_request("GET", "/hello?q=1")
    req.headers["X-Custom"] = "hi"
    var resp = gw.handle(req)

    _assert_true(
        _status(resp) == 201, "WSGI status 201 mapped back"
    )
    _assert_true(
        resp.headers.get("Content-Type") == "text/plain",
        "WSGI Content-Type header mapped back",
    )
    _assert_true(
        resp.headers.get("X-Python") == "yes",
        "WSGI custom header mapped back",
    )
    var body = _bytes_to_str(resp.body)
    _assert_true(
        body == "path=/hello;query=q=1;x=hi;ct=;body=",
        "WSGI body carries environ path/query/header: got '" + body + "'",
    )


def test_wsgi_post_body() raises:
    """`wsgi.input` carries the request body bytes."""
    var ns = _inject(_wsgi_source())
    var gw = WSGIApp(_get(ns, "_test_wsgi_app"))

    var body_bytes = _string_to_bytes("payload-123")
    var req = _make_request("POST", "/ingest", body_bytes)
    req.headers["Content-Type"] = "application/octet-stream"
    var resp = gw.handle(req)

    var body = _bytes_to_str(resp.body)
    _assert_true(
        body.endswith(";ct=application/octet-stream;body=payload-123"),
        "WSGI POST body + content-type reach environ: got '" + body + "'",
    )


# ── ASGI ─────────────────────────────────────────────────────────────────


def _asgi_source() -> String:
    return """
async def _test_asgi_app(scope, receive, send):
    body = b''
    while True:
        msg = await receive()
        if msg['type'] == 'http.request':
            body += msg.get('body', b'')
            if not msg.get('more_body', False):
                break
    await send({
        'type': 'http.response.start',
        'status': 202,
        'headers': [
            (b'content-type', b'application/json'),
            (b'x-asgi', b'ok'),
        ],
    })
    payload = (scope['method'].encode() + b'|' + scope['path'].encode()
               + b'|' + scope['query_string'] + b'|' + body)
    await send({'type': 'http.response.body', 'body': payload})
"""


def test_asgi_get() raises:
    """ASGI app receives scope and returns mapped response."""
    var ns = _inject(_asgi_source())
    var asgi_app = _get(ns, "_test_asgi_app")
    var gw = ASGIApp(asgi_app)

    var req = _make_request("GET", "/api/items?page=2")
    var resp = gw.handle(req)

    _assert_true(
        _status(resp) == 202, "ASGI status 202 mapped back"
    )
    _assert_true(
        resp.headers.get("Content-Type") == "application/json",
        "ASGI Content-Type header mapped back",
    )
    _assert_true(
        resp.headers.get("X-Asgi") == "ok",
        "ASGI custom header mapped back",
    )
    var body = _bytes_to_str(resp.body)
    _assert_true(
        body == "GET|/api/items|page=2|",
        "ASGI body carries scope method/path/query: got '" + body + "'",
    )


def test_asgi_post_body() raises:
    """`receive()` delivers the request body across the bridge."""
    var ns = _inject(_asgi_source())
    var gw = ASGIApp(_get(ns, "_test_asgi_app"))

    var body_bytes = _string_to_bytes("JSON-DATA")
    var req = _make_request("POST", "/submit", body_bytes)
    var resp = gw.handle(req)

    var body = _bytes_to_str(resp.body)
    _assert_true(
        body == "POST|/submit||JSON-DATA",
        "ASGI receive() body reaches app: got '" + body + "'",
    )


# ── Mounting on a real route: app.any (V2-08) ─────────────────────────
#
# 这几个用例钉的不是适配器本身 —— 适配器一直能跑 —— 而是「它能被挂在真实
# 路由上」这件事。此前 Nova 只有 get/post/... 七个入口，网关那种「什么方法
# 都吃」的应用注册成 GET 之后，POST 与任何没名字的方法都是 404；app.any 补
# 的正是这个入口。


def _wsgi_method_source() -> String:
    """回显 REQUEST_METHOD 与 PATH_INFO —— 「哪个方法进来了」必须看得见。"""
    return """
def _test_wsgi_method(environ, start_response):
    start_response('200 OK', [('Content-Type', 'text/plain')])
    return [(environ['REQUEST_METHOD'] + '|' + environ['PATH_INFO']).encode()]
"""


def _asgi_method_source() -> String:
    """回显 scope 的 method / path，外加 receive() 拿到的请求体。"""
    return """
async def _test_asgi_method(scope, receive, send):
    msg = await receive()
    body = msg.get('body', b'')
    await send({'type': 'http.response.start', 'status': 200,
                'headers': [(b'content-type', b'text/plain')]})
    await send({'type': 'http.response.body',
                'body': (scope['method'] + '|' + scope['path']).encode()
                        + b'|' + body})
"""


def _park(name: String, app: PythonObject) raises:
    """把 Python 应用挂到 ``sys`` 上 —— 路由 handler 不是闭包，只能这样带进去。"""
    var setter = Python.evaluate(
        "lambda n, a: setattr(__import__('sys'), n, a)"
    )
    _ = setter(PythonObject(name), app)


def _fetch(name: String) raises -> PythonObject:
    var getter = Python.evaluate("lambda n: getattr(__import__('sys'), n)")
    return getter(PythonObject(name))


def _wsgi_mounted(req: NovaRequest) raises -> Response:
    var gw = WSGIApp(_fetch("_nova_gw_wsgi"))
    return gw.handle(req)


def _asgi_mounted(req: NovaRequest) raises -> Response:
    var gw = ASGIApp(_fetch("_nova_gw_asgi"))
    return gw.handle(req)


def _exact(req: NovaRequest) raises -> Response:
    return text("exact-wins")


def _param(req: NovaRequest) raises -> Response:
    return text(req.param("id"))


def _two_params(req: NovaRequest) raises -> Response:
    """两个参数名都回出来 —— 用来看有没有从失败的匹配里漏参数过来。"""
    return text(req.param("a") + "|" + req.param("b"))


def test_wsgi_mounted_on_any_method() raises:
    """`app.any` 之后，GET 之外的方法也进得了 WSGI 应用（此前一律 404）."""
    var ns = _inject(_wsgi_method_source())
    _park("_nova_gw_wsgi", _get(ns, "_test_wsgi_method"))

    var app = Nova()
    app.any("/legacy", _wsgi_mounted)
    var client = TestClient.from_app(app)

    for m in ["GET", "POST", "DELETE", "FROBNICATE"]:
        var label = String(m)
        var resp = client.request(label, "/legacy")
        var body = _bytes_to_str(resp.body)
        _assert_true(
            _status(resp) == 200 and body == label + "|/legacy",
            "WSGI 挂载：" + label + " 应进到应用里，得到 '" + body + "'",
        )


def test_asgi_mounted_on_any_method() raises:
    """ASGI 侧同样：方法与请求体都送到 scope / receive()."""
    var ns = _inject(_asgi_method_source())
    _park("_nova_gw_asgi", _get(ns, "_test_asgi_method"))

    var app = Nova()
    app.any("/api", _asgi_mounted)
    var client = TestClient.from_app(app)

    var payload = _string_to_bytes("payload")
    var resp = client.request("POST", "/api", body=payload^)
    var body = _bytes_to_str(resp.body)
    _assert_true(
        _status(resp) == 200 and body == "POST|/api|payload",
        "ASGI 挂载：POST 与请求体都进到应用里，得到 '" + body + "'",
    )


def test_any_yields_to_exact_method() raises:
    """具体方法优先 —— 同一路径上 app.get 盖住 app.any，而不是相反."""
    var ns = _inject(_wsgi_method_source())
    _park("_nova_gw_wsgi", _get(ns, "_test_wsgi_method"))

    var app = Nova()
    app.any("/mix", _wsgi_mounted)
    app.get("/mix", _exact)
    var client = TestClient.from_app(app)

    var on_get = _bytes_to_str(client.request("GET", "/mix").body)
    _assert_true(
        on_get == "exact-wins",
        "同一路径上 GET 走具体那条路由，得到 '" + on_get + "'",
    )
    var on_post = _bytes_to_str(client.request("POST", "/mix").body)
    _assert_true(
        on_post == "POST|/mix",
        "没有具体路由的 POST 落到通配，得到 '" + on_post + "'",
    )


def test_any_keeps_path_params() raises:
    """回退到通配那一次匹配，路径参数照样要对 —— 回退前会清掉半途写进去的."""
    var app = Nova()
    app.any("/items/{id}", _param)

    # 精确方法那条路会先半途写进参数再失配（GET 有 /deep/{a}/tail，但请求的
    # 是 /deep/1/other）⇒ 回退到通配时必须从干净的 dict 开始，否则上一个路由
    # 的参数名会漏进这次请求。
    app.get("/deep/{a}/tail", _exact)
    app.any("/deep/{b}/other", _two_params)
    var client = TestClient.from_app(app)

    var body = _bytes_to_str(client.request("PUT", "/items/42").body)
    _assert_true(body == "42", "通配路由的路径参数解析：得到 '" + body + "'")

    var both = _bytes_to_str(client.request("GET", "/deep/1/other").body)
    _assert_true(
        both == "|1",
        "回退时参数 dict 是干净的（不该有漏过来的 a）：得到 '" + both + "'",
    )


def test_group_any_under_prefix() raises:
    """RouterGroup 也有 any —— 前缀照常带上."""
    var ns = _inject(_wsgi_method_source())
    _park("_nova_gw_wsgi", _get(ns, "_test_wsgi_method"))

    var app = Nova()
    var group = RouterGroup("/api")
    group.any("/legacy", _wsgi_mounted)
    app.include_router(group)
    var client = TestClient.from_app(app)

    var body = _bytes_to_str(client.request("DELETE", "/api/legacy").body)
    _assert_true(
        body == "DELETE|/api/legacy",
        "RouterGroup.any 带上前缀：得到 '" + body + "'",
    )


def test_any_stays_out_of_introspection() raises:
    """通配路由不进 walk_routes —— OpenAPI 里没有「任意方法」这个操作."""
    var app = Nova()
    app.any("/legacy", _exact)
    app.get("/documented", _exact)

    var metas = app.router.value().walk_routes()
    var seen_any = False
    var seen_get = False
    for i in range(len(metas)):
        if metas[i].method == "*":
            seen_any = True
        if metas[i].method == "GET":
            seen_get = True
    _assert_true(seen_get, "具体方法的路由照常出现在 introspection 里")
    _assert_true(
        not seen_any,
        "通配路由不进 introspection —— 硬塞一个 '*' 只会产出不合法的文档",
    )


# ── Runner ───────────────────────────────────────────────────────────────


def test_wsgi_bad_status_raises() raises:
    """A WSGI status without a leading code is rejected by name."""
    var src = _wsgi_source().replace("201 Created", "NOK")
    var ns = _inject(src)
    var gw = WSGIApp(_get(ns, "_test_wsgi_app"))
    var req = _make_request("GET", "/hello")
    var caught = False
    try:
        _ = gw.handle(req)
    except err:
        caught = True
        _assert_true(
            String(err).find("gateway: status carries no leading status code") != -1,
            "the error names the malformed status: " + String(err),
        )
    _assert_true(caught, "a non-numeric WSGI status is rejected")


def main() raises:
    test_wsgi_bad_status_raises()
    test_wsgi_get()
    test_wsgi_post_body()
    test_asgi_get()
    test_asgi_post_body()
    test_wsgi_mounted_on_any_method()
    test_asgi_mounted_on_any_method()
    test_any_yields_to_exact_method()
    test_any_keeps_path_params()
    test_group_any_under_prefix()
    test_any_stays_out_of_introspection()
    print("All gateway tests done")
