"""P1 ⑦⑧ — Agent-as-MCP-tool / Agent-as-A2A-tool / MCP OAuth PKCE / MCP rate limit.

Covers:
- register_agent_tool wraps a Mojo Agent as an MCP tool; ``tools/call``
  runs the agent in-process and returns its final answer as text.
- register_as_a2a_skill wraps a Mojo Agent as an A2A skill;
  ``execute_skill`` runs the agent and returns the answer.
- mount_oauth: RFC 7591 dynamic client registration → PKCE authorize →
  token exchange → ``mcp_handler`` rejects a missing bearer (401) and
  accepts a valid one.
- mcp_set_rate_limit: token bucket admits one request then answers 429,
  and mcp_rate_limit_reset restores normal dispatch.
"""

from std.collections import List, Dict, Optional
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject

from nova.http import HeaderMap

from nova.app import Nova
from nova.http.responses import Response
from nova.testing.client import TestClient, body_text, body_json

from nova.mcp.types import (
    McpServerInfo,
    McpServerCapabilities,
    McpTool,
)
from nova.mcp.server import (
    McpServer,
    mcp_init_server,
    mcp_handler,
    mcp_set_rate_limit,
    mcp_rate_limit_reset,
)
from nova.mcp.oauth import (
    mount_oauth,
    pkce_pair,
    pkce_challenge,
    mcp_set_oauth_required,
    mcp_oauth_required,
    mcp_oauth_check_auth,
    mcp_set_oauth_authorizer,
)

from nova.agent.agent import Agent
from nova.agent.tool import (
    _agent_conf,
    _get_bool,
    _build_agent,
    register_agent_tool,
    register_as_a2a_skill,
    run_agent_tool,
)
from nova.a2a.client import A2AClient
from nova.a2a.types import A2AAgent
from nova.mcp.client import McpClient


def _assert_true(condition: Bool, msg: String) raises:
    if not condition:
        raise Error("assertion failed: " + msg)


def _str_to_bytes(s: String) raises -> List[UInt8]:
    var n = s.byte_length()
    var body_bytes = List[UInt8]()
    if n == 0:
        return body_bytes^
    body_bytes.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=body_bytes.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return body_bytes^


def _set_sys(key: String, value: PythonObject) raises:
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: s.__setattr__(k, v)")(
        sys, PythonObject(key), value
    )


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: s.__getattribute__(k)")(
        sys, PythonObject(key)
    )


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(
        sys, PythonObject(key)
    )
    return Int(py=has) == 1


def _start_llm(mode: String) raises -> String:
    """Spawn openai_mock_server.py in *mode*; return its base URL (cached)."""
    var key = "_nova_at_llm_" + mode
    if _has_sys(key):
        var port = _get_sys(key)
        return "http://127.0.0.1:" + String(port) + "/v1"
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/openai_mock_server.py"))
    args.append(PythonObject("0"))
    args.append(PythonObject(mode))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var line = proc.stdout.readline()
    var port = String(line).strip()
    _set_sys(key, PythonObject(port))
    _set_sys(key + "_proc", proc)
    return "http://127.0.0.1:" + port + "/v1"


def _stop_mock_servers() raises:
    """Terminate every spawned mock LLM server.

    Belt and braces: the mock already redirects stderr to DEVNULL and runs
    mock_watchdog, so it dies with this process even on a crash.  Terminating
    it here keeps the window (and the port) as short as possible.
    """
    var sys = Python.import_module("sys")
    for mode in ["direct", "tools"]:
        var key = "_nova_at_llm_" + mode + "_proc"
        var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(
            sys, PythonObject(key)
        )
        if Int(py=has) == 0:
            continue
        var proc = Python.evaluate("lambda s, k: s.__getattribute__(k)")(
            sys, PythonObject(key)
        )
        _ = Python.evaluate("lambda p: p.terminate()")(proc)


def _json_headers() raises -> HeaderMap:
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    return headers^


# ═══════════════════════════════════════════════════════════════════════
# ⑦-1 Agent-as-MCP-tool
# ═══════════════════════════════════════════════════════════════════════


def test_agent_as_mcp_tool() raises:
    """Wrapping an agent as an MCP tool: tools/list + tools/call run it."""
    var llm_url = _start_llm("direct")
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("ToolAgents", "1.0"), caps)
    var agent = Agent(llm_url=llm_url, model="mock-gpt")
    var tool = register_agent_tool(
        server, agent, "research", "Run a research agent"
    )
    _assert_true(tool.name == "research", "registered tool name")
    _assert_true(tool.description == "Run a research agent", "tool description")
    mcp_init_server(server^)

    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)

    # tools/list includes the agent tool
    var list_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
    )
    var resp = client.post("/mcp", body=list_body^, headers=_json_headers())
    _assert_true(resp.status == 200, "tools/list 200")
    var raw = body_text(resp)
    _assert_true("research" in raw, "tools/list exposes the agent tool")

    # tools/call runs the agent against the mock LLM
    var call_body = _str_to_bytes(
        '{"jsonrpc":"2.0","id":2,"method":"tools/call",'
        '"params":{"name":"research","arguments":{"message":"hello"}}}'
    )
    var resp2 = client.post("/mcp", body=call_body^, headers=_json_headers())
    _assert_true(resp2.status == 200, "tools/call 200")
    var parsed = body_json(resp2)
    var content = parsed["result"]["content"]
    _assert_true(content.is_array(), "content array")
    var block = content[Int(0)]
    _assert_true(block["type"].string_value() == "text", "text block")
    _assert_true(
        block["text"].string_value() == "Hello, Nova agent!",
        "agent answer from mock LLM",
    )
    print("[OK] test_agent_as_mcp_tool passed")


# ═══════════════════════════════════════════════════════════════════════
# ⑦-2 Agent-as-A2A-tool
# ═══════════════════════════════════════════════════════════════════════


def test_agent_as_a2a_skill() raises:
    """Wrapping an agent as an A2A skill: execute_skill runs it."""
    var llm_url = _start_llm("direct")
    var a2a = A2AAgent(name="nova", url="http://localhost/a2a")
    var agent = Agent(llm_url=llm_url, model="mock-gpt")
    register_as_a2a_skill(
        a2a, agent, "research", "Research", "Run a research agent"
    )
    _assert_true(len(a2a.card.skills) == 1, "1 skill registered")
    _assert_true(String(a2a.card.skills[0]["id"]) == "research", "skill id")

    var tid = a2a.create_task()
    var params = Python.dict()
    _ = params.__setitem__("message", value=PythonObject("hello"))
    var result = a2a.execute_skill(tid, "research", params)
    _assert_true(String(result) == "Hello, Nova agent!", "skill answer")
    _assert_true(a2a.get_task_status(tid) == "completed", "task completed")
    print("[OK] test_agent_as_a2a_skill passed")


# ═══════════════════════════════════════════════════════════════════════
# ⑧-1 MCP OAuth PKCE
# ═══════════════════════════════════════════════════════════════════════


def test_mcp_oauth_pkce() raises:
    """Register → authorize → token exchange → bearer gate on mcp_handler."""
    var app = Nova()
    mount_oauth(app)

    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("OAuthServer", "1.0"), caps)
    server.register_tool(
        McpTool(name="greet", description="Greet a user", handler_name="greet"),
        Python.evaluate("lambda args: [{'type': 'text', 'text': 'hi'}]"),
    )
    mcp_init_server(server^)
    # PKCE proves the client holds a secret; it proves nothing about *who*
    # consented.  authorize() fails closed unless the app names an identity
    # provider, so this flow installs one (see test_mcp_oauth.mojo for the
    # unconfigured case).
    mcp_set_oauth_authorizer(
        Python.evaluate("lambda auth, cid, uri, scope: 'agent-test-user'")
    )
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)

    # 1. RFC 7591 dynamic client registration
    var reg_body = _str_to_bytes(
        '{"client_name":"test-client","redirect_uris":["urn:ietf:wg:oauth:2.0:oob"]}'
    )
    var resp = client.post(
        "/oauth/register", body=reg_body^, headers=_json_headers()
    )
    _assert_true(resp.status == 201, "register 201")
    var parsed = body_json(resp)
    var client_id = String(parsed["client_id"].string_value())
    _assert_true(client_id != "", "client_id issued")

    # 2. PKCE pair + authorize (oob redirect)
    var pair = pkce_pair()
    var verifier = String(pair["verifier"])
    var challenge = String(pair["challenge"])
    _assert_true(verifier.byte_length() == 43, "verifier is 43 chars")
    _assert_true(
        challenge == pkce_challenge(verifier), "S256 challenge matches"
    )

    var redirect_uri = "urn:ietf:wg:oauth:2.0:oob"
    var auth_path = (
        "/oauth/authorize?response_type=code&client_id="
        + client_id
        + "&redirect_uri="
        + redirect_uri
        + "&code_challenge="
        + challenge
        + "&code_challenge_method=S256&state=xyz"
    )
    var resp_auth = client.get(auth_path)
    _assert_true(resp_auth.status == 200, "authorize 200")
    var parsed_auth = body_json(resp_auth)
    var code = String(parsed_auth["code"].string_value())
    _assert_true(code != "", "authorization code issued")
    _assert_true(
        String(parsed_auth["state"].string_value()) == "xyz", "state echoed"
    )

    # 3. token exchange (form POST) — PKCE S256 must verify
    var form = (
        "grant_type=authorization_code&code="
        + code
        + "&client_id="
        + client_id
        + "&code_verifier="
        + verifier
        + "&redirect_uri="
        + redirect_uri
    )
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var resp_tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    _assert_true(resp_tok.status == 200, "token exchange 200")
    var parsed_tok = body_json(resp_tok)
    var access_token = String(parsed_tok["access_token"].string_value())
    _assert_true(access_token != "", "access token issued")
    _assert_true(
        parsed_tok["token_type"].string_value() == "Bearer", "Bearer token type"
    )
    _assert_true(
        mcp_oauth_check_auth("Bearer " + access_token), "token validates"
    )

    # 4. gate: no bearer → 401; valid bearer → 200
    mcp_set_oauth_required(True)
    _assert_true(mcp_oauth_required(), "gate enabled")
    var ping = _str_to_bytes('{"jsonrpc":"2.0","id":1,"method":"ping"}')
    var resp_no = client.post("/mcp", body=ping^, headers=_json_headers())
    _assert_true(resp_no.status == 401, "401 without bearer token")

    var auth_headers = HeaderMap()
    auth_headers.set("Content-Type", "application/json")
    auth_headers.set("Authorization", "Bearer " + access_token)
    # The gate is not only "has a token": a session is now bound to the
    # subject the token proves, so a request that is not `initialize` must
    # carry a session issued to that same subject.
    var init = _str_to_bytes(
        '{"jsonrpc":"2.0","id":2,"method":"initialize","params":'
        + '{"protocolVersion":"2025-06-18","capabilities":{},'
        + '"clientInfo":{"name":"t","version":"1"}}}'
    )
    var resp_init = client.post("/mcp", body=init^, headers=auth_headers.copy())
    _assert_true(resp_init.status == 200, "initialize accepted with bearer")
    var session_id = resp_init.headers.get("MCP-Session-Id")
    _assert_true(session_id != "", "initialize issues a session id")

    var ping_headers = auth_headers.copy()
    ping_headers.set("MCP-Session-Id", session_id)
    var ping2 = _str_to_bytes('{"jsonrpc":"2.0","id":3,"method":"ping"}')
    var resp_yes = client.post("/mcp", body=ping2^, headers=ping_headers^)
    _assert_true(resp_yes.status == 200, "200 with bearer token and session")

    var bogus_headers = HeaderMap()
    bogus_headers.set("Content-Type", "application/json")
    bogus_headers.set("Authorization", "Bearer bogus")
    bogus_headers.set("MCP-Session-Id", session_id)
    var ping3 = _str_to_bytes('{"jsonrpc":"2.0","id":4,"method":"ping"}')
    var resp_bad = client.post("/mcp", body=ping3^, headers=bogus_headers^)
    _assert_true(resp_bad.status == 401, "401 with bogus token")

    mcp_set_oauth_required(False)
    _assert_true(not mcp_oauth_required(), "gate disabled")
    print("[OK] test_mcp_oauth_pkce passed")


# ═══════════════════════════════════════════════════════════════════════
# ⑧-2 MCP rate limit
# ═══════════════════════════════════════════════════════════════════════


def test_mcp_rate_limit() raises:
    """Token bucket: admit → 429 → reset → admit."""
    mcp_rate_limit_reset()
    var caps = McpServerCapabilities()
    var server = McpServer(McpServerInfo("RlServer", "1.0"), caps)
    mcp_init_server(server^)
    var app = Nova()
    app.post("/mcp", mcp_handler)
    var client = TestClient.from_app(app)

    var body = _str_to_bytes('{"jsonrpc":"2.0","id":1,"method":"ping"}')
    var resp0 = client.post("/mcp", body=body^, headers=_json_headers())
    _assert_true(resp0.status == 200, "no limit configured → 200")

    mcp_set_rate_limit(1)
    var resp1 = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":2,"method":"ping"}'),
        headers=_json_headers(),
    )
    _assert_true(resp1.status == 200, "first request allowed")
    var resp2 = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":3,"method":"ping"}'),
        headers=_json_headers(),
    )
    _assert_true(resp2.status == 429, "second request rate limited")

    mcp_rate_limit_reset()
    var resp3 = client.post(
        "/mcp",
        body=_str_to_bytes('{"jsonrpc":"2.0","id":4,"method":"ping"}'),
        headers=_json_headers(),
    )
    _assert_true(resp3.status == 200, "reset restores dispatch")
    print("[OK] test_mcp_rate_limit passed")


def test_agent_conf_snapshot_rebuild() raises:
    """The snapshot/rebuild pair behind agent-as-tool dispatch.

    ``register_agent_tool`` / ``register_as_a2a_skill`` copy an agent's
    connection config into a Python dict and the dispatchers rebuild a
    FRESH agent per call — the whole bridge rests on that dict carrying
    every field faithfully.  The roundtrip had no direct witness: the
    integration tests only prove the rebuilt agent reaches the mock
    LLM, not that (say) the backup URL, the turn cap or the tool
    parallelism flag survive the copy.
    """
    var agent = Agent(
        llm_url="http://llm:9000/v1",
        api_key="sk-test",
        model="mock-gpt",
        system_prompt="be nice",
        max_turns=5,
        timeout_ms=12345,
        backup_llm_url="http://backup:9000/v1",
        backup_api_key="sk-bak",
        llm_vendor="openai",
        parallel_tools=True,
    )
    agent.add_mcp(McpClient("http://mcp-a"))
    agent.add_mcp(McpClient("http://mcp-b"))
    agent.add_peer("peer1", A2AClient("http://p1/a2a"), "does things")

    var conf = _agent_conf(agent)
    _assert_true(
        String(conf["parallel_tools"]) == "1",
        "the parallelism flag is stored as a '1'/'0' string",
    )

    var reb = _build_agent(conf)
    _assert_true(reb.llm_url == "http://llm:9000/v1", "llm_url survives")
    _assert_true(reb.api_key == "sk-test", "api_key survives")
    _assert_true(reb.model == "mock-gpt", "model survives")
    _assert_true(reb.system_prompt == "be nice", "system_prompt survives")
    _assert_true(reb.max_turns == 5, "max_turns survives")
    _assert_true(reb.timeout_ms == 12345, "timeout_ms survives")
    _assert_true(
        reb.backup_llm_url == "http://backup:9000/v1", "backup_llm_url survives"
    )
    _assert_true(reb.backup_api_key == "sk-bak", "backup_api_key survives")
    _assert_true(reb.llm_vendor == "openai", "llm_vendor survives")
    _assert_true(reb.parallel_tools, "parallel_tools survives as True")
    _assert_true(len(reb.clients) == 2, "both MCP clients survive")
    _assert_true(
        reb.clients[0].base_url == "http://mcp-a"
        and reb.clients[1].base_url == "http://mcp-b",
        "the MCP clients keep their order",
    )
    _assert_true(len(reb.peers) == 1, "the peer survives")
    _assert_true(reb.peers[0].name == "peer1", "peer name survives")
    _assert_true(
        reb.peers[0].client.base_url == "http://p1/a2a", "peer url survives"
    )
    _assert_true(
        reb.peers[0].description == "does things", "peer description survives"
    )

    # A sequential agent must stay sequential across the roundtrip: the
    # snapshot encodes False as "0" and Python's bool("0") is True, so
    # this is exactly where a plain bool() coercion would flip it on.
    var seq = Agent(llm_url="http://llm:9000/v1", parallel_tools=False)
    var seq_conf = _agent_conf(seq)
    _assert_true(
        String(seq_conf["parallel_tools"]) == "0",
        "a sequential agent snapshots as '0'",
    )
    var seq_reb = _build_agent(seq_conf)
    _assert_true(
        not seq_reb.parallel_tools,
        "a sequential agent must rebuild sequential",
    )


def test_agent_conf_rebuild_defaults_and_coercion() raises:
    """A sparse conf falls back like the Agent constructor does.

    Config coming from JSON may hold the numeric fields as strings; the
    rebuild must coerce them, and the absent ones must fall back to the
    same defaults the constructor publishes.
    """
    var conf = Python.dict()
    conf["llm_url"] = "http://llm:9000/v1"
    conf["max_turns"] = "7"
    conf["parallel_tools"] = "0"

    var reb = _build_agent(conf)
    _assert_true(reb.max_turns == 7, "a string max_turns coerces")
    _assert_true(
        reb.timeout_ms == 30_000, "absent timeout_ms falls back to 30000"
    )

    _assert_true(not reb.parallel_tools, "'0' means parallelism off")
    _assert_true(len(reb.clients) == 0, "no MCP clients without mcp_urls")
    _assert_true(len(reb.peers) == 0, "no peers without peers")
    # NOTE: an absent model rebuilds as "" (an empty model means "the
    # provider default") — harmless on the real path, where the
    # snapshot always copies the live agent's actual values.

    var bare = Python.dict()
    bare["llm_url"] = "http://llm:9000/v1"
    var reb3 = _build_agent(bare)
    _assert_true(reb3.max_turns == 8, "absent max_turns falls back to 8")
    _assert_true(
        reb3.timeout_ms == 30_000, "absent timeout_ms falls back to 30000"
    )

    var broken = Python.dict()
    broken["llm_url"] = "http://llm:9000/v1"
    broken["peers"] = Python.list()
    _ = broken["peers"].append(
        Python.evaluate(
            "lambda: {'name': 'x', 'url': '', 'description': 'd'}"
        )()
    )
    var reb2 = _build_agent(broken)
    _assert_true(
        len(reb2.peers) == 0,
        "a peer without a url is dropped, not half-registered",
    )


def test_get_bool_string_edges() raises:
    """Every falsy string arm answers False; junk defers to default.

    The four-way equality chain ("0"/"false"/"False"/"") reads a
    string bool by content.  Flipping any single arm makes that arm's
    string fall through to the default — only observable when the
    caller's default is True: "false", "False", "" and junk all
    must return True then (junk is NOT a bool, so default wins),
    while "0" still reads False.
    """
    var d = Python.dict()

    d["k"] = "false"
    _assert_true(
        not _get_bool(d, "k", True),
        "the lowercase 'false' arm answers False regardless of default",
    )
    d["k"] = "False"
    _assert_true(
        not _get_bool(d, "k", True),
        "the capitalised 'False' arm answers False regardless of default",
    )
    d["k"] = ""
    _assert_true(
        not _get_bool(d, "k", True),
        "the empty-string arm answers False regardless of default",
    )
    d["k"] = "garbage"
    _assert_true(
        _get_bool(d, "k", True),
        "junk is not a bool: the caller's default wins",
    )
    d["k"] = "0"
    _assert_true(
        not _get_bool(d, "k", True),
        "'0' still means False (the documented snapshot encoding)",
    )
    d["k"] = "1"
    _assert_true(_get_bool(d, "k"), "'1' means True")


def test_as_tool_dict_args_message_path() raises:
    """A dict arguments payload forwards its "message" field verbatim.

    The dict-vs-scalar dispatch feeds ``agent.run`` either the dict's
    ``message`` value or ``str(args)``.  Flipping the isinstance
    guard turns a dict call into a Python dict repr as the prompt —
    observable only through an echo LLM that returns the prompt
    verbatim and an exact-equality check on that reply.
    """
    var llm_url = _start_llm("echo")
    var agent = Agent(llm_url=llm_url, model="mock-gpt")
    var conf = _agent_conf(agent)

    var args = Python.dict()
    args["message"] = "hello-marker"
    var reply = run_agent_tool(conf, args)
    _assert_true(
        reply == "hello-marker",
        "the dict's message field is forwarded verbatim, got: " + reply,
    )

    var reply2 = run_agent_tool(conf, "scalar-marker")
    _assert_true(
        reply2 == "scalar-marker",
        "a plain-string arguments is used as-is, got: " + reply2,
    )


def main() raises:
    test_agent_conf_snapshot_rebuild()
    test_agent_conf_rebuild_defaults_and_coercion()
    test_agent_as_mcp_tool()
    test_agent_as_a2a_skill()
    test_mcp_oauth_pkce()
    test_mcp_rate_limit()
    test_get_bool_string_edges()
    test_as_tool_dict_args_message_path()
    _stop_mock_servers()
    print("ALL PASS")
