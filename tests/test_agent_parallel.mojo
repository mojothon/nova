"""Parallel MCP tool-call fan-out — auth, transport, shape and bounds.

Why this file exists: ``_parallel_call_tools`` is the Python-threads
execution path behind ``parallel_tools=True``, and it had **zero test
coverage** — which is exactly where two real defects hid:

- the generated worker set no ``Authorization`` header, so an
  authenticated (``bearer_token=...``) MCP endpoint got 401 on every
  parallel call while the sequential path (``mcp/client.mojo``) sent
  ``Bearer`` correctly;
- the worker only ever built ``http.client.HTTPConnection``, so an
  ``https://`` endpoint could not work at all on this path.

Two more came out of the same audit:

- the endpoint travelled as ``base_url|session_id|timeout_ms|bearer``
  and was re-split in the worker, so a **server-controlled** session id
  containing ``|`` shifted every field (or raised on unpack) — a parse
  failure that reads like a transport failure;
- ``ThreadPoolExecutor(max_workers=len(reqs))`` sized the pool by caller
  input: a 200-tool batch started 200 threads.

The live-fire tests below drive the real generated code against a local
HTTP server that captures request headers and tracks concurrency.  The
https fix is pinned at the code level (the generated source must branch
on the URL scheme); a live TLS round-trip needs a real certificate and is
deliberately out of scope here.

Run: pixi run mojo run -I src tests/test_agent_parallel.mojo
"""

from std.python import Python, PythonObject

from nova.agent.parallel import (
    PARALLEL_MAX_WORKERS,
    _parallel_call_tools,
    _parallel_call_tools_code,
)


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


def _endpoint_cfg(port: Int, sid: String, bearer: String) raises -> PythonObject:
    """Build the structured endpoint config a worker receives."""
    var cfg = Python.dict()
    _ = cfg.__setitem__(
        "base", value=PythonObject("http://127.0.0.1:" + String(port) + "/")
    )
    _ = cfg.__setitem__("sid", value=PythonObject(sid))
    _ = cfg.__setitem__("timeout_ms", value=PythonObject(10000))
    _ = cfg.__setitem__("bearer", value=PythonObject(bearer))
    return cfg


def _one_request(
    port: Int, sid: String, bearer: String, count: Int = 1
) raises -> PythonObject:
    var reqs = Python.list()
    for i in range(count):
        var item = Python.list()
        _ = item.append(PythonObject(String(i)))
        _ = item.append(PythonObject("greet"))
        _ = item.append(PythonObject('{"name": "nova"}'))
        _ = item.append(_endpoint_cfg(port, sid, bearer))
        _ = reqs.append(item)
    return _parallel_call_tools(reqs, "2024-11-05")


def test_parallel_call_sends_bearer_token() raises:
    var port = _start_capture_server()
    var results = _one_request(port, "sid-1", "tok-123")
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
    var results = _one_request(port, "sid-2", "")
    var item = results.__getitem__(PythonObject(0))
    assert_true(Bool(py=item.__getitem__(1)), "call did not succeed")
    assert_true(
        _captured_header(0, "Authorization") == "",
        "empty bearer must not send an Authorization header",
    )


def test_parallel_call_batch_preserves_order() raises:
    var port = _start_capture_server()
    var results = _one_request(port, "sid-3", "tok-abc", count=4)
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


def test_parallel_call_survives_pipe_in_session_id() raises:
    """A ``|`` in the session id must not corrupt the request.

    The endpoint used to travel as one delimited string and be re-split
    in the worker, so a session id carrying the delimiter shifted every
    field after it (or raised on unpack) and surfaced as a failed call —
    a data-integrity bug that looked like a flaky transport.  Fields are
    structured now.
    """
    var port = _start_capture_server()
    var results = _one_request(port, "sid|with|pipes", "tok-9")
    var item = results.__getitem__(PythonObject(0))
    assert_true(
        Bool(py=item.__getitem__(1)), "call with a piped session id failed"
    )
    assert_true(
        _captured_header(0, "MCP-Session-Id") == "sid|with|pipes",
        "session id mangled by delimiter splitting",
    )
    assert_true(
        _captured_header(0, "Authorization") == "Bearer tok-9",
        "bearer lost when the session id carries a pipe",
    )


def test_generated_code_caps_worker_pool() raises:
    """The pool is bounded by ``PARALLEL_MAX_WORKERS``, not by batch size.

    ``max_workers=len(reqs)`` sized the pool from caller input.  The pin
    is code-level by necessity: measured live, 64 client threads against
    a loopback server peak at ~8 in-flight requests and 32 workers peak at
    ~8 as well — GIL contention and connection setup dominate well below
    either bound, so a live measurement cannot tell the two apart.  The
    contract therefore lives in the generated source, like the scheme
    branch below.
    """
    var code = _parallel_call_tools_code()
    assert_true(
        code.find("min(len(reqs), " + String(PARALLEL_MAX_WORKERS) + ")") >= 0,
        "generated code does not cap the pool at PARALLEL_MAX_WORKERS",
    )
    assert_true(
        code.find("max_workers=len(reqs)") < 0,
        "generated code still sizes the pool from the batch length",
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
    assert_true(
        code.find("split('|')") < 0,
        "generated code still splits a delimited endpoint string",
    )


def _start_scripted_server() raises -> Int:
    """A loopback server whose response body the test scripts per call.

    The next response lands in ``builtins._nova_parallel_body`` (a plain
    string); an empty string means ``{}``.  This is how the worker's
    response-parsing branches get exercised without a real MCP server.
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
        "            body = __import__('builtins')._nova_parallel_body\n"
        "            resp = body.encode() if body else b'{}'\n"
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
    var builtins = Python.import_module("builtins")
    builtins._nova_parallel_captured = out.__getitem__(1)
    builtins._nova_parallel_srv = out.__getitem__(0)
    builtins._nova_parallel_body = PythonObject("")
    return Int(py=out.__getitem__(0).server_address[1])


def _set_script(body: String) raises:
    var builtins = Python.import_module("builtins")
    builtins._nova_parallel_body = PythonObject(body)


def _raw_request(port: Int, args_json: String) raises -> PythonObject:
    var item = Python.list()
    _ = item.append(PythonObject("0"))
    _ = item.append(PythonObject("greet"))
    _ = item.append(PythonObject(args_json))
    _ = item.append(_endpoint_cfg(port, "sid-x", ""))
    var reqs = Python.list()
    _ = reqs.append(item)
    return _parallel_call_tools(reqs, "2024-11-05")


def test_response_parsing_branches() raises:
    """SSE takes the *last* data line; error and isError both fail.

    A real MCP endpoint answers either plain JSON or an SSE stream —
    the worker must keep the *final* event (earlier ones are interim),
    surface JSON-RPC protocol errors as failures with the message, and
    treat tool-level ``isError`` results as failures with their text.
    And an empty ``arguments`` JSON is ``{}``, not a parse crash.
    """
    var port = _start_scripted_server()

    # 1. SSE: two data lines; the last one is the answer.
    _set_script(
        "data: " + '{\"jsonrpc\": \"2.0\", \"id\": 0, \"result\":'
        + " {\"content\": [{\"type\": \"text\", \"text\":"
        + " \"interim\"}]}}\n\n"
        + "data: " + '{\"jsonrpc\": \"2.0\", \"id\": 0, \"result\":'
        + " {\"content\": [{\"type\": \"text\", \"text\":"
        + " \"final\"}]}}\n\n"
    )
    var r = _raw_request(port, '{\"x\": 1}')
    assert_true(Bool(py=r.__getitem__(0).__getitem__(1)), "SSE call failed")
    assert_true(
        String(r.__getitem__(0).__getitem__(2)) == "final",
        "SSE must keep the last data line, got '"
        + String(r.__getitem__(0).__getitem__(2)) + "'",
    )

    # 2. A JSON-RPC protocol error fails with the message.
    _set_script(
        '{\"jsonrpc\": \"2.0\", \"id\": 0, \"error\": '
        + "{\"code\": -32601, \"message\": \"no such tool\"}}"
    )
    r = _raw_request(port, "{}")
    assert_true(
        not Bool(py=r.__getitem__(0).__getitem__(1)),
        "a JSON-RPC error must not look like success",
    )
    assert_true(
        String(r.__getitem__(0).__getitem__(2)).find("no such tool") >= 0,
        "the error message reaches the caller",
    )

    # 3. A tool-level isError fails with its content text.
    _set_script(
        '{\"jsonrpc\": \"2.0\", \"id\": 0, \"result\": '
        + "{\"content\": [{\"type\": \"text\", \"text\": \"boom\"}],"
        + " \"isError\": true}}"
    )
    r = _raw_request(port, "{}")
    assert_true(
        not Bool(py=r.__getitem__(0).__getitem__(1)),
        "an isError result must not look like success",
    )
    assert_true(
        String(r.__getitem__(0).__getitem__(2)) == "boom",
        "the tool error text reaches the caller",
    )

    # 4. Empty arguments JSON is {}, not a parse crash.
    _set_script(
        '{\"jsonrpc\": \"2.0\", \"id\": 0, \"result\": '
        + "{\"content\": [{\"type\": \"text\", \"text\": \"ok\"}]}}"
    )
    r = _raw_request(port, "")
    assert_true(
        Bool(py=r.__getitem__(0).__getitem__(1)),
        "an empty arguments string must be {}, not a crash",
    )


def main() raises:
    test_parallel_call_sends_bearer_token()
    test_parallel_call_without_bearer_omits_authorization()
    test_parallel_call_batch_preserves_order()
    test_parallel_call_survives_pipe_in_session_id()
    test_generated_code_caps_worker_pool()
    test_generated_code_branches_on_scheme()
    test_response_parsing_branches()
    print("test_agent_parallel: PASS")
