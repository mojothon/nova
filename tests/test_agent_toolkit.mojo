"""P2 ⑨⑩ — Built-in toolset + three-tier permission model.

Covers:
- The six built-in tools register with correct names, permission tiers and
  JSON-Schema parameters (Tool trait, compile-time static dispatch).
- invoke_builtin executes read_file/write_file/glob/grep inside a
  workspace root, and bash outside it.
- Path confinement: absolute/``../`` paths escaping the root are rejected.
- Agent policy gates: permission ceiling hides over-ceiling tools from
  tools/list and refuses them at call time; deny_tool blacklists a name;
  pre-hooks refuse before execution; post-hooks rewrite the result.
"""

from std.python import Python, PythonObject
from std.collections import List

from nova.agent.agent import Agent
from nova.agent.engine_tools import (
    _collect_tools_json,
    _invoke_peer_call,
    _invoke_tool,
)
from nova.observability.metrics import metrics_render, metrics_reset
from nova.agent.toolkit import (
    ToolPermission,
    builtin_specs,
    is_builtin,
    builtin_permission,
    permission_level,
    invoke_builtin,
)


def _assert_true(condition: Bool, msg: String) raises:
    if not condition:
        raise Error("assertion failed: " + msg)


def _mk_ws() raises -> String:
    """Create a temp workspace root with one file in it."""
    var py = Python.import_module("tempfile")
    var root = String(py.mkdtemp(prefix="nova_toolkit_"))
    var py_os = Python.import_module("os")
    _ = Python.evaluate("lambda p, t: open(p, 'w').write(t)")(
        PythonObject(root + "/a.txt"), PythonObject("hello from nova\n")
    )
    return root


def _call_tool(name: String, args: String, root: String) raises -> String:
    """invoke_builtin wrapper used where a Python helper would be awkward."""
    return invoke_builtin(name, args, root)


def _assert_raises_escape(name: String, args: String, root: String, msg: String) raises:
    """Assert invoke_builtin raises (path escape / scheme rejection)."""
    var raised = False
    try:
        var out = invoke_builtin(name, args, root)
        _ = out
    except:
        raised = True
    _assert_true(raised, msg)


def test_builtin_specs() raises:
    var specs = builtin_specs()
    _assert_true(len(specs) == 6, "six built-in tools")
    var names = List[String]()
    for s in specs:
        names.append(s.name)
    for expect in ["read_file", "write_file", "glob", "grep", "bash", "web_fetch"]:
        var found = False
        for n in names:
            if n == expect:
                found = True
        _assert_true(found, "tool " + expect + " registered")
    _assert_true(
        builtin_permission("read_file") == ToolPermission.read_only(), "read_file read_only"
    )
    _assert_true(
        builtin_permission("write_file") == ToolPermission.workspace_write(),
        "write_file workspace_write",
    )
    _assert_true(builtin_permission("bash") == ToolPermission.full(), "bash full")
    _assert_true(is_builtin("bash"), "is_builtin bash")
    _assert_true(not is_builtin("nope"), "is_builtin rejects unknown")
    _assert_true(permission_level(ToolPermission.read_only()) == 1, "level read=1")
    _assert_true(permission_level(ToolPermission.workspace_write()) == 2, "level write=2")
    _assert_true(permission_level(ToolPermission.full()) == 3, "level full=3")


def test_builtin_io() raises:
    var root = _mk_ws()
    var read = invoke_builtin("read_file", '{"path":"a.txt"}', root)
    _assert_true(read == "hello from nova\n", "read_file reads workspace file")
    var w = invoke_builtin(
        "write_file", '{"path":"sub/b.txt","content":"hi"}', root
    )
    _assert_true("wrote" in w, "write_file created nested file")
    var read2 = invoke_builtin("read_file", '{"path":"sub/b.txt"}', root)
    _assert_true(read2 == "hi", "round-trip write→read")
    var g = invoke_builtin("glob", '{"pattern":"**/*.txt"}', root)
    _assert_true("a.txt" in g, "glob finds a.txt")
    _assert_true("sub/b.txt" in g, "glob finds nested b.txt")
    var gr = invoke_builtin("grep", '{"pattern":"nova"}', root)
    _assert_true("a.txt:1" in gr, "grep matches line with path:line")
    var bash = invoke_builtin("bash", '{"command":"printf hi"}', root)
    _assert_true(bash == "hi", "bash runs command and captures stdout")


def test_path_confinement() raises:
    var root = _mk_ws()
    _assert_raises_escape("read_file", '{"path":"/etc/hostname"}', root, "absolute escape")
    _assert_raises_escape(
        "write_file", '{"path":"../../escape.txt","content":"x"}', root, "../ escape"
    )
    _assert_raises_escape(
        "web_fetch", '{"url":"file:///etc/passwd"}', root, "file:// scheme rejected"
    )


def test_agent_policy() raises:
    var root = _mk_ws()
    var agent = Agent(llm_url="http://127.0.0.1:1/v1")
    # 1. read-only ceiling: bash + write_file hidden from tools/list
    agent.add_builtin_tools(root, ToolPermission.read_only())
    var tools = _collect_tools_json(agent)
    _assert_true("read_file" in tools, "read-only ceiling lists read_file")
    _assert_true("bash" not in tools, "read-only ceiling hides bash")
    _assert_true("write_file" not in tools, "read-only ceiling hides write_file")
    # 2. workspace_write ceiling: write_file callable, bash still refused
    agent.set_tool_permission(ToolPermission.workspace_write())
    var w = _invoke_tool(agent, "write_file", '{"path":"c.txt","content":"x"}')
    _assert_true("wrote" in w, "workspace_write ceiling permits write_file")
    var bash_refused = _invoke_tool(agent, "bash", '{"command":"pwd"}')
    _assert_true("[policy]" in bash_refused, "workspace_write refuses bash with policy error")
    # 3. full ceiling: bash works
    agent.set_tool_permission(ToolPermission.full())
    var b = _invoke_tool(agent, "bash", '{"command":"printf hi"}')
    _assert_true(b == "hi", "full ceiling permits bash")
    # 4. blacklist
    agent.deny_tool("glob")
    var g = _invoke_tool(agent, "glob", '{"pattern":"*.txt"}')
    _assert_true("[policy]" in g and "blacklist" in g, "denied tool refused")
    agent.allow_tool("glob")
    var g2 = _invoke_tool(agent, "glob", '{"pattern":"*.txt"}')
    _assert_true("a.txt" in g2, "allowed tool runs again")
    # 5. pre-hook refusal
    agent.add_tool_pre_hook(
        Python.evaluate(
            "lambda name, args: 'read-only for security' if name == 'write_file' else ''"
        )
    )
    var r = _invoke_tool(agent, "write_file", '{"path":"d.txt","content":"y"}')
    _assert_true("[policy]" in r and "security" in r, "pre-hook refusal surfaces")
    # 6. post-hook rewrite
    agent.add_tool_post_hook(
        Python.evaluate("lambda name, args, result: result + ' [REDACTED]'")
    )
    var rr = _invoke_tool(agent, "read_file", '{"path":"a.txt"}')
    _assert_true("[REDACTED]" in rr, "post-hook rewrites result")


def test_glob_confinement() raises:
    """`glob` must not enumerate outside the workspace root.

    ``os.path.join(base, pat)`` discards ``base`` when ``pat`` is absolute,
    and a ``../`` pattern walks out directly — neither was checked, so both
    used to return entries from outside the workspace.
    """
    var root = _mk_ws()
    _assert_raises_escape(
        "glob", '{"pattern":"/etc/*"}', root, "absolute glob pattern escapes"
    )
    _assert_raises_escape(
        "glob", '{"pattern":"../*"}', root, "glob ../ pattern escapes"
    )
    print("[PASS] glob_confinement")


def test_grep_symlink_confinement() raises:
    """A file symlinked out of the workspace must not be read through grep.

    grep validates only the directory it starts from; the files that come
    back out of ``os.walk`` were opened unchecked, so a symlink inside the
    workspace pointing at an outside file was read.
    """
    var root = _mk_ws()
    var outside = "/tmp/nova_grep_escape_marker.txt"
    var builtins = Python.import_module("builtins")
    var fh = builtins.open(PythonObject(outside), PythonObject("w"))
    _ = fh.write(PythonObject("NOVA_UNIQUE_MARKER_ZZZ"))
    _ = fh.close()
    _ = Python.import_module("os").symlink(
        PythonObject(outside), PythonObject(root + "/link.txt")
    )
    # 两条分支都会赋值,初始化值不会被读 —— 声明不初始化(否则编译器报「赋值未使用」)。
    var leaked: Bool
    try:
        var out = invoke_builtin(
            "grep", '{"pattern":"NOVA_UNIQUE_MARKER_ZZZ"}', root
        )
        leaked = "NOVA_UNIQUE_MARKER_ZZZ" in out
    except:
        # Refused outright is also not a leak.
        leaked = False
    _assert_true(
        not leaked, "grep must not read a file symlinked out of the workspace"
    )
    print("[PASS] grep_symlink_confinement")


def test_refusal_bookkeeping_and_dispatch_errors() raises:
    """A refusal is bookkept, and dispatch errors name their fault.

    Every ``_invoke_tool`` entry — including a refused one — counts in
    ``nova_agent_tool_calls_total`` and lands in the audit log as
    ``decision="rejected"``; that audit trail is the only record of
    what the policy stopped.  And the dispatch errors name their
    fault: an unknown tool says no client provides it, ``call_agent``
    says which argument is missing.
    """
    metrics_reset()
    var root = _mk_ws()
    var agent = Agent(llm_url="http://127.0.0.1:1/v1")
    agent.add_builtin_tools(root, ToolPermission.full())

    # A refused call: still counted, audited as rejected.
    agent.deny_tool("read_file")
    var refused = _invoke_tool(agent, "read_file", '{"path":"a.txt"}')
    _assert_true("[policy]" in refused, "the refusal reaches the caller")
    var rendered = metrics_render()
    var count = Int(
        py=Python.evaluate(
            "lambda t: int(__import__('re').search("
            "'nova_agent_tool_calls_total ([\\d]+)', t).group(1))"
        )(PythonObject(rendered))
    )
    _assert_true(
        count == 1,
        "a refused call still counts in tool_calls_total, got "
        + String(count),
    )
    _assert_true(
        len(agent.audit_log) == 1, "the refusal lands in the audit log"
    )
    var last = len(agent.audit_log) - 1
    _assert_true(
        agent.audit_log[last].decision == "rejected",
        "the audit trail records the rejection, got "
        + agent.audit_log[last].decision,
    )
    _assert_true(
        not agent.audit_log[last].ok, "the rejected turn is not marked ok"
    )
    _assert_true(
        agent.audit_log[last].tool_name == "read_file",
        "the turn names the tool",
    )
    agent.allow_tool("read_file")

    # Unknown tool: the error names the gap.
    var raised = ""
    try:
        _ = _invoke_tool(agent, "no_such_tool_xyz", "{}")
    except e:
        raised = String(e)
    _assert_true(
        "No MCP client provides tool" in raised,
        "an unknown tool names the gap: " + raised,
    )

    # call_agent argument validation: each missing argument is named.
    raised = ""
    try:
        _ = _invoke_peer_call(agent, "{}")
    except e:
        raised = String(e)
    _assert_true(
        raised.startswith("call_agent requires"),
        "a missing peer is named: " + raised
    )
    raised = ""
    try:
        _ = _invoke_peer_call(agent, '{"peer":"ghost"}')
    except e:
        raised = String(e)
    _assert_true(
        raised.startswith("call_agent requires"),
        "a missing message is named: " + raised
    )

    # A fully-formed call against an unknown peer names the peer.
    raised = ""
    try:
        _ = _invoke_peer_call(agent, '{"peer":"ghost","message":"hi"}')
    except e:
        raised = String(e)
    _assert_true(
        raised.startswith("No peer agent named '"),
        "an unknown peer is named: " + raised
    )

    # The call_agent dispatch routes into the peer path, not MCP.
    raised = ""
    try:
        _ = _invoke_tool(agent, "call_agent", "{}")
    except e:
        raised = String(e)
    _assert_true(
        raised.startswith("call_agent requires"),
        "call_agent dispatch reaches its own validation: " + raised
    )
    print("[PASS] refusal_bookkeeping_and_dispatch_errors")




def test_grep_cap_and_bash_failure() raises:
    """The grep 200-result cap and the bash failure shape.

    The cap returns at ``len(out) >= 200``; a ``> 200`` flip emits
    201 entries. A failing command must come back as
    ``[exit N]``-prefixed output — a ``!= 0``→``== 0`` flip routes
    failures through the success arm (\"(empty output)\") and
    pollutes successes with an ``[exit 0]`` prefix.
    """
    var root = _mk_ws()
    var big = Python.list()
    for _ in range(250):
        _ = big.append("hit on line")
    var py_open = Python.import_module("builtins").open
    var f = py_open(PythonObject(root + "/many.txt"), PythonObject("w"))
    _ = f.write(Python.evaluate("lambda parts: chr(10).join(parts)")(big))
    _ = f.close()
    var gr = invoke_builtin(
        "grep", '{"pattern":"hit"}', root
    )
    var pieces = Python.evaluate("lambda t: t.split('\\n')")(PythonObject(gr))
    var n = Int(py=Python.int(pieces.__len__()))
    _assert_true(
        n == 200,
        "grep caps at exactly 200 results, got " + String(n),
    )

    var br = invoke_builtin("bash", '{"command":"exit 3"}', root)
    # The throwaway http.server below must have a real file to fetch.
    var srv_file = py_open(PythonObject(root + "/a.txt"), PythonObject("w"))
    _ = srv_file.write(PythonObject("hello from nova"))
    _ = srv_file.close()
    # web_fetch SUCCESS path: both guard variants reject every URI
    # when or->and flips (a URL never starts with both schemes), so
    # only a real successful fetch kills that mutant. Serve the
    # workspace itself with a throwaway static file server.
    var sub = Python.import_module("subprocess")
    # Pick a free port at runtime: a hard-coded port can be held by a stale
    # http.server from an earlier run, producing a misleading 404 here.
    var port = Int(
        py=Python.evaluate(
            "lambda: (lambda s: (s.bind(('127.0.0.1', 0)), "
            "s.getsockname()[1], s.close())[1])(__import__('socket').socket())"
        )()
    )
    var args = Python.list()
    _ = args.append(PythonObject("python"))
    _ = args.append(PythonObject("-m"))
    _ = args.append(PythonObject("http.server"))
    _ = args.append(PythonObject(String(port)))
    _ = args.append(PythonObject("--bind"))
    _ = args.append(PythonObject("127.0.0.1"))
    var proc = sub.Popen(
        args,
        stdout=sub.DEVNULL,
        stderr=sub.DEVNULL,
        cwd=PythonObject(root),
    )
    _ = Python.evaluate("lambda m: m.sleep(0.5)")(Python.import_module("time"))
    var url = "http://127.0.0.1:" + String(port) + "/a.txt"
    var fetched = invoke_builtin(
        "web_fetch", '{"url":"' + url + '"}', root
    )
    _assert_true(
        fetched.find("hello from nova") >= 0,
        "a real http fetch returns the served body: " + fetched,
    )
    _ = Python.evaluate("lambda p: p.terminate()")(proc)


    _assert_true(
        br.find("[exit 3]") == 0,
        "failing command reports [exit 3]: " + br,
    )



def test_deny_dedupe_and_allow_filter() raises:
    """The blacklist is a SET and ``allow`` removes exactly one name.

    ``deny_tool`` twice for the same tool must leave ONE entry (the
    early-return guard); ``allow_tool`` removes the named tool and
    ONLY that tool — a ``!=``→``==`` flip in the keep-filter drops
    everything else and silently re-enables a denied tool.
    """
    var agent = Agent(llm_url="http://127.0.0.1:1/v1")
    agent.deny_tool("bash")
    agent.deny_tool("bash")
    _assert_true(
        len(agent.denied_tools) == 1,
        "deny is idempotent, got " + String(len(agent.denied_tools)),
    )

    agent.deny_tool("grep")
    agent.allow_tool("bash")
    _assert_true(
        len(agent.denied_tools) == 1,
        "allow removes exactly one entry, got " + String(len(agent.denied_tools)),
    )
    _assert_true(
        agent.denied_tools[0] == "grep",
        "grep stays denied after allowing bash",
    )

def main() raises:
    test_builtin_specs()
    test_builtin_io()
    test_path_confinement()
    test_glob_confinement()
    test_grep_symlink_confinement()
    test_grep_cap_and_bash_failure()
    test_deny_dedupe_and_allow_filter()
    test_agent_policy()
    test_refusal_bookkeeping_and_dispatch_errors()
    print("ALL PASS")
