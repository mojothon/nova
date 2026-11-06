"""Parallel MCP tool-call fan-out — auth, transport and shape.

Why this file exists: ``_parallel_call_tools`` is the Python-threads
execution path behind ``parallel_tools=True``, and it had **zero test
coverage** — which is exactly where two real defects hid:

- the generated worker set no ``Authorization`` header, so an
  authenticated (``bearer_token=...``) MCP endpoint got 401 on every
  parallel call while the sequential path (``mcp/client.mojo``) sent
  ``Bearer`` correctly;
- the worker only ever built ``http.client.HTTPConnection``, so an
  ``https://`` endpoint could not work at all on this path.

The live-fire test below drives the real generated code against a local
HTTP server that captures request headers, and asserts the endpoint
encoding ``base_url|session_id|timeout_ms|bearer_token`` end to end.
The https fix is pinned at the code level (the generated source must
branch on the URL scheme); a live TLS round-trip needs a real
certificate and is deliberately out of scope here.

Run: pixi run mojo run -I src tests/test_agent_parallel.mojo
"""

from std.python import Python, PythonObject

from nova.agent.parallel import _parallel_call_tools, _parallel_call_tools_code


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _start_capture_server() raises -> Int:
    """Start a loopback HTTP server that records POST headers.

    The captured headers land on ``builtins._nova_parallel_captured``
    (a Python list of dicts); the port is the return value. The server
    answers every ``tools/call`` with a well-formed JSON-RPC result.
    """
    var code = String(
        "import http.server, threading, json\n"
        "\n"
        "def _start():\n"
        "    captured = []\n"
        "    class H(http.server.BaseHTTPRequestHandler):\n"
        "        def do_POST(self):\n"
        "            n = int(self.headers.get('Content-Length', 0))\n"
        "            _ = self.rfile.read(n)\n"
        "            captured.append(dict(self.headers))\n"
        "            resp = json.dumps({'jsonrpc': '2.0', 'id': 0,\n"
        "                'result': {'content': [{'type': 'text', 'text': 'hi'}]}}).encode()\n"
        "            self.send_response(200)\n"
        "            self.send_header('Content-Type', 'application/json')\n"
        "            self.send_header('Content-Length', str(len(resp)))\n"
        "            self.end_headers()\n"
        "            self.wfile.write(resp)\n"
        "        def log_message(self, *args):\n"
        "            pass\n"
        "    srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)\n"
        "    threading.Thread(target=srv.serve_forever, daemon=True).start()\n"
        "    return srv, captured\n"
    )
    var ns = Python.dict()
    _ = Python.import_module("builtins").exec(PythonObject(code), ns)
    var out = ns.__getitem__(PythonObject("_start"))()
    var srv = out.__getitem__(0)
    var captured = out.__getitem__(1)
    var builtins = Python.import_module("builtins")
    builtins._nova_parallel_captured = captured
    builtins._nova_parallel_srv = srv
    return Int(py=srv.server_address[1])


def _captured_header(i: Int, key: String) raises -> String:
    var builtins = Python.import_module("builtins")
    var captured = builtins._nova_parallel_captured
    var headers = captured.__getitem__(PythonObject(i))
    return String(headers.get(PythonObject(key), PythonObject("")))


def _one_request(
    port: Int, ep_suffix: String, count: Int = 1
) raises -> PythonObject:
    var reqs = Python.list()
    for i in range(count):
        var item = Python.list()
        _ = item.append(PythonObject(String(i)))
        _ = item.append(PythonObject("greet"))
        _ = item.append(PythonObject('{"name": "nova"}'))
        _ = item.append(
            PythonObject(
                "http://127.0.0.1:" + String(port) + "/" + ep_suffix
            )
        )
        _ = reqs.append(item)
    return _parallel_call_tools(reqs, "2024-11-05")


def test_parallel_call_sends_bearer_token() raises:
    var port = _start_capture_server()
    var results = _one_request(port, "|sid-1|10000|tok-123")
    var item = results.__getitem__(PythonObject(0))
    assert_true(Bool(py=item.__getitem__(1)), "call did not succeed")
    assert_true(
        _captured_header(0, "Authorization") == "Bearer tok-123",
        "parallel worker did not send the Bearer header",
    )
    assert_true(
        _captured_header(0, "MCP-Session-Id") == "sid-1",
        "session id lost on the parallel path",
    )


def test_parallel_call_without_bearer_omits_authorization() raises:
    var port = _start_capture_server()
    var results = _one_request(port, "|sid-2|10000|")
    var item = results.__getitem__(PythonObject(0))
    assert_true(Bool(py=item.__getitem__(1)), "call did not succeed")
    assert_true(
        _captured_header(0, "Authorization") == "",
        "empty bearer must not send an Authorization header",
    )


def test_parallel_call_batch_preserves_order() raises:
    var port = _start_capture_server()
    var results = _one_request(port, "|sid-3|10000|tok-abc", count=4)
    for i in range(4):
        var item = results.__getitem__(PythonObject(i))
        assert_true(
            String(item.__getitem__(0)) == String(i),
            "submission order not preserved at index " + String(i),
        )
        assert_true(Bool(py=item.__getitem__(1)), "call " + String(i) + " failed")
        assert_true(
            String(item.__getitem__(2)) == "hi",
            "tool text not parsed from the JSON-RPC result",
        )


def test_generated_code_branches_on_scheme() raises:
    # The https fix is pinned at the code level: a live TLS round-trip
    # needs a real certificate, but the branch itself is three lines
    # worth of contract.
    var code = _parallel_call_tools_code()
    assert_true(
        code.find("HTTPSConnection") >= 0,
        "generated code has no HTTPSConnection branch",
    )
    assert_true(
        code.find("p.scheme") >= 0,
        "generated code does not branch on the URL scheme",
    )
    assert_true(
        code.find("Authorization") >= 0,
        "generated code has no Authorization header",
    )


def main() raises:
    test_parallel_call_sends_bearer_token()
    test_parallel_call_without_bearer_omits_authorization()
    test_parallel_call_batch_preserves_order()
    test_generated_code_branches_on_scheme()
    print("test_agent_parallel: PASS")
