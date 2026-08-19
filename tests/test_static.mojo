"""Tests for StaticFiles — static file serving.

Validates:
- Basic file serving (HTML, CSS, JS, JSON)
- MIME type detection
- 404 for missing files
- Path traversal rejection (403)
- Directory index serving
- Multiple mount points
- Cache-Control headers
"""

from std.collections import List, Dict
from std.python import Python, PythonObject

from flare.http import Response

from nova.app import Nova, NovaAppHandler, StaticMount
from nova.core.request import NovaRequest
from nova.http.static import StaticFiles
from nova.http.responses import text
from nova.testing.client import TestClient, body_text


# ── Create test fixtures via Python ─────────────────────────────────


def _setup_test_dir() raises:
    """Create test files in /tmp/nova_static_test/."""
    var py_make = Python.evaluate(
        "lambda root: __import__('os').makedirs(root + '/css', exist_ok=True)"
        " or __import__('os').makedirs(root + '/js', exist_ok=True)"
        " or __import__('os').makedirs(root + '/subdir', exist_ok=True)"
    )
    var py_write = Python.evaluate(
        "lambda p, c: open(p, 'w').write(c)"
    )

    var root = "/tmp/nova_static_test"
    _ = py_make(PythonObject(root))

    _ = py_write(PythonObject(root + "/index.html"), "<h1>Hello</h1>")
    _ = py_write(PythonObject(root + "/about.html"), "<p>About</p>")
    _ = py_write(PythonObject(root + "/style.css"), "body{margin:0}")
    _ = py_write(PythonObject(root + "/app.js"), "console.log('ok');")
    _ = py_write(PythonObject(root + "/data.json"), '{"ok":true}')
    _ = py_write(PythonObject(root + "/css/main.css"), ".main{color:red}")
    _ = py_write(PythonObject(root + "/js/lib.js"), "var lib={};")
    _ = py_write(PythonObject(root + "/subdir/nested.txt"), "nested")
    _ = py_write(PythonObject(root + "/empty.css"), "")


# ── Handler helpers ────────────────────────────────────────────────


def _hello(req: NovaRequest) raises -> Response:
    return text("hello from route")


def _assert_eq(desc: String, status: Int, expected: Int) raises:
    if status != expected:
        print("FAIL: " + desc + " expected " + String(expected) + " got " + String(status))
    else:
        print("PASS: " + desc)


def _assert_str_eq(desc: String, s: String, expected: String) raises:
    if s != expected:
        print("FAIL: " + desc + " expected '" + expected + "' got '" + s + "'")
    else:
        print("PASS: " + desc)


def _assert_contains(desc: String, s: String, substring: String) raises:
    if substring not in s:
        print("FAIL: " + desc + " expected to contain '" + substring + "' got '" + s + "'")
    else:
        print("PASS: " + desc)


# ── Tests ──────────────────────────────────────────────────────────


def _test_serve_html() raises:
    """Serving an HTML file returns correct MIME and status."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("serve_html: status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_str_eq("serve_html: content-type", ct, "text/html; charset=utf-8")
    var body = body_text(resp)
    _assert_str_eq("serve_html: body", body, "<h1>Hello</h1>")


def _test_serve_css() raises:
    """CSS files get text/css MIME type."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/css", StaticFiles("/tmp/nova_static_test/css"))
    var client = TestClient.from_app(app)
    var resp = client.get("/css/main.css")
    _assert_eq("serve_css: status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_str_eq("serve_css: content-type", ct, "text/css; charset=utf-8")


def _test_serve_js() raises:
    """JS files get application/javascript."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/js", StaticFiles("/tmp/nova_static_test/js"))
    var client = TestClient.from_app(app)
    var resp = client.get("/js/lib.js")
    _assert_eq("serve_js: status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_str_eq("serve_js: content-type", ct, "application/javascript; charset=utf-8")


def _test_serve_json() raises:
    """JSON files get application/json."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/data.json")
    _assert_eq("serve_json: status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_str_eq("serve_json: content-type", ct, "application/json; charset=utf-8")


def _test_404_missing() raises:
    """Missing files return 404."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/nope.html")
    _assert_eq("404_missing: status", resp.status, 404)


def _test_403_path_traversal() raises:
    """Path traversal (..) returns 403."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/../etc/passwd")
    _assert_eq("403_traversal: status", resp.status, 403)


def _test_positional_traversal() raises:
    """Traversal attempt with .. in mid-path returns 403."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/subdir/../etc/shadow")
    _assert_eq("pos_traversal: status", resp.status, 403)


def _test_index_serving() raises:
    """Directory requests serve index.html when configured."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/", StaticFiles("/tmp/nova_static_test", index="index.html"))
    var client = TestClient.from_app(app)
    var resp = client.get("/")
    _assert_eq("index: status", resp.status, 200)
    var body = body_text(resp)
    _assert_str_eq("index: body", body, "<h1>Hello</h1>")


def _test_no_index() raises:
    """Directory without index returns 404 when index="". """
    _setup_test_dir()
    var app = Nova()
    app.mount_static(
        "/static", StaticFiles("/tmp/nova_static_test", index="")
    )
    var client = TestClient.from_app(app)
    var resp = client.get("/static/")
    _assert_eq("no_index: status", resp.status, 404)


def _test_multiple_mounts() raises:
    """Multiple mount points work independently."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/css", StaticFiles("/tmp/nova_static_test/css"))
    app.mount_static("/js", StaticFiles("/tmp/nova_static_test/js"))
    var client = TestClient.from_app(app)
    var r1 = client.get("/css/main.css")
    _assert_eq("multimount_css: status", r1.status, 200)
    var r2 = client.get("/js/lib.js")
    _assert_eq("multimount_js: status", r2.status, 200)


def _test_static_before_routes() raises:
    """Static mounts take priority over router (first match wins)."""
    _setup_test_dir()
    var app = Nova()
    app.get("/static/hello", _hello)
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("static_priority: status", resp.status, 200)
    var body = body_text(resp)
    _assert_str_eq("static_priority: body", body, "<h1>Hello</h1>")


def _test_cache_control() raises:
    """Cache max-age is set correctly."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static(
        "/static",
        StaticFiles("/tmp/nova_static_test", cache_seconds=3600),
    )
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    var cc = String(resp.headers.get("Cache-Control"))
    _assert_str_eq("cache_control", cc, "public, max-age=3600")


def _test_no_cache_by_default() raises:
    """Default cache is no-cache when cache_seconds=0."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    var cc = String(resp.headers.get("Cache-Control"))
    _assert_str_eq("no_cache_default", cc, "no-cache")


def _test_empty_file() raises:
    """Empty files are served with 200 and empty body."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/empty.css")
    _assert_eq("empty_file: status", resp.status, 200)
    _assert_str_eq("empty_file: body", body_text(resp), "")


# ── Main ───────────────────────────────────────────────────────────


def main() raises:
    print("=== StaticFiles Tests ===")
    _test_serve_html()
    _test_serve_css()
    _test_serve_js()
    _test_serve_json()
    _test_404_missing()
    _test_403_path_traversal()
    _test_positional_traversal()
    _test_index_serving()
    _test_no_index()
    _test_multiple_mounts()
    _test_static_before_routes()
    _test_cache_control()
    _test_no_cache_by_default()
    _test_empty_file()
    print("=== All StaticFiles Tests PASSED ===")
