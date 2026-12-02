"""Tests for StaticFiles — static file serving.

Validates:
- Basic file serving (HTML, CSS, JS, JSON)
- MIME type detection
- 404 for missing files
- Path traversal rejection (403)
- Directory index serving
- Multiple mount points
- Cache-Control headers
- What a request costs: a Range is read at its own offset, a 206 still
  validates the whole representation, ``etag="size"`` answers from one
  stat, and a 416 buys no validator at all
- The mount is the *core of the onion*: middleware sees the static
  response and may answer before the file is read
"""

from std.collections import List, Dict
from std.python import Python, PythonObject

from nova.http import HeaderMap, Response

from nova.app import Nova, NovaAppHandler, StaticMount
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http.negotiation import ContentHash
from nova.http.static import (
    StaticFiles,
    _mime_type,
    _path_ext,
    _path_join,
    _read_span_hashing,
    _with_last_modified,
)
from nova.http.responses import text
from nova.middlewares import CompressionMiddleware
from nova.testing.client import TestClient, body_text
from nova.testing.check import check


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


# ── Middleware helpers ─────────────────────────────────────────────
#
# A static mount is the core of the onion, not a side branch in front
# of it. These three say what that means in practice: the response
# comes back out through the chain, the chain may answer before the
# file is opened, and ``middleware=False`` opts out of all of it.


def _tag_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Stamps the response on its way back out."""
    var resp = pipeline.next(req^)
    resp.headers.set("X-Static-Mw", "yes")
    return resp^


def _deny_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Answers without ever reaching the core — a gate on a directory."""
    return Response(status=401, reason="Unauthorized")


def _write_big_file() raises:
    """A 4096-byte, highly compressible file — the size the issue used."""
    var py_big = Python.evaluate("lambda p: open(p, 'w').write('a' * 4096)")
    _ = py_big(PythonObject("/tmp/nova_static_test/big.txt"))


def _date_index_html(seconds: Int) raises:
    """Give ``index.html`` a known modification time — 14 bytes, 1e9 epoch.

    The date is *set*, not read back from the clock: a test that compared
    the file's mtime against the file's mtime would pass even if the
    server were reading a different file's date, or none at all.
    """
    var py_utime = Python.evaluate(
        "lambda p, t: __import__('os').utime(p, (t, t))"
    )
    _ = py_utime(PythonObject("/tmp/nova_static_test/index.html"), PythonObject(seconds))


def _write_pattern_file() raises:
    """4096 printable bytes with no period short enough to alias a slice.

    This started life as ``0123456789`` repeating, which looked identifiable
    and was not: a slice at offset 1000 is the same ten bytes as a slice at
    offset 0, so a mount that read from the wrong place passed every
    assertion below. The mutation run is what caught it. Multiply-mixed so
    that a mis-seek lands on different bytes.
    """
    var py_pat = Python.evaluate(
        "lambda p: open(p, 'w').write(''.join(chr(33 + (i * 2654435761 %"
        " 4294967296 >> 15) % 90) for i in range(4096)))"
    )
    _ = py_pat(PythonObject("/tmp/nova_static_test/pattern.txt"))


def _h(name: String, value: String) raises -> HeaderMap:
    """A one-header request map."""
    var h = HeaderMap()
    h.set(name, value)
    return h^


def _h2(
    name: String, value: String, name2: String, value2: String
) raises -> HeaderMap:
    """A two-header request map — for the cases where both conditionals
    are sent and the order between them must not matter."""
    var h = HeaderMap()
    h.set(name, value)
    h.set(name2, value2)
    return h^


def _assert_eq(desc: String, status: Int, expected: Int) raises:
    check(status == expected, desc + " expected " + String(expected) + " got " + String(status))
    print("PASS: " + desc)


def _test_mime_table_and_path_ext() raises:
    """The 28-entry type table and the extension extractor are pure
    value functions — pin the branches a wrong Content-Type would
    travel: charset-bearing text, charset-less binaries, fonts, and
    the fallback; plus lowercase folding and the no-dot / trailing-
    dot edge shapes of the extractor."""
    _assert_str_eq(
        "html keeps charset", _mime_type("html"), "text/html; charset=utf-8",
    )
    _assert_str_eq(
        "mjs shares js", _mime_type("mjs"), "application/javascript; charset=utf-8",
    )
    _assert_str_eq(
        "svg is xml-family", _mime_type("svg"), "image/svg+xml",
    )
    _assert_str_eq(
        "woff2 without charset", _mime_type("woff2"), "font/woff2",
    )
    _assert_str_eq(
        "wasm has its own type", _mime_type("wasm"), "application/wasm",
    )
    _assert_str_eq(
        "unknown ext falls back", _mime_type("xyz"), "application/octet-stream",
    )
    _assert_str_eq(
        "xml maps exactly", _mime_type("xml"), "application/xml; charset=utf-8",
    )
    _assert_str_eq(
        "txt maps exactly", _mime_type("txt"), "text/plain; charset=utf-8",
    )
    _assert_str_eq(
        "csv maps exactly", _mime_type("csv"), "text/csv; charset=utf-8",
    )
    _assert_str_eq(
        "png maps exactly", _mime_type("png"), "image/png",
    )
    _assert_str_eq(
        "jpg maps exactly", _mime_type("jpg"), "image/jpeg",
    )
    _assert_str_eq(
        "jpeg maps exactly", _mime_type("jpeg"), "image/jpeg",
    )
    _assert_str_eq(
        "gif maps exactly", _mime_type("gif"), "image/gif",
    )
    _assert_str_eq(
        "ico maps exactly", _mime_type("ico"), "image/x-icon",
    )
    _assert_str_eq(
        "webp maps exactly", _mime_type("webp"), "image/webp",
    )
    _assert_str_eq(
        "woff maps exactly", _mime_type("woff"), "font/woff",
    )
    _assert_str_eq(
        "ttf maps exactly", _mime_type("ttf"), "font/ttf",
    )
    _assert_str_eq(
        "eot maps exactly", _mime_type("eot"), "application/vnd.ms-fontobject",
    )
    _assert_str_eq(
        "otf maps exactly", _mime_type("otf"), "font/otf",
    )
    _assert_str_eq(
        "mp3 maps exactly", _mime_type("mp3"), "audio/mpeg",
    )
    _assert_str_eq(
        "mp4 maps exactly", _mime_type("mp4"), "video/mp4",
    )
    _assert_str_eq(
        "webm maps exactly", _mime_type("webm"), "video/webm",
    )
    _assert_str_eq(
        "ogg maps exactly", _mime_type("ogg"), "audio/ogg",
    )
    _assert_str_eq(
        "wav maps exactly", _mime_type("wav"), "audio/wav",
    )
    _assert_str_eq(
        "pdf maps exactly", _mime_type("pdf"), "application/pdf",
    )
    _assert_str_eq(
        "zip maps exactly", _mime_type("zip"), "application/zip",
    )
    _assert_str_eq(
        "gz maps exactly", _mime_type("gz"), "application/gzip",
    )
    _assert_str_eq(
        "tar maps exactly", _mime_type("tar"), "application/x-tar",
    )
    _assert_str_eq("empty ext falls back", _mime_type(""), "application/octet-stream")
    _assert_str_eq("ext folds to lowercase", _path_ext("README.TXT"), "txt")
    _assert_str_eq("multi-dot uses the last", _path_ext("a.b.c/json.JSON"), "json")
    _assert_str_eq("no dot is empty", _path_ext("noext"), "")
    _assert_str_eq("trailing dot is empty", _path_ext("file."), "")
    _assert_str_eq("leading-A ext folds", _path_ext("x.A"), "a")
    _assert_str_eq("dotfile ext still folds", _path_ext(".hidden"), "hidden")


def _assert_str_eq(desc: String, s: String, expected: String) raises:
    check(s == expected, desc + " expected '" + expected + "' got '" + s + "'")
    print("PASS: " + desc)




def _assert_true(cond: Bool, desc: String) raises:
    check(cond, desc)
    print("PASS: " + desc)

def _assert_contains(desc: String, s: String, substring: String) raises:
    check(substring in s, desc + " expected to contain '" + substring + "' got '" + s + "'")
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


def _test_status_reason_pins() raises:
    """The reason phrases travel verbatim on every error and
    conditional reply (auto-str pins)."""
    _setup_test_dir()
    _write_pattern_file()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)

    var r403 = client.get("/static/../etc/passwd")
    _assert_str_eq(
        "403 reason", r403.reason, "Forbidden",
    )

    var r404 = client.get("/static/no-such-file.txt")
    _assert_str_eq(
        "404 reason (missing file)", r404.reason, "Not Found",
    )
    var r404b = client.get("/static/missing-dir/nope.txt")
    _assert_str_eq(
        "404 reason (missing dir)", r404b.reason, "Not Found",
    )
    # a directory request with no index answers 404 from its own branch
    var py = Python.import_module("os")
    _ = py.makedirs("/tmp/nova_static_test/empty-dir", exist_ok=True)
    var r404c = client.get("/static/empty-dir/")
    _assert_str_eq(
        "404 reason (directory without index)", r404c.reason, "Not Found",
    )

    var r206 = client.get("/static/pattern.txt", _h("Range", "bytes=0-9"))
    _assert_str_eq(
        "206 reason", r206.reason, "Partial Content",
    )

    var r416 = client.get("/static/pattern.txt", _h("Range", "bytes=99999-"))
    _assert_str_eq(
        "416 reason", r416.reason, "Range Not Satisfiable",
    )

    var etag = String(client.get("/static/pattern.txt").headers.get("ETag"))
    var r304 = client.get("/static/pattern.txt", _h("If-None-Match", etag))
    _assert_str_eq(
        "304 reason", r304.reason, "Not Modified",
    )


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


def _test_static_runs_middleware() raises:
    """A static response comes back out through the chain."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    app.add_middleware(MiddlewareHandler(_tag_mw))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("static_middleware: status", resp.status, 200)
    _assert_str_eq(
        "static_middleware: the chain saw the response",
        String(resp.headers.get("X-Static-Mw")),
        "yes",
    )
    _assert_str_eq(
        "static_middleware: body unchanged", body_text(resp), "<h1>Hello</h1>"
    )


def _test_static_is_compressed() raises:
    """The control experiment: 4096 bytes on disk, threshold 32.

    Before the fix the file answered uncompressed while an identical
    route body shrank — the mount simply never met the middleware.
    """
    _setup_test_dir()
    _write_big_file()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var comp = CompressionMiddleware(32, 6, 5, False, True)
    app.add_middleware(comp.install())
    var client = TestClient.from_app(app)
    var resp = client.get("/static/big.txt", _h("Accept-Encoding", "gzip"))
    _assert_eq("static_compressed: status", resp.status, 200)
    _assert_str_eq(
        "static_compressed: 4096 bytes over a 32-byte floor is gzipped",
        String(resp.headers.get("Content-Encoding")),
        "gzip",
    )
    check(
        len(resp.body) < 4096,
        "static_compressed: the payload really shrank, got "
        + String(len(resp.body)) + " bytes",
    )


def _test_static_middleware_can_short_circuit() raises:
    """A gate on a directory answers before the file is opened."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    app.add_middleware(MiddlewareHandler(_deny_mw))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("static_short_circuit: status", resp.status, 401)
    check(
        String(body_text(resp)).find("Hello") < 0,
        "static_short_circuit: the file was never served",
    )


def _test_static_bypass_middleware() raises:
    """``middleware=False`` keeps the old direct path for hot mounts."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"), False)
    app.add_middleware(MiddlewareHandler(_tag_mw))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("static_bypass: status", resp.status, 200)
    _assert_str_eq(
        "static_bypass: the chain is not involved",
        String(resp.headers.get("X-Static-Mw")),
        "",
    )
    _assert_str_eq(
        "static_bypass: body unchanged", body_text(resp), "<h1>Hello</h1>"
    )


def _test_empty_file() raises:
    """Empty files are served with 200 and empty body."""
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/empty.css")
    _assert_eq("empty_file: status", resp.status, 200)
    _assert_str_eq("empty_file: body", body_text(resp), "")


def _test_range_is_read_at_its_own_offset() raises:
    """A slice of a 4096-byte file is the bytes that live at that offset.

    This is the case the old code could not fail: it read the whole file
    and sliced it, so an off-by-one in the offset had the entire file to
    work from and every assertion about the slice still passed. Reading
    at the offset has nowhere to hide.
    """
    _setup_test_dir()
    _write_pattern_file()
    var app = Nova()
    app.mount_static(
        "/static", StaticFiles("/tmp/nova_static_test", etag="size")
    )
    var client = TestClient.from_app(app)
    var whole = body_text(client.get("/static/pattern.txt"))
    _assert_eq("range_at_offset: the whole file", whole.byte_length(), 4096)

    # The fixture has to be position-dependent or nothing below means
    # anything: a file of one repeated character would pass at any offset.
    var head = client.get("/static/pattern.txt", _h("Range", "bytes=0-9"))
    check(
        body_text(head) != String(whole[byte=1000:1010]),
        "range_at_offset: the fixture really does differ by position",
    )

    var mid = client.get("/static/pattern.txt", _h("Range", "bytes=1000-1009"))
    _assert_eq("range_at_offset: status", mid.status, 206)
    _assert_str_eq(
        "range_at_offset: the middle slice is the bytes at 1000",
        body_text(mid),
        String(whole[byte=1000:1010]),
    )
    _assert_str_eq(
        "range_at_offset: it says where it came from",
        String(mid.headers.get("Content-Range")),
        "bytes 1000-1009/4096",
    )

    var tail = client.get("/static/pattern.txt", _h("Range", "bytes=-16"))
    _assert_eq("range_at_offset: suffix status", tail.status, 206)
    _assert_str_eq(
        "range_at_offset: the suffix form lands on the last 16 bytes",
        body_text(tail),
        String(whole[byte=4080:4096]),
    )


def _test_a_partial_answer_validates_the_whole_representation() raises:
    """The ETag on a 206 is the validator of the file, not of the slice.

    That is what makes ``If-Range`` possible, and it is the easiest thing
    to break while streaming: hash only the bytes you kept and every
    assertion about the slice still passes, while the validator quietly
    starts describing a different representation.
    """
    _setup_test_dir()
    _write_pattern_file()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var whole = body_text(client.get("/static/pattern.txt"))
    var whole_etag = String(
        client.get("/static/pattern.txt").headers.get("ETag")
    )
    var partial = client.get(
        "/static/pattern.txt", _h("Range", "bytes=1000-1009")
    )
    _assert_eq("partial_validator: status", partial.status, 206)
    _assert_str_eq(
        "partial_validator: the 206 carries the 200's validator",
        String(partial.headers.get("ETag")),
        whole_etag,
    )
    _assert_str_eq(
        "partial_validator: and the slice is still the right bytes",
        body_text(partial),
        String(whole[byte=1000:1010]),
    )


def _test_size_validator_is_weak_on_purpose() raises:
    """``etag="size"``: one stat instead of a pass over the bytes.

    The weakness is the deal, so it is visible in the header: ``W/"1000"``
    is 4096 in hex, and it cannot tell this file from any other 4096-byte
    file — including one rewritten in place. Cheap, and honest about it.
    """
    _setup_test_dir()
    _write_pattern_file()
    var app = Nova()
    app.mount_static(
        "/static", StaticFiles("/tmp/nova_static_test", etag="size")
    )
    var client = TestClient.from_app(app)
    var etag = String(client.get("/static/pattern.txt").headers.get("ETag"))
    _assert_str_eq("size_validator: a weak, size-only tag", etag, 'W/"1000"')

    var fresh = client.get("/static/pattern.txt", _h("If-None-Match", etag))
    _assert_eq("size_validator: a matching tag is 304", fresh.status, 304)

    var stale = client.get(
        "/static/pattern.txt", _h("If-None-Match", '"deadbeef"')
    )
    _assert_eq("size_validator: a different tag is 200", stale.status, 200)


def _test_416_carries_no_validator() raises:
    """A request for bytes that do not exist is answered from the size.

    Deliberate: it used to carry an ETag, which meant hashing the entire
    file to answer a request that asks for nothing — one cheap request,
    one full read. RFC 9110 §15.5.17 asks for a ``Content-Range`` here,
    not for a validator.
    """
    _setup_test_dir()
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html", _h("Range", "bytes=999-"))
    _assert_eq("416_validator: status", resp.status, 416)
    _assert_str_eq(
        "416_validator: it still reports the size",
        String(resp.headers.get("Content-Range")),
        "bytes */14",
    )
    _assert_str_eq(
        "416_validator: and no validator was bought",
        String(resp.headers.get("ETag")),
        "",
    )


def _test_last_modified_names_when_the_file_changed() raises:
    """``Last-Modified`` is the file's own date, in the one wire format.

    Everything about the string is pinned — weekday included — because a
    date that is one day off still parses, and a client would cache the
    wrong second. 1e9 is 2001-09-09T01:46:40Z, a Sunday.
    """
    _setup_test_dir()
    _date_index_html(1000000000)
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var resp = client.get("/static/index.html")
    _assert_eq("last_modified: status", resp.status, 200)
    _assert_str_eq(
        "last_modified: the file's date, as an IMF-fixdate",
        String(resp.headers.get("Last-Modified")),
        "Sun, 09 Sep 2001 01:46:40 GMT",
    )


def _test_if_modified_since_answers_304() raises:
    """The date axis: at or before the client's date means unchanged.

    The boundaries are the point. A date *equal* to the file's mtime is
    a 304 (not a 200), a date newer than the file is also a 304, and a
    date that is not a date is ignored rather than read as "always
    modified" — or as the epoch, which would call everything stale.
    """
    _setup_test_dir()
    _date_index_html(1000000000)
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)

    var same = client.get(
        "/static/index.html",
        _h("If-Modified-Since", "Sun, 09 Sep 2001 01:46:40 GMT"),
    )
    _assert_eq("ims: the client's date is exactly the file's", same.status, 304)

    var older = client.get(
        "/static/index.html",
        _h("If-Modified-Since", "Sat, 08 Sep 2001 00:00:00 GMT"),
    )
    _assert_eq("ims: an older date is 200", older.status, 200)

    var newer = client.get(
        "/static/index.html",
        _h("If-Modified-Since", "Mon, 10 Sep 2001 00:00:00 GMT"),
    )
    _assert_eq("ims: newer than the file is 304", newer.status, 304)

    var junk = client.get(
        "/static/index.html", _h("If-Modified-Since", "yesterday, roughly")
    )
    _assert_eq("ims: a date that is not a date is ignored", junk.status, 200)


def _test_date_axis_survives_the_onion() raises:
    """The date axis holds *with* middleware installed, not only beside it.

    A mount is reached by two different paths, split on whether any
    middleware is installed: with none, the mount gets the Flare request's
    own headers; with some, the onion core asks the ``NovaRequest`` header
    dict instead. So a header missing from that dict works on one path and
    is silently "" on the other — which is exactly how this axis spent
    months answering a full-body 200 for every conditional request under a
    middleware stack. Both directions are pinned, because a mount that
    answered 304 unconditionally would satisfy only one of them.
    """
    _setup_test_dir()
    _date_index_html(1000000000)
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    app.add_middleware(MiddlewareHandler(_tag_mw))
    var client = TestClient.from_app(app)

    var same = client.get(
        "/static/index.html",
        _h("If-Modified-Since", "Sun, 09 Sep 2001 01:46:40 GMT"),
    )
    _assert_eq(
        "ims_onion: the client's date is not older than the file's",
        same.status,
        304,
    )
    _assert_str_eq(
        "ims_onion: the 304 still comes back out through the chain",
        String(same.headers.get("X-Static-Mw")),
        "yes",
    )

    var stale = client.get(
        "/static/index.html",
        _h("If-Modified-Since", "Sat, 08 Sep 2001 00:00:00 GMT"),
    )
    _assert_eq(
        "ims_onion: an older date re-serves the body", stale.status, 200
    )
    check(
        len(stale.body) > 0,
        "ims_onion: the 200 carries the body, not just the status",
    )


def _test_etag_outranks_if_modified_since() raises:
    """RFC 9110 §13.2.2: when a client sends both, the ETag decides.

    The interesting direction is the one that looks like a bug report —
    a stale ETag plus a fresh date must be a **200**. Rescuing it with
    the date would answer 304 to a client whose cached copy is in fact
    not this representation.
    """
    _setup_test_dir()
    _date_index_html(1000000000)
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_static_test"))
    var client = TestClient.from_app(app)
    var etag = String(client.get("/static/index.html").headers.get("ETag"))

    var stale_tag_fresh_date = client.get(
        "/static/index.html",
        _h2(
            "If-None-Match",
            '"never-seen-this"',
            "If-Modified-Since",
            "Sun, 09 Sep 2001 01:46:40 GMT",
        ),
    )
    _assert_eq(
        "precedence: a stale ETag is not rescued by a fresh date",
        stale_tag_fresh_date.status,
        200,
    )

    var fresh_tag_old_date = client.get(
        "/static/index.html",
        _h2(
            "If-None-Match",
            etag,
            "If-Modified-Since",
            "Sat, 08 Sep 2001 00:00:00 GMT",
        ),
    )
    _assert_eq(
        "precedence: a matching ETag is 304 whatever the date says",
        fresh_tag_old_date.status,
        304,
    )


def _test_size_mtime_validator_sees_a_same_length_rewrite() raises:
    """``etag="size-mtime"``: one ``stat``, and it notices the rewrite
    that ``etag="size"`` cannot.

    Both mounts read the same single stat; the difference is whether the
    date goes into the validator. Rewriting four bytes with four other
    bytes and moving the clock is exactly the case that separates them,
    and it is pinned twice — the value itself, and the contrast with the
    size-only mount.
    """
    _setup_test_dir()
    var py_write = Python.evaluate("lambda p, c: open(p, 'w').write(c)")
    _ = py_write(PythonObject("/tmp/nova_static_test/four.txt"), "aaaa")
    _date_index_html(1000000000)
    var py_utime = Python.evaluate(
        "lambda p, t: __import__('os').utime(p, (t, t))"
    )
    _ = py_utime(PythonObject("/tmp/nova_static_test/four.txt"), PythonObject(1000000000))

    var app = Nova()
    app.mount_static(
        "/dated", StaticFiles("/tmp/nova_static_test", etag="size-mtime")
    )
    app.mount_static(
        "/sized", StaticFiles("/tmp/nova_static_test", etag="size")
    )
    var client = TestClient.from_app(app)

    var before = String(
        client.get("/dated/four.txt").headers.get("ETag")
    )
    _assert_str_eq(
        "size_mtime: size and date, both in the tag",
        before,
        'W/"4-de0b6b3a7640000"',
    )
    _assert_str_eq(
        "size_mtime: the size-only mount cannot see the date",
        String(client.get("/sized/four.txt").headers.get("ETag")),
        'W/"4"',
    )

    # Same length, same mount, later clock: the rewrite is visible here...
    _ = py_write(PythonObject("/tmp/nova_static_test/four.txt"), "bbbb")
    _ = py_utime(PythonObject("/tmp/nova_static_test/four.txt"), PythonObject(1500000000))
    var after = String(client.get("/dated/four.txt").headers.get("ETag"))
    check(
        after != before,
        "size_mtime: a same-length rewrite moves the validator",
    )
    # ...and invisible there, which is the trade that mount documents.
    _assert_str_eq(
        "size_mtime: the size-only mount still says nothing changed",
        String(client.get("/sized/four.txt").headers.get("ETag")),
        'W/"4"',
    )


# ── Main ───────────────────────────────────────────────────────────




def _test_auto_static_waves() raises:
    """Witnesses for the static.mojo auto-mutant classes.

    Sections: path joining (slash trims are conditional, so each
    side needs its own witness), extension folding endpoints, the
    zero-count keep window of the hashing span reader, and the
    Last-Modified stamping guards (epoch is a real date, and an
    unrepresentable one stays absent rather than empty).
    """
    _setup_test_dir()
    # -- _path_join: both slash-trim guards need both sides --
    _assert_str_eq(
        "join trims base slash", _path_join("base/", "rel"), "base/rel",
    )
    _assert_str_eq(
        "join keeps base without slash", _path_join("base", "rel"), "base/rel",
    )
    _assert_str_eq(
        "join trims rel slash", _path_join("b", "/rel"), "b/rel",
    )
    _assert_str_eq(
        "join keeps rel without slash", _path_join("b", "rel"), "b/rel",
    )
    _assert_str_eq("empty base returns rel", _path_join("", "x"), "x")
    _assert_str_eq("empty rel returns base", _path_join("a", ""), "a")

    # -- _path_ext folding: Z is the inclusive endpoint --
    _assert_str_eq("ext folds Z endpoint", _path_ext("x.Z"), "z")

    # -- _read_span_hashing: a zero-count window keeps nothing --
    var acc = ContentHash()
    var kept = _read_span_hashing(
        "/tmp/nova_static_test/index.html", 0, 0, True, acc
    )
    _assert_true(len(kept) == 0, "zero-count keep window retains nothing")

    # -- _with_last_modified: epoch stamps, out-of-range stays absent --
    var r0 = _with_last_modified(Response(200), 0)
    _assert_true(r0.headers.contains("Last-Modified"), "epoch mtime still stamps")
    var r1 = _with_last_modified(Response(200), 253402300800)
    _assert_true(
        not r1.headers.contains("Last-Modified"),
        "unrepresentable date stays absent, not empty",
    )


def _test_head_empty_body_and_edges() raises:
    """HEAD on an already-empty body must stay untouched."""
    var py = Python.import_module("os")
    _ = py.makedirs("/tmp/st_head/sub", exist_ok=True)
    with open("/tmp/st_head/sub/data.bin", "w") as f:
        _ = f.write("hello")
    _ = py.makedirs("/tmp/st_head/empty", exist_ok=True)
    with open("/tmp/st_head/empty/zero.txt", "w") as f:
        _ = f.write("")
    var sf = StaticFiles("/tmp/st_head", index="")

    # -- normal HEAD: body dropped, length kept --
    var r1 = sf.serve("/sub/data.bin", method="HEAD")
    _assert_true(r1.body.byte_length() == 0, "HEAD drops the body")
    _assert_true(
        r1.headers.contains("Content-Length") and r1.headers.get("Content-Length") == "5",
        "HEAD advertises the original length",
    )

    # -- HEAD on an empty file: guard must not fire --
    var r2 = sf.serve("/empty/zero.txt", method="HEAD")
    _assert_true(r2.status == 200, "empty-file HEAD is 200")
    _assert_true(r2.status == 200, "empty-file HEAD is 200")
    _assert_true(
        r2.body.byte_length() == 0,
        "empty-file HEAD has no body",
    )
def main() raises:
    print("=== StaticFiles Tests ===")
    _test_mime_table_and_path_ext()
    _test_auto_static_waves()
    _test_serve_html()
    _test_serve_css()
    _test_serve_js()
    _test_serve_json()
    _test_404_missing()
    _test_status_reason_pins()
    _test_403_path_traversal()
    _test_positional_traversal()
    _test_index_serving()
    _test_no_index()
    _test_multiple_mounts()
    _test_static_before_routes()
    _test_cache_control()
    _test_no_cache_by_default()
    _test_empty_file()
    _test_head_empty_body_and_edges()
    _test_range_is_read_at_its_own_offset()
    _test_a_partial_answer_validates_the_whole_representation()
    _test_size_validator_is_weak_on_purpose()
    _test_416_carries_no_validator()
    _test_last_modified_names_when_the_file_changed()
    _test_if_modified_since_answers_304()
    _test_date_axis_survives_the_onion()
    _test_etag_outranks_if_modified_since()
    _test_size_mtime_validator_sees_a_same_length_rewrite()
    _test_static_runs_middleware()
    _test_static_is_compressed()
    _test_static_middleware_can_short_circuit()
    _test_static_bypass_middleware()
    print("=== All StaticFiles Tests PASSED ===")
