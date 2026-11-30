"""Unit tests for Nova MCP Client (src/nova/mcp/client.mojo).

Spawns ``tests/mcp_mock_server.py`` (a Python ``http.server`` based MCP
mock) on a random port, then drives ``McpClient`` against it end to end.

Validates:
- initialize handshake (server info + capabilities + session id capture)
- tools/list discovery
- tools/call invocation (text join, JSON argument passing)
- resources/list + resources/read
- ping
- keep-alive-pooled transport (``use_pool=True``)
- outbound retry policy reaching the RPC (``retry=`` — V2-21)
- raw ``request()`` for vendor methods
- SSE-framed response extraction
- JSON-RPC error responses and HTTP/connection failures
- lifecycle guards (not connected / closed)
"""

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject
from json.value import Value
from json.prelude import loads, dumps

from nova.http import RetryPolicy
from json.prelude import loads
from nova.mcp.wire import _parse_input_schema
from nova.mcp.client import (
    McpClient,
    _count_blob_blocks,
    _join_resource_text,
    _join_tool_text,
    _skipped_types,
)
from nova.mcp.sse import (
    _parse_notification,
    _pop_sse_frame,
    _split_base_url,
)
from nova.mcp.wire import (
    _extract_sse_data,
    _object_has,
    _parse_input_schema,
    _str_to_bytes,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(sys, PythonObject(key))
    return Int(py=has) == 1


def _start_mock_server() raises:
    """Spawn mcp_mock_server.py and record its port in sys."""
    if _has_sys("_nova_test_mcp_port"):
        return
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/mcp_mock_server.py"))
    args.append(PythonObject("0"))
    # stderr 必须重定向:否则 mock server 继承调用方 stdout 管道,
    # 测试结束后进程存活会令管道写端不关闭,run_tests.sh 的 tee 等 EOF 挂起。
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys("_nova_test_mcp_port", PythonObject(port))
    _set_sys("_nova_test_mcp_proc", proc)


def _stop_mock_server() raises:
    var keys = List[String]()
    keys.append("_nova_test_mcp_proc")
    keys.append("_nova_test_mcp_flaky_port_proc")
    keys.append("_nova_test_mcp_flaky_pooled_port_proc")
    for i in range(len(keys)):
        var key = keys[i]
        if _has_sys(key):
            var proc = _get_sys(key)
            Python.evaluate(
                "lambda p: (p.terminate(), p.wait(timeout=5))"
            )(proc)


def _mock_port() raises -> Int:
    var port = _get_sys("_nova_test_mcp_port")
    return Int(py=Python.int(port))


def _new_client() raises -> McpClient:
    var url = "http://127.0.0.1:" + String(_mock_port()) + "/mcp"
    return McpClient(url)


def _start_flaky_mock(key: String) raises -> String:
    """Spawn a mock that answers its first two POSTs with 503 (--flaky 2).

    One process per case: the owed 503s are spent by whoever asks first,
    so two cases cannot share a server.
    """
    if _has_sys(key):
        return "http://127.0.0.1:" + String(_get_sys(key)) + "/mcp"
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/mcp_mock_server.py"))
    args.append(PythonObject("0"))
    args.append(PythonObject("--flaky"))
    args.append(PythonObject("2"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var port = String(proc.stdout.readline()).strip()
    _set_sys(key, PythonObject(port))
    _set_sys(key + "_proc", proc)
    return "http://127.0.0.1:" + port + "/mcp"


def _retrying_policy() raises -> RetryPolicy:
    """Three attempts, no real sleeping — tests should not wait.

    ``retry_non_idempotent`` is on because an MCP RPC **is** a POST: the
    policy leaves those alone by default (`tools/call` can have side
    effects), so a caller that wants them retried has to say so.  The
    client keeps that default — this test opts in on purpose.
    """
    var p = RetryPolicy(3)
    p.jitter = False
    p.retry_non_idempotent = True
    return p^


def _has_key(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


# ══════════════════════════════════════════════════════════════════════════════
# Tests
# ══════════════════════════════════════════════════════════════════════════════


def test_connect_handshake() raises:
    """Initialize returns server info + capabilities; session id captured."""
    var client = _new_client()
    client.connect()
    assert_true(client.connected, "connected flag")
    assert_true(client.server_name == "MockServer", "server name")
    assert_true(client.server_version == "2.0", "server version")
    assert_true(client.has_tools, "tools capability")
    assert_true(client.has_resources, "resources capability")
    assert_true(client.has_prompts, "prompts capability")
    assert_true(client.session_id == "sess-123", "session id captured")


def test_list_tools() raises:
    """Tools/list returns the two advertised tools; schemas parsed."""
    var client = _new_client()
    client.connect()
    var tools = client.list_tools()
    assert_true(len(tools) == 2, "two tools")
    assert_true(tools[0].name == "greet", "first tool name")
    assert_true(tools[0].description == "Greet a user", "first tool description")
    assert_true(tools[1].name == "add", "second tool name")
    # inputSchema best-effort parse: greet's `name` property surfaces as
    # a flat, optional string property.
    assert_true(len(tools[0].input_schema.properties) == 1, "greet input props")
    assert_true(
        not tools[0].input_schema.properties["name"].required, "name is optional"
    )
    assert_true(
        tools[0].input_schema.properties["name"].type_name == "string",
        "name type is string",
    )
    # outputSchema preserved verbatim for add; greet declares none.
    assert_true(not tools[1].output_schema.is_empty(), "add carries an output schema")
    var osv = tools[1].output_schema.to_value()
    assert_true(_has_key(osv, "type"), "output schema has a type")
    assert_true(osv["type"].string_value() == "integer", "output schema type")
    assert_true(tools[0].output_schema.is_empty(), "greet has no output schema")


def _tools_list_rpcs(mut client: McpClient) raises -> Int:
    """How many ``tools/list`` RPCs the mock has served so far."""
    var stats = client.request("test/stats", "{}")
    return Int(stats["toolsListRequests"].int_value())


def test_list_tools_is_cached() raises:
    """Repeated discovery in one session issues exactly ONE tools/list RPC.

    ``engine_tools.mojo`` calls ``list_tools()`` once per client per
    fan-out batch; uncached that is a live discovery round-trip before
    every batch — N clients x every batch — for a list that changes
    roughly never.  The mock counts the RPC, so this is not a proxy for
    the behaviour.
    """
    var client = _new_client()
    client.connect()
    var before = _tools_list_rpcs(client)
    var first = client.list_tools()
    var second = client.list_tools()
    var after = _tools_list_rpcs(client)
    assert_true(
        after - before == 1,
        "tools/list issued " + String(after - before) + " times, expected 1",
    )
    assert_true(len(first) == len(second), "cache changed the tool count")
    assert_true(len(first) == 2, "cache lost tools")
    client.close()


def test_refresh_tools_bypasses_cache() raises:
    """``refresh_tools`` is the explicit invalidation entry point.

    Without one, a server that adds a tool mid-session stays invisible
    until reconnect — the cache would be a correctness bug, not an
    optimisation.
    """
    var client = _new_client()
    client.connect()
    _ = client.list_tools()
    var before = _tools_list_rpcs(client)
    _ = client.refresh_tools()
    var after = _tools_list_rpcs(client)
    assert_true(after - before == 1, "refresh_tools did not re-issue tools/list")
    client.close()


def test_connect_drops_the_tools_cache() raises:
    """A new session must not serve the previous session's tool list."""
    var client = _new_client()
    client.connect()
    _ = client.list_tools()
    client.close()
    client.connect()
    var before = _tools_list_rpcs(client)
    var tools = client.list_tools()
    var after = _tools_list_rpcs(client)
    assert_true(len(tools) == 2, "tools lost after reconnect")
    assert_true(after - before == 1, "reconnect served a stale cached tool list")
    client.close()


def test_call_tool_greet() raises:
    """Tools/call with text content joins to one string."""
    var client = _new_client()
    client.connect()
    var out = client.call_tool("greet", '{"name":"Nova"}')
    assert_true(out == "Hello, Nova!", "greet result")


def test_call_tool_add() raises:
    """Tools/call passes JSON arguments through correctly."""
    var client = _new_client()
    client.connect()
    var out = client.call_tool("add", '{"a":3,"b":4}')
    assert_true(out == "7", "add result")


def test_call_tool_with_pool() raises:
    """Use_pool=True reuses ONE keep-alive connection across all RPCs."""
    var url = "http://127.0.0.1:" + String(_mock_port()) + "/mcp"

    # Zero the server's per-connection gauge so the pooled flow below is
    # measured in isolation from the earlier one-shot tests. The probe is a
    # normal one-shot client; its own requests are wiped by the reset it
    # performs.
    var probe = McpClient(url)
    probe.connect()
    _ = probe.request("test/reset_stats", "{}")
    probe.close()

    var client = McpClient(url, use_pool=True)
    client.connect()
    assert_true(client.connected, "pooled client connects")
    assert_true(client.session_id == "sess-123", "session id captured")
    var tools = client.list_tools()
    assert_true(len(tools) == 2, "pooled tools/list")
    var out = client.call_tool("add", '{"a":10,"b":32}')
    assert_true(out == "42", "pooled call_tool result")
    assert_true(client.ping(), "pooled ping ok")

    # The pooled flow made 5 RPCs (initialize + initialized notification +
    # tools/list + tools/call + ping); the stats probe rides the same pooled
    # connection, so maxPerConn must be >= 5 — proof the keep-alive connection
    # was reused instead of dialing a fresh socket per RPC. If use_pool ever
    # silently degrades back to one-shot, this fails.
    var stats = client.request("test/stats", "{}")
    var max_per_conn = stats["maxPerConn"].int_value()
    assert_true(
        max_per_conn >= 5,
        "pooled client reused one connection across RPCs"
        + " (maxPerConn=" + String(max_per_conn) + ")",
    )


def test_mcp_retries_under_the_shared_policy() raises:
    """An MCP RPC is an outbound call like any other: it gets retried."""
    var url = _start_flaky_mock("_nova_test_mcp_flaky_port")
    var client = McpClient(url, retry=_retrying_policy())
    client.connect()
    assert_true(
        client.connected, "initialize came through despite two 503s"
    )
    var stats = client.request("test/stats", "{}")
    var served = stats["totalRequests"].int_value()
    assert_true(
        served >= 3,
        "the handshake was retried, not given up on"
        + " (totalRequests=" + String(served) + ")",
    )
    client.close()


def test_mcp_pooled_retries_under_the_shared_policy() raises:
    """The keep-alive path carries the policy too — reuse is not opt-out."""
    var url = _start_flaky_mock("_nova_test_mcp_flaky_pooled_port")
    var client = McpClient(url, use_pool=True, retry=_retrying_policy())
    client.connect()
    assert_true(
        client.connected, "pooled initialize came through the same two 503s"
    )
    client.close()


def test_ping() raises:
    """Ping returns True."""
    var client = _new_client()
    client.connect()
    assert_true(client.ping(), "ping ok")


def test_list_resources() raises:
    """Resources/list returns the advertised resource."""
    var client = _new_client()
    client.connect()
    var resources = client.list_resources()
    assert_true(len(resources) == 1, "one resource")
    assert_true(resources[0].uri == "file:///readme", "resource uri")
    assert_true(resources[0].name == "README", "resource name")


def test_read_resource() raises:
    """Resources/read returns the resource body."""
    var client = _new_client()
    client.connect()
    var body = client.read_resource("file:///readme")
    assert_true(body == "resource body", "resource body")


def test_list_prompts() raises:
    """Prompts/list returns the advertised prompt with its arguments."""
    var client = _new_client()
    client.connect()
    var prompts = client.list_prompts()
    assert_true(len(prompts) == 1, "one prompt")
    assert_true(prompts[0].name == "summarize", "prompt name")
    assert_true(prompts[0].description == "Summarize text", "prompt description")
    assert_true(len(prompts[0].arguments) == 1, "one prompt argument")
    assert_true(prompts[0].arguments[0].name == "text", "argument name")
    assert_true(
        prompts[0].arguments[0].description == "The text to summarize",
        "argument description",
    )


def test_get_prompt() raises:
    """Prompts/get renders the messages JSON with substituted arguments."""
    var client = _new_client()
    client.connect()
    var messages = client.get_prompt("summarize", '{"text":"meeting notes"}')
    assert_true(messages.find("Summarize: meeting notes") >= 0, "message content")
    assert_true(messages.find("user") >= 0, "message role")


def test_request_unknown_method() raises:
    """A JSON-RPC error response surfaces as a Mojo Error."""
    var client = _new_client()
    client.connect()
    var raised = False
    try:
        var r = client.request("nonexistent", "{}")
    except e:
        raised = True
        assert_true(
            String(e).find("MCP JSON-RPC error") >= 0,
            "the error prefix names the JSON-RPC layer: " + String(e),
        )
        assert_true(
            String(e).find("Method not found") >= 0,
            "error message: " + String(e),
        )
    assert_true(raised, "should raise on JSON-RPC error")


def test_request_sse_response() raises:
    """SSE-framed responses are parsed transparently."""
    var client = _new_client()
    client.connect()
    var r = client.request("test/sse", "{}")
    assert_true(r["sse"].bool_value(), "sse flag parsed")


def test_not_connected_guard() raises:
    """Operations before connect() raise a clear error."""
    var client = McpClient("http://127.0.0.1:1/mcp")
    var raised = False
    try:
        var out = client.call_tool("greet", "{}")
    except e:
        raised = True
        assert_true(
            String(e).find("not connected") >= 0,
            "guard message: " + String(e),
        )
    assert_true(raised, "should raise when not connected")


def test_connection_failure() raises:
    """Connecting to a dead endpoint raises."""
    var client = McpClient("http://127.0.0.1:1/mcp", timeout_ms=2_000)
    var raised = False
    try:
        client.connect()
    except:
        raised = True
    assert_true(raised, "should raise on connection failure")


def test_close_resets_state() raises:
    """Close() clears state and re-connect works."""
    var client = _new_client()
    client.connect()
    client.close()
    assert_true(not client.connected, "disconnected after close")
    assert_true(client.server_name == "", "server name cleared")
    assert_true(client.session_id == "", "session id cleared")

    client.connect()
    assert_true(client.connected, "reconnect works")
    assert_true(client.server_name == "MockServer", "re-handshake")


# ══════════════════════════════════════════════════════════════════════════════
# Runner
# ══════════════════════════════════════════════════════════════════════════════


def test_sse_frame_split_lf_and_crlf() raises:
    """Frame extraction accepts both LF and CRLF blank lines.

    The MCP client used to split only on ``\\n\\n``: a server (or proxy)
    emitting legal CRLF frames was never split — the buffer grew without
    bound and no notification ever parsed. Same normalization rule as
    ``llm/streaming.mojo`` ("OpenAI sends LF, Anthropic CRLF").
    """
    var b = "data: a\n\ndata: b\n\n"
    var r = _pop_sse_frame(b^)
    assert_true(r[2] == True, "LF frame not found")
    assert_true(r[0] == "data: a", "LF frame content: " + r[0])
    var rest1 = r[1]
    var r2 = _pop_sse_frame(rest1^)
    assert_true(r2[2] == True and r2[0] == "data: b", "second LF frame")
    var rest2 = r2[1]
    var r3 = _pop_sse_frame(rest2^)
    assert_true(r3[2] == False, "exhausted buffer must report no frame")

    var c = "data: a\r\n\r\ndata: b\r\n\r\n"
    var rc = _pop_sse_frame(c^)
    assert_true(rc[2] == True, "CRLF frame not found")
    assert_true(
        rc[0].find("\r") == -1,
        "CRLF frame still carries bare CR: " + rc[0],
    )
    assert_true(rc[0] == "data: a", "CRLF frame content: " + rc[0])
    var restc = rc[1]
    var rc2 = _pop_sse_frame(restc^)
    assert_true(rc2[2] == True and rc2[0] == "data: b", "second CRLF frame")

    var m = "data: a\n\ndata: b\r\n\r\n"
    var rm = _pop_sse_frame(m^)
    assert_true(rm[2] == True and rm[0] == "data: a", "mixed: LF first")
    var restm = rm[1]
    var rm2 = _pop_sse_frame(restm^)
    assert_true(
        rm2[2] == True and rm2[0] == "data: b", "mixed: CRLF second"
    )

    var part = "data: a\r\n"
    var rp = _pop_sse_frame(part^)
    assert_true(rp[2] == False, "incomplete frame must not be popped")


def test_sse_frame_helpers() raises:
    """_split_base_url and _parse_notification — the two untested halves.

    The frame *splitter* was covered; the URL split and the frame parse
    were only ever reached through a live socket that always spoke one
    shape, so the defaults (port 80, path "/"), the cleartext-only
    guard, the leading-space strip and the int-id request detection had
    no witness.
    """
    # 1. URL split — explicit, then the two defaults, then the guard.
    var a = _split_base_url("http://127.0.0.1:8765/v1/sse")
    assert_true(a[0] == "127.0.0.1", "host split: " + a[0])
    assert_true(a[1] == UInt16(8765), "port split")
    assert_true(a[2] == "/v1/sse", "path split: " + a[2])

    var b = _split_base_url("http://collector")
    assert_true(b[0] == "collector", "no-port host: " + b[0])
    assert_true(b[1] == UInt16(80), "default port must be 80")
    assert_true(b[2] == "/", "default path must be /: '" + b[2] + "'")

    var c = _split_base_url("http://collector:9000")
    assert_true(
        c[0] == "collector" and c[1] == UInt16(9000) and c[2] == "/",
        "host:port without a path",
    )

    var guarded = False
    try:
        _ = _split_base_url("https://collector/v1/sse")
    except:
        guarded = True
    assert_true(guarded, "https:// must be refused (cleartext transport only)")

    # 2. notification parse — method/params, the int-id request, the
    #    heartbeat default.  Data lines are CONCATENATED (no separator),
    #    so a payload split at a token boundary still parses.
    var n = _parse_notification(
        'data: {"method":"notifications/x","params":{"a":1}}'
    )
    assert_true(n.method == "notifications/x", "method parsed: " + n.method)
    assert_true(n.params == '{"a":1}', "params re-serialised: " + n.params)
    assert_true(n.is_request == False, "a notification is not a request")
    assert_true(n.request_id == -1, "a notification has no request id")

    var r = _parse_notification('data: {"id":7,"method":"sampling/createMessage"}')
    assert_true(r.is_request, "an id turns the frame into a request")
    assert_true(r.request_id == 7, "request id parsed")
    assert_true(r.params == "{}", "params default to {}")

    var split = _parse_notification(
        'data: {"method":' + chr(10) + 'data: "split"}'
    )
    assert_true(
        split.method == "split",
        "data lines must accumulate across a frame: '" + split.method + "'",
    )

    var hb = _parse_notification(": keep-alive")
    assert_true(
        hb.method == "" and hb.request_id == -1,
        "a comment/heartbeat frame carries no method and no id",
    )


def test_tool_text_skips_non_text_blocks() raises:
    """``call_tool_text`` joins text blocks and skips the rest, in order.

    Images / embedded resources cannot ride the string return; the
    contract is "text blocks newline-joined". What must not happen is a
    block vanishing without a trace — the join helper reports skipped
    types on stderr (behaviour pinned here by the join result, the
    stderr line is the observable trace).
    """
    var mixed = loads(
        "[{\"type\":\"text\",\"text\":\"a\"},"
        "{\"type\":\"image\",\"data\":\"x\"},"
        "{\"type\":\"text\",\"text\":\"b\"}]"
    )
    var joined = _join_tool_text(mixed.array_items(), "t")
    assert_true(joined == "a\nb", "text blocks must join in order: " + joined)
    var no_type = loads("[{\"text\":\"loose\"}]")
    assert_true(
        _join_tool_text(no_type.array_items(), "t") == "",
        "a block without a type is not text",
    )
    var only_text = loads("[{\"type\":\"text\",\"text\":\"only\"}]")
    assert_true(
        _join_tool_text(only_text.array_items(), "t") == "only",
        "single text block",
    )
    var empty = loads("[]")
    assert_true(
        _join_tool_text(empty.array_items(), "t") == "", "no blocks, no text"
    )
    # The dropped blocks must be nameable — a silent skip is the failure
    # mode this pins.
    var kinds = _skipped_types(mixed.array_items())
    assert_true(len(kinds) == 1, "one non-text block must be recorded")
    assert_true(kinds[0] == "image", "dropped block type: " + kinds[0])
    var untyped = loads("[{\"text\":\"x\"}]")
    var kinds2 = _skipped_types(untyped.array_items())
    assert_true(
        len(kinds2) == 1 and kinds2[0] == "?",
        "untyped block must be recorded as '?'",
    )


def test_mcp_default_timeout_is_one_constant() raises:
    """The 10 s RPC timeout lives in one place (``MCP_DEFAULT_TIMEOUT_MS``).

    It used to be a bare ``10_000`` in the client and ``10000`` in the two
    resource provider entry points — drift between copies is invisible
    until a slow server times out on one path only.
    """
    from nova.mcp.types import MCP_DEFAULT_TIMEOUT_MS

    assert_true(
        MCP_DEFAULT_TIMEOUT_MS == 10_000,
        "default timeout value drifted: " + String(MCP_DEFAULT_TIMEOUT_MS),
    )
    var c = McpClient("http://127.0.0.1:9/mcp")
    assert_true(
        c.timeout_ms == MCP_DEFAULT_TIMEOUT_MS,
        "client default timeout must come from the constant",
    )


def test_resource_text_marks_binary_blocks() raises:
    """Binary blocks keep their slot and are countable, not silently blank.

    ``read_resource`` returns text; a ``blob`` block used to render as an
    empty line — indistinguishable from a resource whose text is empty.
    """
    var contents = loads(
        "[{\"text\":\"a\"},{\"blob\":\"YmFzZTY0\"},{\"text\":\"c\"}]"
    )
    var body = _join_resource_text(contents.array_items(), "mem://x")
    assert_true(body == "a\n\nc", "block positions preserved: " + body)
    assert_true(
        _count_blob_blocks(contents.array_items()) == 1,
        "the blob block must be counted",
    )
    var all_text = loads("[{\"text\":\"x\"}]")
    assert_true(
        _count_blob_blocks(all_text.array_items()) == 0,
        "text-only contents have no dropped blocks",
    )


def test_wire_helpers_sse_object_and_schema() raises:
    """The pure wire helpers, pinned without a server.

    ``_extract_sse_data`` must return the LAST data line (SSE lets
    servers re-send within one event), strip exactly one leading
    space, and pass pure JSON through untouched.  ``_parse_input_schema``
    degrades, never lies: required marks which properties must be
    sent, and junk degrades to an empty schema.
    """
    # _str_to_bytes: byte-exact UTF-8, empty in -> empty out.
    assert_true(len(_str_to_bytes("")) == 0, "an empty string makes no bytes")
    var hello = _str_to_bytes("h\u00e9llo")
    assert_true(
        len(hello) == 6 and hello[1] == UInt8(0xC3) and hello[2] == UInt8(0xA9),
        "the bytes are the UTF-8 spelling",
    )

    # _extract_sse_data.
    assert_true(
        _extract_sse_data('{"jsonrpc": "2.0"}') == '{"jsonrpc": "2.0"}',
        "pure JSON passes through unchanged",
    )
    assert_true(_extract_sse_data("data:x") == "x", "no space is not stripped")
    assert_true(_extract_sse_data("data: x") == "x", "one space is stripped")
    assert_true(
        _extract_sse_data("event: tools\ndata: first\ndata: second") == "second",
        "the last data line wins",
    )
    assert_true(
        _extract_sse_data("event: ping\n:data 1\ndata: real") == "real",
        "comment lines are not data",
    )

    # _object_has.
    assert_true(_object_has(loads('{"k": 1}'), "k"), "a present key is found")
    assert_true(not _object_has(loads('{"k": 1}'), "j"), "a missing key is not")
    assert_true(not _object_has(loads("[1]"), "k"), "an array is not an object")
    assert_true(not _object_has(loads("7"), "k"), "a scalar is not an object")

    # _parse_input_schema: full doc, then junk.
    var schema = _parse_input_schema(loads(
        '{"type": "object", "required": ["q"],'
        ' "properties": {"q": {"type": "string", "description": "the query"},'
        ' "n": {"type": "number"}}}'
    ))
    assert_true(len(schema.properties) == 2, "both properties land")
    assert_true(
        schema.properties["q"].required and not schema.properties["n"].required,
        "required marks exactly the listed members",
    )
    assert_true(
        schema.properties["q"].type_name == "string"
        and schema.properties["n"].type_name == "number",
        "the declared types come through",
    )
    assert_true(
        schema.properties["q"].description == "the query",
        "descriptions ride along",
    )

    var junk = _parse_input_schema(loads('["not an object"]'))
    assert_true(len(junk.properties) == 0, "a non-object schema degrades to empty")
    var no_props = _parse_input_schema(loads('{"required": ["q"]}'))
    assert_true(
        len(no_props.properties) == 0,
        "required without properties yields no properties",
    )


def test_parse_input_schema_defaults() raises:
    """A property without a \"type\" key parses as \"string\"."""
    var doc = loads(
        '{"type": "object", "properties": {"q": {}, "n": {"type": "integer"}},'
        ' "required": ["q"]}'
    )
    var schema = _parse_input_schema(doc)
    assert_true(schema.properties["q"].type_name == "string",
        "the type-less property defaults to string",
    )
    assert_true(schema.properties["n"].type_name == "integer",
        "the typed property keeps its declared type",
    )
    assert_true(schema.properties["q"].required,
        "the required list flows into the property",
    )


def test_split_base_url_https_rejects() raises:
    """HTTPS endpoints are refused with the cleartext rule."""
    var raised = ""
    try:
        _ = _split_base_url("https://example.com/mcp")
    except err_https:
        raised = String(err_https)
    assert_true(
        raised.find("requires cleartext http:// URLs") != -1,
        "the https refusal names the cleartext rule: " + raised,
    )


def main() raises:
    test_split_base_url_https_rejects()
    test_parse_input_schema_defaults()


    _start_mock_server()
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_connect_handshake")
    tests.append("test_list_tools")
    tests.append("test_list_tools_is_cached")
    tests.append("test_refresh_tools_bypasses_cache")
    tests.append("test_connect_drops_the_tools_cache")
    tests.append("test_call_tool_greet")
    tests.append("test_call_tool_add")
    tests.append("test_call_tool_with_pool")
    tests.append("test_ping")
    tests.append("test_list_resources")
    tests.append("test_read_resource")
    tests.append("test_list_prompts")
    tests.append("test_get_prompt")
    tests.append("test_request_unknown_method")
    tests.append("test_request_sse_response")
    tests.append("test_sse_frame_helpers")
    tests.append("test_not_connected_guard")
    tests.append("test_connection_failure")
    tests.append("test_close_resets_state")
    tests.append("test_mcp_retries_under_the_shared_policy")
    tests.append("test_mcp_pooled_retries_under_the_shared_policy")
    tests.append("test_sse_frame_split_lf_and_crlf")
    tests.append("test_tool_text_skips_non_text_blocks")
    tests.append("test_mcp_default_timeout_is_one_constant")
    tests.append("test_resource_text_marks_binary_blocks")
    tests.append("test_wire_helpers_sse_object_and_schema")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_connect_handshake":
                test_connect_handshake()
            elif name == "test_list_tools":
                test_list_tools()
            elif name == "test_list_tools_is_cached":
                test_list_tools_is_cached()
            elif name == "test_refresh_tools_bypasses_cache":
                test_refresh_tools_bypasses_cache()
            elif name == "test_connect_drops_the_tools_cache":
                test_connect_drops_the_tools_cache()
            elif name == "test_call_tool_greet":
                test_call_tool_greet()
            elif name == "test_call_tool_add":
                test_call_tool_add()
            elif name == "test_call_tool_with_pool":
                test_call_tool_with_pool()
            elif name == "test_ping":
                test_ping()
            elif name == "test_list_resources":
                test_list_resources()
            elif name == "test_read_resource":
                test_read_resource()
            elif name == "test_list_prompts":
                test_list_prompts()
            elif name == "test_get_prompt":
                test_get_prompt()
            elif name == "test_request_unknown_method":
                test_request_unknown_method()
            elif name == "test_request_sse_response":
                test_request_sse_response()
            elif name == "test_sse_frame_helpers":
                test_sse_frame_helpers()
            elif name == "test_not_connected_guard":
                test_not_connected_guard()
            elif name == "test_connection_failure":
                test_connection_failure()
            elif name == "test_close_resets_state":
                test_close_resets_state()
            elif name == "test_mcp_retries_under_the_shared_policy":
                test_mcp_retries_under_the_shared_policy()
            elif name == "test_mcp_pooled_retries_under_the_shared_policy":
                test_mcp_pooled_retries_under_the_shared_policy()
            elif name == "test_sse_frame_split_lf_and_crlf":
                test_sse_frame_split_lf_and_crlf()
            elif name == "test_tool_text_skips_non_text_blocks":
                test_tool_text_skips_non_text_blocks()
            elif name == "test_mcp_default_timeout_is_one_constant":
                test_mcp_default_timeout_is_one_constant()
            elif name == "test_resource_text_marks_binary_blocks":
                test_resource_text_marks_binary_blocks()
            elif name == "test_wire_helpers_sse_object_and_schema":
                test_wire_helpers_sse_object_and_schema()
            else:
                raise Error("test listed but never dispatched: " + name)
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    _stop_mock_server()

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
