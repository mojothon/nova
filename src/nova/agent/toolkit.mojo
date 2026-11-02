"""Built-in toolset and permission model for ``nova.agent.Agent``.

P2-9/P2-10.  A compile-time-static tool registry (the six tools below are
known to the compiler, mirroring FireClaw's trait-based design) plus the
three-tier permission model that gates them:

- :class:`ToolPermission` — ``read_only`` (inspect workspace + network),
  ``workspace_write`` (adds write/delete inside the workspace root) or
  ``full`` (adds arbitrary shell execution).
- :class:`Tool` — the trait every built-in tool implements; registration
  happens at compile time so there is no reflection at run time.
- :func:`invoke_builtin` — dispatch by name with a static if-chain (all
  names are compile-time constants).

Every file-touching tool is confined to *root* (the workspace root the
agent was configured with): paths are ``realpath``-resolved and rejected
when they escape the root.  ``bash`` is the only tool that can touch the
host outside the root, and it requires ``full`` permission.

The agent applies its policy (denied tools, permission ceiling, pre/post
hooks) *around* these tools; see ``Agent.set_tool_permission`` /
``Agent.deny_tool`` / ``Agent.add_tool_pre_hook`` / ``Agent.add_tool_post_hook``.
"""

from std.python import Python, PythonObject
from std.collections import List


struct ToolPermission(Copyable, ImplicitlyCopyable):
    """Capability level an agent grants its tools (lowest→highest).

    Mojo 1.0 removed the ``enum`` keyword, so this is a small value struct
    with three named instances.  Use :func:`permission_level` to compare
    ceilings (read_only < workspace_write < full).
    """

    var value: Int

    def __init__(out self, value: Int):
        self.value = value

    def __eq__(self, other: ToolPermission) -> Bool:
        return self.value == other.value

    @staticmethod
    def read_only() -> ToolPermission:
        return ToolPermission(1)

    @staticmethod
    def workspace_write() -> ToolPermission:
        return ToolPermission(2)

    @staticmethod
    def full() -> ToolPermission:
        return ToolPermission(3)


struct ToolSpec(Movable, Copyable, ImplicitlyCopyable):
    """Compile-time descriptor of a built-in tool.

    Args:
        name: Tool name the LLM uses in ``tools/call``.
        description: Human-readable capability hint for the model.
        permission: Minimum :class:`ToolPermission` required to run it.
        parameters_schema: JSON Schema object for the ``parameters`` field.
    """
    var name: String
    var description: String
    var permission: ToolPermission
    var parameters_schema: String

    def __init__(
        out self,
        name: String,
        description: String,
        permission: ToolPermission,
        parameters_schema: String,
    ):
        self.name = name
        self.description = description
        self.permission = permission
        self.parameters_schema = parameters_schema


# The ``Tool`` trait: every built-in tool implements ``name``/``description``/
# ``required_permission``.  The trait is the *contract*; actual execution is
# delegated to the Python helper below (filesystem/network I/O lives outside
# the Mojo standard library), but registration and dispatch stay static —
# the tool set is fixed at compile time and named through ``ToolSpec``s.
trait Tool:
    """Contract for a built-in agent tool (compile-time static)."""

    def name(self) -> String:
        ...

    def description(self) -> String:
        ...

    def required_permission(self) -> ToolPermission:
        ...

    def parameters_schema(self) -> String:
        ...



struct ReadFileTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "read_file"
        self._desc = "Read a UTF-8 text file inside the workspace. Returns the file contents, or an error if the path is missing or escapes the workspace root."
        self._schema = '{"type":"object","properties":{"path":{"type":"string","description":"Path relative to the workspace root or absolute."}},"required":["path"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.read_only()

    def parameters_schema(self) -> String:
        return self._schema



struct WriteFileTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "write_file"
        self._desc = "Write a UTF-8 text file inside the workspace (creates parent directories). Refused when the resolved path escapes the workspace root."
        self._schema = '{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string","description":"Full file content."}},"required":["path","content"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.workspace_write()

    def parameters_schema(self) -> String:
        return self._schema



struct GlobTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "glob"
        self._desc = "List workspace files matching a glob pattern (e.g. '**/*.mojo'). Returns newline-separated paths."
        self._schema = '{"type":"object","properties":{"pattern":{"type":"string","description":"Glob pattern, supports ** recursion."}},"required":["pattern"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.read_only()

    def parameters_schema(self) -> String:
        return self._schema



struct GrepTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "grep"
        self._desc = "Search file contents inside the workspace with a regular expression. Returns matching 'path:line: text' entries (max 200)."
        self._schema = '{"type":"object","properties":{"pattern":{"type":"string","description":"Regular expression."},"path":{"type":"string","description":"File or directory to search; default = root."}},"required":["pattern"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.read_only()

    def parameters_schema(self) -> String:
        return self._schema



struct BashTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "bash"
        self._desc = "Execute a shell command on the host (any directory). Returns combined stdout+stderr, truncated to 32 KiB. Requires 'full' permission — never expose this tool to untrusted agents."
        self._schema = '{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.full()

    def parameters_schema(self) -> String:
        return self._schema



struct WebFetchTool(Tool, Copyable, ImplicitlyCopyable):
    var _name: String
    var _desc: String
    var _schema: String

    def __init__(out self):
        self._name = "web_fetch"
        self._desc = "Fetch a URL (http/https) and return the response body as text, truncated to 64 KiB. 3-second timeout."
        self._schema = '{"type":"object","properties":{"url":{"type":"string","description":"Absolute http(s) URL."}},"required":["url"]}'

    def name(self) -> String:
        return self._name

    def description(self) -> String:
        return self._desc

    def required_permission(self) -> ToolPermission:
        return ToolPermission.read_only()

    def parameters_schema(self) -> String:
        return self._schema


# The six built-in tools, in registration order.  Compile-time static: the
# set is fixed at compile time, so dispatch needs no runtime reflection.
# (Mojo 1.0 has no mutable globals, so the spec list is rebuilt on demand.)


def builtin_specs() raises -> List[ToolSpec]:
    """All built-in tools as compile-time descriptors."""
    var t1 = ReadFileTool()
    var t2 = WriteFileTool()
    var t3 = GlobTool()
    var t4 = GrepTool()
    var t5 = BashTool()
    var t6 = WebFetchTool()
    var out = List[ToolSpec]()
    out.append(
        ToolSpec(
            name=t1.name(),
            description=t1.description(),
            permission=t1.required_permission(),
            parameters_schema=t1.parameters_schema(),
        )
    )
    out.append(
        ToolSpec(
            name=t2.name(),
            description=t2.description(),
            permission=t2.required_permission(),
            parameters_schema=t2.parameters_schema(),
        )
    )
    out.append(
        ToolSpec(
            name=t3.name(),
            description=t3.description(),
            permission=t3.required_permission(),
            parameters_schema=t3.parameters_schema(),
        )
    )
    out.append(
        ToolSpec(
            name=t4.name(),
            description=t4.description(),
            permission=t4.required_permission(),
            parameters_schema=t4.parameters_schema(),
        )
    )
    out.append(
        ToolSpec(
            name=t5.name(),
            description=t5.description(),
            permission=t5.required_permission(),
            parameters_schema=t5.parameters_schema(),
        )
    )
    out.append(
        ToolSpec(
            name=t6.name(),
            description=t6.description(),
            permission=t6.required_permission(),
            parameters_schema=t6.parameters_schema(),
        )
    )
    return out^


def is_builtin(name: String) raises -> Bool:
    """True when *name* is one of the built-in tools."""
    for s in builtin_specs():
        if s.name == name:
            return True
    return False


def builtin_permission(name: String) raises -> ToolPermission:
    """Required :class:`ToolPermission` for built-in tool *name*."""
    for s in builtin_specs():
        if s.name == name:
            return s.permission
    return ToolPermission.full()


def permission_level(p: ToolPermission) -> Int:
    """Order tools use to compare permission ceilings (1..3)."""
    if p == ToolPermission.read_only():
        return 1
    if p == ToolPermission.workspace_write():
        return 2
    return 3


# Python executor: filesystem/network/shell I/O delegated to stdlib.  A
# single ``exec`` keeps one code object and one namespace per process.
def _toolkit_ns() raises -> PythonObject:
    # The namespace is a constant: every tool receives ``root``/``args`` as
    # parameters rather than closing over them, so one compiled copy per
    # process is enough.  Re-``exec``ing the source string on every tool
    # call used to dominate the per-call cost.
    var sys = Python.import_module("sys")
    var b = Python.import_module("builtins")
    var slot = PythonObject("_nova_toolkit_ns")
    if Int(py=Python.int(b.hasattr(sys, slot))) != 0:
        return b.getattr(sys, slot)
    var code = String(
        "import glob as _glob, json, os, re, subprocess, urllib.request\n"
        "\n"
        "def _safe(root, path):\n"
        "    # resolve + confinement: every file-touching tool goes through this\n"
        "    p = os.path.realpath(path if os.path.isabs(path) else os.path.join(root, path))\n"
        "    r = os.path.realpath(root or '/')\n"
        "    if r != '/' and not (p == r or p.startswith(r + os.sep)):\n"
        "        raise PermissionError('path escapes workspace root: ' + path)\n"
        "    return p\n"
        "\n"
        "def read_file(root, args):\n"
        "    p = _safe(root, args.get('path', ''))\n"
        "    with open(p, 'r', encoding='utf-8') as f:\n"
        "        return f.read()\n"
        "\n"
        "def write_file(root, args):\n"
        "    p = _safe(root, args.get('path', ''))\n"
        "    os.makedirs(os.path.dirname(p), exist_ok=True)\n"
        "    with open(p, 'w', encoding='utf-8') as f:\n"
        "        f.write(args.get('content', ''))\n"
        "    return 'ok: wrote ' + p\n"
        "\n"
        "def glob(root, args):\n"
        "    base = os.path.realpath(root or '.')\n"
        "    pat = args.get('pattern', '')\n"
        "    full = os.path.join(base, pat)\n"
        "    hits = sorted(_glob.glob(full, recursive=True))\n"
        "    rel = []\n"
        "    for h in hits:\n"
        "        if not os.path.isfile(h):\n"
        "            continue\n"
        "        # Every hit goes through the same fence as read/write: an\n"
        "        # absolute pattern or one with .. would otherwise enumerate\n"
        "        # outside the workspace.\n"
        "        _safe(root, h)\n"
        "        rel.append(os.path.relpath(h, base))\n"
        "    return '\\n'.join(rel) if rel else '(no matches)'\n"
        "\n"
        "def grep(root, args):\n"
        "    pat = re.compile(args.get('pattern', ''))\n"
        "    start = os.path.realpath(args.get('path') or root or '.')\n"
        "    rootr = os.path.realpath(root or '/')\n"
        "    if rootr != '/' and not (start == rootr or start.startswith(rootr + os.sep)):\n"
        "        raise PermissionError('path escapes workspace root: ' + args.get('path',''))\n"
        "    out = []\n"
        "    if os.path.isfile(start):\n"
        "        files = [start]\n"
        "    else:\n"
        "        files = [os.path.join(dp, fn) for dp, _, fns in os.walk(start)\n"
        "                 for fn in fns]\n"
        "    for f in files[:200]:\n"
        "        try:\n"
        "            # os.walk only guards the directory it starts from; a\n"
        "            # symlink inside the workspace can point anywhere.\n"
        "            _safe(root, f)\n"
        "            with open(f, 'r', encoding='utf-8', errors='replace') as fh:\n"
        "                for ln, line in enumerate(fh, 1):\n"
        "                    if pat.search(line):\n"
        "                        out.append('%s:%d: %s' % (os.path.relpath(f, rootr), ln, line.rstrip()))\n"
        "                        if len(out) >= 200:\n"
        "                            return '\\n'.join(out)\n"
        "        except PermissionError:\n"
        "            # PermissionError is an OSError subclass; without this it\n"
        "            # would be swallowed by the handler below.\n"
        "            raise\n"
        "        except OSError:\n"
        "            continue\n"
        "    return '\\n'.join(out) if out else '(no matches)'\n"
        "\n"
        "def bash(root, args):\n"
        "    r = subprocess.run(args.get('command', ''), shell=True, capture_output=True,\n"
        "                      text=True, timeout=30)\n"
        "    body = (r.stdout or '') + (r.stderr or '')\n"
        "    if r.returncode != 0:\n"
        "        return '[exit %d]\\n%s' % (r.returncode, body[:32768])\n"
        "    return body[:32768] or '(empty output)'\n"
        "\n"
        "def web_fetch(root, args):\n"
        "    url = args.get('url', '')\n"
        "    if not (url.startswith('http://') or url.startswith('https://')):\n"
        "        raise ValueError('only http(s) URLs are allowed')\n"
        "    req = urllib.request.Request(url, headers={'User-Agent': 'nova-agent/0.5'})\n"
        "    with urllib.request.urlopen(req, timeout=3) as resp:\n"
        "        body = resp.read(65536).decode('utf-8', errors='replace')\n"
        "    return body[:65536]\n"
        "\n"
        "TOOLS = {\n"
        "    'read_file': read_file, 'write_file': write_file, 'glob': glob,\n"
        "    'grep': grep, 'bash': bash, 'web_fetch': web_fetch,\n"
        "}\n"
    )
    var ns = Python.dict()
    _ = b.exec(code, ns)
    _ = b.setattr(sys, slot, ns)
    return ns


def invoke_builtin(name: String, arguments: String, root: String) raises -> String:
    """Run built-in tool *name* with JSON *arguments* confined to *root*.

    Raises when the tool name is unknown or the underlying operation fails
    (e.g. missing file, permission escape, network error).
    """
    var ns = _toolkit_ns()
    var py_tools = ns["TOOLS"]
    var has = py_tools.__contains__(PythonObject(name))
    if Int(py=Python.int(has)) == 0:
        raise Error("Unknown built-in tool '" + name + "'")
    var py_json = Python.import_module("json")
    var args = py_json.loads(PythonObject(arguments))
    var py_fn = py_tools.__getitem__(PythonObject(name))
    var result = py_fn(PythonObject(root), args)
    return String(result)
