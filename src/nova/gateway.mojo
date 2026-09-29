"""Nova Layer 4: WSGI / ASGI gateway adapters.

Lets Nova serve existing Python web applications (Flask, Django, WSGI
middleware stacks) and ASGI applications (FastAPI/Starlette, Quart,
plain ``async def`` apps) behind the Mojo HTTP core.

Both adapters translate a :class:`~nova.core.request.NovaRequest` into
the respective Python calling convention, run the app, and translate the
Python response back into a native :class:`~flare.http.Response`,
with the intent that Python apps appear as ordinary Nova handlers and
inherit the whole pipeline (middleware, tracing, rate limiting, …) —
see the note below for how to mount one on a route.

.. note::

   **Mount it with** ``Nova.any(path, handler)`` — the catch-all route
   registration.  A WSGI / ASGI app answers methods Nova has no helper
   for, so registering one with ``app.get`` leaves every other method a
   404.  A concrete-method route on the same path still wins: ``any`` is
   the fallback, not a takeover.  Catch-all routes are left out of the
   generated OpenAPI document, which has no way to say "any method".

   An earlier version of this docstring claimed :meth:`handle` *needs* the
   request by value and therefore cannot be called from a route handler.
   Measured wrong in 2026-09-20: ``gw.handle(req)`` compiles and runs
   inside a ``def(NovaRequest) raises -> Response`` handler — what does
   not compile is ``gw.handle(req^)``, because ``^`` cannot transfer out
   of a borrowed parameter.  The missing piece was only ever the catch-all
   entry point.

Example — mount it on a route::

    from nova.gateway import WSGIApp
    from std.python import Python

    def legacy(req: NovaRequest) raises -> Response:
        var wsgi_app = Python.import_module("legacy").wsgi_app
        var gw = WSGIApp(wsgi_app)
        return gw.handle(req)

    app.any("/legacy", legacy)      # every method, not just GET

Example — call the adapter directly (you own the request)::

    from nova.gateway import WSGIApp
    from std.python import Python

    var wsgi_app = Python.import_module("legacy").wsgi_app
    var gw = WSGIApp(wsgi_app)
    var resp = gw.handle(req)       # req is a NovaRequest you own
"""

from std.python import Python, PythonObject
from std.collections import List
from std.ffi import c_int, external_call
from nova.http import Response
from nova.http.streaming import _py_bytes_to_list

from nova.core.request import NovaRequest


# ── Request → Python dict ────────────────────────────────────────────────


def _req_to_python_dict(req: NovaRequest) raises -> PythonObject:
    """Serialize a NovaRequest into a plain Python dict.

    Keys: ``method``, ``path``, ``query``, ``headers`` (list of
    ``[name, value]`` pairs), ``body`` (``bytes``).
    """
    # 每请求都会走,所以这里不用任何 ``lambda`` 包装:``Python.evaluate`` 是
    # 「现场编译源码」,实测 ~10 µs / 次(直接方法调用 ~0.05 µs),一次请求的
    # 预算才 ~32 µs。``Python.dict`` / ``Python.list`` 与 ``__setitem__`` /
    # ``append`` 直调都不经过它。
    var d = Python.dict()
    _ = d.__setitem__("method", value=PythonObject(req.method))

    # Split "/path?query" once.
    var path = req.url
    var query = ""
    var qmark = req.url.find("?")
    if qmark != -1:
        path = String(req.url[byte=0:qmark])
        query = String(req.url[byte=qmark + 1:req.url.byte_length()])
    _ = d.__setitem__("path", value=PythonObject(path))
    _ = d.__setitem__("query", value=PythonObject(query))

    var hdrs = Python.list()
    for k in req.headers.keys():
        var v = req.headers[k]
        var pair = Python.list()
        _ = pair.append(PythonObject(k))
        _ = pair.append(PythonObject(v))
        _ = hdrs.append(pair)
    _ = d.__setitem__("headers", value=hdrs)

    # body: 一次调用从字节缓冲区构造 Python bytes。此前是 bytearray + 逐字节
    # ``append`` —— 每个字节一次跨界(1 KB body 就是 1024 次),还附带两处
    # ``Python.evaluate``(构造 bytearray 与最后的 ``bytes()``)。
    # 返回类型必须是 ``UInt64``:``orm/sqlite_ffi.mojo`` 已经用这个签名声明过同一个
    # 符号,同一编译单元里同名 ``external_call`` 签名不一致会直接编译失败
    # ("existing function with conflicting signature")。
    var body_addr = external_call["PyBytes_FromStringAndSize", UInt64](
        req.body.unsafe_ptr(), len(req.body)
    )
    _ = external_call["PyDict_SetItemString", c_int](
        d, "body".as_c_string_slice(), body_addr
    )
    # dict 已经持有自己的引用,交出构造时拿到的那一个。
    _ = external_call["Py_DecRef", NoneType](body_addr)
    return d


# ── Python response → flare Response ─────────────────────────────────────


# 响应体缓冲 → ``List[UInt8]`` 用 ``nova/http/streaming.mojo`` 里那个:它走
# ``PyBytes_AsStringAndSize`` / ``PyByteArray_AsStringAndSize`` 直接拿 CPython
# 的缓冲区 memcpy,一次跨界搞定。这里此前有一份「``len(b)`` + 逐字节 ``b[i]``」
# 的重复实现 —— 每字节一次跨界,已删除。


def _status_code(s: String) raises -> Int:
    """Leading number of ``"200 OK"`` (WSGI) or ``"200"`` (ASGI).

    Parsed here rather than compiling a Python snippet per response just to
    split a string on a space.
    """
    var v = 0
    var seen = False
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        var ch = p.unsafe_load(i)
        if ch < 48 or ch > 57:
            break
        v = v * 10 + Int(ch - 48)
        seen = True
    if not seen:
        raise Error("gateway: status carries no leading status code")
    return v


def _py_response_to_nova(result: PythonObject) raises -> Response:
    """Turn ``(status, headers, body)`` into a native ``Response``.

    ``status`` may be ``"200 OK"`` (WSGI) or an int coerced to ``str``
    (ASGI); headers are ``[name, value]`` string pairs.
    """
    var status = result.__getitem__(PythonObject(0))
    var headers = result.__getitem__(PythonObject(1))
    var body = result.__getitem__(PythonObject(2))

    var code = _status_code(String(status))
    var resp = Response(status=code, body=_py_bytes_to_list(body))

    var n = Int(py=headers.__len__())
    for i in range(n):
        var row = headers.__getitem__(PythonObject(i))
        var k = String(row.__getitem__(PythonObject(0)))
        var v = String(row.__getitem__(PythonObject(1)))
        resp.headers.set(k, v)
    return resp^


# ── WSGI adapter ─────────────────────────────────────────────────────────


struct WSGIApp:
    """Adapter that runs a PEP 3333 WSGI callable inside a Nova handler.

    The wrapped ``app(environ, start_response)`` is invoked synchronously
    (WSGI is a blocking protocol) with a fully-populated ``environ`` —
    including ``wsgi.input`` as ``io.BytesIO`` over the request body and
    ``HTTP_*`` header keys.  WSGI ``start_response`` status/headers and the
    yielded body chunks are collected into a native ``Response``.
    """

    var _app: PythonObject
    var _run: PythonObject

    def __init__(out self, app: PythonObject) raises:
        """Wrap a Python WSGI application callable."""
        self._app = app
        var ns = Python.dict()
        var _exec = Python.import_module("builtins").exec
        var src = """def _nova_wsgi_run(app, r):
    import io, sys
    environ = {
        'REQUEST_METHOD': r['method'],
        'SCRIPT_NAME': '',
        'PATH_INFO': r['path'],
        'QUERY_STRING': r['query'],
        'SERVER_NAME': 'nova',
        'SERVER_PORT': '80',
        'SERVER_PROTOCOL': 'HTTP/1.1',
        'wsgi.version': (1, 0),
        'wsgi.url_scheme': 'http',
        'wsgi.input': io.BytesIO(r['body']),
        'wsgi.errors': sys.stderr,
        'wsgi.multithread': True,
        'wsgi.multiprocess': False,
        'wsgi.run_once': False,
        'wsgi.file_wrapper': None,
    }
    for k, v in r['headers']:
        lk = k.lower()
        if lk == 'content-type':
            environ['CONTENT_TYPE'] = v
        elif lk == 'content-length':
            environ['CONTENT_LENGTH'] = v
        else:
            environ['HTTP_' + k.upper().replace('-', '_')] = v
    out = {}
    def start_response(status, headers, exc_info=None):
        out['status'] = status
        out['headers'] = headers
    body = b''
    for part in app(environ, start_response):
        body += part
    return out.get('status', '200 OK'), out.get('headers', []), body
"""
        _ = _exec(PythonObject(src), ns)
        self._run = ns.__getitem__(PythonObject("_nova_wsgi_run"))

    def handle(self, req: NovaRequest) raises -> Response:
        """Run the WSGI app for *req* and return the native response."""
        var result = self._run(self._app, _req_to_python_dict(req))
        return _py_response_to_nova(result)


# ── ASGI adapter ─────────────────────────────────────────────────────────


struct ASGIApp:
    """Adapter that runs an ASGI 3.0 application inside a Nova handler.

    The wrapped ``app(scope, receive, send)`` coroutine is driven to
    completion with a dedicated ``asyncio`` event loop.  ``receive``
    yields a single ``http.request`` message with the full request body;
    ``send`` messages are collected and reassembled into the native
    response (``http.response.start`` + ``http.response.body``).
    """

    var _app: PythonObject
    var _run: PythonObject

    def __init__(out self, app: PythonObject) raises:
        """Wrap a Python ASGI application callable."""
        self._app = app
        var ns = Python.dict()
        var _exec = Python.import_module("builtins").exec
        var src = """def _nova_asgi_run(app, r):
    import asyncio
    scope = {
        'type': 'http',
        'asgi': {'version': '3.0', 'spec_version': '2.3'},
        'http_version': '1.1',
        'method': r['method'],
        'scheme': 'http',
        'path': r['path'],
        'raw_path': r['path'].encode('utf-8'),
        'query_string': r['query'].encode('utf-8'),
        'root_path': '',
        'headers': [(k.encode('latin-1'), v.encode('latin-1'))
                    for k, v in r['headers']],
        'client': ('127.0.0.1', 0),
        'server': ('nova', 80),
    }
    sent = []
    async def receive():
        return {'type': 'http.request', 'body': r['body'], 'more_body': False}
    async def send(msg):
        sent.append(msg)
    async def _main():
        await app(scope, receive, send)
    asyncio.run(_main())
    status = '200 OK'
    headers = []
    body = b''
    for msg in sent:
        if msg['type'] == 'http.response.start':
            status = str(msg.get('status', 200))
            headers = [(k.decode('latin-1'), v.decode('latin-1'))
                       for k, v in msg.get('headers', [])]
        elif msg['type'] == 'http.response.body':
            body += msg.get('body', b'')
    return status, headers, body
"""
        _ = _exec(PythonObject(src), ns)
        self._run = ns.__getitem__(PythonObject("_nova_asgi_run"))

    def handle(self, req: NovaRequest) raises -> Response:
        """Run the ASGI app for *req* and return the native response."""
        var result = self._run(self._app, _req_to_python_dict(req))
        return _py_response_to_nova(result)
