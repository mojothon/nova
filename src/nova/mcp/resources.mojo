"""Built-in MCP resource providers for Nova.

Convenience handlers that expose common data sources as MCP resources
without writing a custom Python callable:

- ``file://`` — read a file from a fixed root directory (path-escape
  safe: realpath checks prevent ``../`` traversal outside the root).
- ``sqlite://?table=NAME`` — dump every row of a SQLite table as JSON.
- ``http(s)://`` — fetch a URL body as text.

Each provider is a factory returning a Python callable with the MCP
resource-handler contract (``def handler(params) -> list[dict]``), so
it plugs straight into ``McpServer.register_resource()``.

Quick start::

    var server = McpServer(McpServerInfo("Data", "1.0"),
                           McpServerCapabilities(resources=True))
    register_builtin_resources(
        server, file_root="/var/lib/nova", sqlite_db="/var/lib/nova/data.db")
    mcp_init_server(server^)

This registers template resources ``file://`` and ``sqlite://`` (and
``http://``) whose read URIs resolve by prefix — e.g. ``resources/read``
with ``uri: "file:///readme.md"`` resolves to the file provider.
"""

from std.python import Python, PythonObject

from nova.mcp.types import McpResource
from nova.mcp.server import McpServer


# ══════════════════════════════════════════════════════════════════════════════
# Provider factories
# ══════════════════════════════════════════════════════════════════════════════


def _exec_provider(code: String, config: PythonObject) raises -> PythonObject:
    """Compile a multi-line Python function named ``_handler`` and return it.

    *config* is a Python dict whose keys are visible as globals to the
    compiled function (used to inject root/db/timeout settings).
    """
    _ = Python.evaluate("lambda n, c: exec(c, n)")(config, PythonObject(code))
    return Python.evaluate("lambda n: n['_handler']")(config)


def file_resource_handler(root: String) raises -> PythonObject:
    """Build a resource handler that serves files under *root*.

    The handler reads ``params["uri"]`` (a ``file://`` URI), resolves the
    relative path against *root*, and rejects any path that escapes the
    root (realpath prefix check).  Returns a single text content block.
    """
    var cfg = Python.dict()
    var set_kv = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
    set_kv(cfg, PythonObject("_root"), PythonObject(root))

    var code = String(
        "def _handler(params):\n"
        "    import os\n"
        "    uri = params.get('uri', '')\n"
        "    if not uri.startswith('file://'):\n"
        "        raise ValueError('expected file:// URI, got: ' + uri)\n"
        "    rel = uri[len('file://'):].lstrip('/')\n"
        "    if not rel:\n"
        "        raise ValueError('empty file path in URI')\n"
        "    root = os.path.realpath(_root)\n"
        "    p = os.path.realpath(os.path.join(root, rel))\n"
        "    if not (p == root or p.startswith(root + os.sep)):\n"
        "        raise ValueError('path escapes root: ' + p)\n"
        "    with open(p, 'r', encoding='utf-8', errors='replace') as f:\n"
        "        text = f.read()\n"
        "    return [{'uri': uri, 'mimeType': 'text/plain', 'text': text}]\n"
    )
    return _exec_provider(code, cfg)


def sqlite_resource_handler(db_path: String) raises -> PythonObject:
    """Build a resource handler that dumps SQLite tables as JSON.

    The handler reads ``params["uri"]`` of the form
    ``sqlite://?table=NAME``; *db_path* is the fixed database file.  The
    table name is validated against ``[A-Za-z0-9_]`` to prevent SQL
    injection, and rows are returned as one ``application/json`` content
    block (an array of row objects).
    """
    var cfg = Python.dict()
    var set_kv = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
    set_kv(cfg, PythonObject("_db"), PythonObject(db_path))

    var code = String(
        "def _handler(params):\n"
        "    import sqlite3, json\n"
        "    uri = params.get('uri', '')\n"
        "    if not uri.startswith('sqlite://'):\n"
        "        raise ValueError('expected sqlite:// URI, got: ' + uri)\n"
        "    qs = uri[len('sqlite://'):].lstrip('?').lstrip('/')\n"
        "    table = ''\n"
        "    for part in qs.split('&'):\n"
        "        if part.startswith('table='):\n"
        "            table = part[len('table='):]\n"
        "    if not table:\n"
        "        raise ValueError('sqlite:// URI must include ?table=NAME')\n"
        "    if not all(c.isalnum() or c == '_' for c in table):\n"
        "        raise ValueError('invalid table name: ' + table)\n"
        "    conn = sqlite3.connect(_db)\n"
        "    conn.row_factory = sqlite3.Row\n"
        "    try:\n"
        "        rows = [dict(r) for r in conn.execute('SELECT * FROM ' + table)]\n"
        "    finally:\n"
        "        conn.close()\n"
        "    text = json.dumps(rows, ensure_ascii=False)\n"
        "    return [{'uri': uri, 'mimeType': 'application/json', 'text': text}]\n"
    )
    return _exec_provider(code, cfg)


def http_resource_handler(timeout_ms: Int = 10000) raises -> PythonObject:
    """Build a resource handler that fetches URLs as text.

    The handler reads ``params["uri"]`` (``http://`` or ``https://``),
    fetches it with a bounded timeout, and returns the body decoded as
    UTF-8 (with replacement).  The response ``Content-Type`` is used as
    the MIME type.
    """
    var cfg = Python.dict()
    var set_kv = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
    var timeout_s = Float64(timeout_ms) / 1000.0
    set_kv(cfg, PythonObject("_timeout"), PythonObject(timeout_s))

    var code = String(
        "def _handler(params):\n"
        "    import urllib.request\n"
        "    uri = params.get('uri', '')\n"
        "    if not (uri.startswith('http://') or uri.startswith('https://')):\n"
        "        raise ValueError('expected http(s):// URI, got: ' + uri)\n"
        "    with urllib.request.urlopen(uri, timeout=_timeout) as resp:\n"
        "        data = resp.read()\n"
        "        ctype = resp.headers.get('Content-Type', 'text/plain')\n"
        "        ctype = ctype.split(';')[0].strip()\n"
        "    text = data.decode('utf-8', errors='replace')\n"
        "    return [{'uri': uri, 'mimeType': ctype, 'text': text}]\n"
    )
    return _exec_provider(code, cfg)


# ══════════════════════════════════════════════════════════════════════════════
# One-shot registration
# ══════════════════════════════════════════════════════════════════════════════


def register_builtin_resources(
    mut server: McpServer,
    file_root: String = "",
    sqlite_db: String = "",
    enable_http: Bool = True,
    http_timeout_ms: Int = 10000,
) raises:
    """Register the built-in resource providers on *server*.

    Providers are registered as prefix template resources (``file://``,
    ``sqlite://``, ``http://``) so any ``resources/read`` URI with that
    scheme resolves to the matching provider.

    Args:
        server: The McpServer to extend (mutated in place).
        file_root: Non-empty enables the file provider, rooted here.
        sqlite_db: Non-empty enables the SQLite provider, fixed db file.
        enable_http: Enables the HTTP fetch provider (default True).
        http_timeout_ms: Timeout for the HTTP provider.
    """
    if file_root != "":
        server.register_resource(
            McpResource(
                uri="file://",
                name="File system",
                description="Files under " + file_root,
                mime_type="text/plain",
                handler_name="builtin.file",
            ),
            file_resource_handler(file_root),
        )
    if sqlite_db != "":
        server.register_resource(
            McpResource(
                uri="sqlite://",
                name="SQLite database",
                description="Tables in " + sqlite_db,
                mime_type="application/json",
                handler_name="builtin.sqlite",
            ),
            sqlite_resource_handler(sqlite_db),
        )
    if enable_http:
        # Two prefix templates so both http:// and https:// URIs resolve
        # (a read URI does not start with the other scheme's prefix).
        server.register_resource(
            McpResource(
                uri="http://",
                name="HTTP fetch",
                description="Fetch an http:// URL body",
                mime_type="text/plain",
                handler_name="builtin.http",
            ),
            http_resource_handler(http_timeout_ms),
        )
        server.register_resource(
            McpResource(
                uri="https://",
                name="HTTPS fetch",
                description="Fetch an https:// URL body",
                mime_type="text/plain",
                handler_name="builtin.http",
            ),
            http_resource_handler(http_timeout_ms),
        )
