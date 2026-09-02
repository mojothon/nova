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
from nova.http.responses import _string_to_bytes


# ── Helpers ──────────────────────────────────────────────────────────────


def _bytes_to_str(bytes: List[UInt8]) -> String:
    var s = String(capacity=len(bytes) + 1)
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
    var resp = gw.handle(req^)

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
    """wsgi.input carries the request body bytes."""
    var ns = _inject(_wsgi_source())
    var gw = WSGIApp(_get(ns, "_test_wsgi_app"))

    var body_bytes = _string_to_bytes("payload-123")
    var req = _make_request("POST", "/ingest", body_bytes)
    req.headers["Content-Type"] = "application/octet-stream"
    var resp = gw.handle(req^)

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
    var resp = gw.handle(req^)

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
    """receive() delivers the request body across the bridge."""
    var ns = _inject(_asgi_source())
    var gw = ASGIApp(_get(ns, "_test_asgi_app"))

    var body_bytes = _string_to_bytes("JSON-DATA")
    var req = _make_request("POST", "/submit", body_bytes)
    var resp = gw.handle(req^)

    var body = _bytes_to_str(resp.body)
    _assert_true(
        body == "POST|/submit||JSON-DATA",
        "ASGI receive() body reaches app: got '" + body + "'",
    )


# ── Runner ───────────────────────────────────────────────────────────────


def main() raises:
    test_wsgi_get()
    test_wsgi_post_body()
    test_asgi_get()
    test_asgi_post_body()
    print("All gateway tests done")
