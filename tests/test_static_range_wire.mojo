"""Range, revalidation and HEAD answers — asserted on the socket, not in memory.

Every other static-file case in this suite runs against ``TestClient``, whose
seam sits *inside* the handler: it sees the ``Response`` the framework built,
not the bytes a client would actually receive. That hides exactly the class of
bug we shipped twice already — a status that is right while the framing around
it is wrong.

So this file drives a forked server over a real socket and reads replies back
off the wire. It locks three things the in-process view could not:

* a 206/304/416 carries the payload RFC 9110 says it carries — a slice, nothing,
  nothing — with a ``Content-Length`` that agrees with what travelled;
* HEAD answers with GET's headers and **no** payload (§9.3.2);
* compression never touches a response whose ``Content-Range`` describes the
  *uncompressed* representation — gzip would leave that header pointing at
  bytes that are no longer there.

The compression cases run through a hand-written 206 route on purpose: a static
mount never reaches the middleware chain today (``app_handler.mojo`` serves it
at step 0c, before the pipeline is built), so only a routed handler can prove
what the middleware does to a partial response.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.static import StaticFiles
from nova.middlewares import CompressionMiddleware
from nova.testing.check import check
from nova.testing.transport import TransportClient


comptime FIXTURE_DIR = "/tmp/nova_static_wire_test"
comptime FIXTURE_BODY = "0123456789"
comptime PART_BYTES = 200
comptime BIG_BYTES = 4096


# ── Cases ────────────────────────────────────────────────────────


def case_wire_206_carries_only_the_slice() raises:
    """A partial answer is the slice, labelled, with a length to match."""
    var client = _static_client()
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=0-4"))
    check(r.status == 206, "a satisfiable range is 206, got " + String(r.status))
    check(String(r.header("Content-Range")) == "bytes 0-4/10", "Content-Range names the slice")
    check(String(r.header("Content-Length")) == "5", "Content-Length agrees with the payload")
    check(String(r.text()) == "01234", "the slice and nothing else came back")
    client.close()


def case_wire_416_carries_no_payload() raises:
    """Past EOF is an empty body plus a range that says how much there is."""
    var client = _static_client()
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=50-60"))
    check(r.status == 416, "past EOF is 416, got " + String(r.status))
    check(String(r.header("Content-Range")) == "bytes */10", "Content-Range is */size")
    check(len(r.body) == 0, "no bytes travel with a 416")
    client.close()


def case_wire_304_travels_empty() raises:
    """A revalidation hit saves bandwidth — which means it really is empty."""
    var client = _static_client()
    var etag = String(client.request("GET", "/static/blob.txt").header("ETag"))
    var r = client.request("GET", "/static/blob.txt", List[UInt8](), _h("If-None-Match", etag))
    check(r.status == 304, "a matching validator is 304, got " + String(r.status))
    check(len(r.body) == 0, "no bytes travel with a 304")
    check(String(r.header("ETag")) == etag, "the validator comes back")
    client.close()


def case_head_answers_with_headers_only() raises:
    """RFC 9110 §9.3.2: same headers as GET, never a payload."""
    var client = _static_client()
    var head = client.request("HEAD", "/static/blob.txt")
    check(head.status == 200, "HEAD is answered like the GET")
    check(String(head.header("ETag")).byte_length() > 0, "with the same validator")
    check(String(head.header("Accept-Ranges")) == "bytes", "and the same range offer")
    check(len(head.body) == 0, "but carries no payload body")

    # KNOWN LIMITATION, and the reason this assertion reads backwards.
    # `StaticFiles` re-declares Content-Length *after* dropping the payload —
    # but the Flare reactor re-frames every reply from the body it is handed,
    # so what reaches the socket is `Content-Length: 0` where RFC 9110 asks
    # for the length the GET would have carried (10 here). This pins the
    # current behaviour so it cannot drift silently; when the reactor learns
    # to respect a Content-Length the handler already set, this line must
    # become `== "10"` and nothing else about HEAD changes.
    check(
        String(head.header("Content-Length")) == "0",
        "Content-Length is still reactor-derived, not the GET's length",
    )
    client.close()


def case_head_answers_range_headers_without_the_slice() raises:
    """HEAD is allowed to combine with Range; the reply still has no payload."""
    var client = _static_client()
    var head = client.request("HEAD", "/static/blob.txt", List[UInt8](), _h("Range", "bytes=0-4"))
    check(head.status == 206, "a ranged HEAD is still partial content")
    check(String(head.header("Content-Range")) == "bytes 0-4/10", "and says which slice")
    check(len(head.body) == 0, "while carrying no payload body")
    client.close()


def case_compression_leaves_content_range_alone() raises:
    """``Content-Range`` describes uncompressed bytes; gzip would break that."""
    var client = _gzip_client()
    var h = HeaderMap()
    h.set("Accept-Encoding", "gzip")
    h.set("Range", "bytes=0-99")
    var r = client.request("GET", "/part", List[UInt8](), h^)
    check(r.status == 206, "the route answers 206, got " + String(r.status))
    check(
        String(r.header("Content-Encoding")) == "",
        "no Content-Encoding is applied to a partial reply",
    )
    check(
        String(r.header("Content-Range")) == "bytes 0-199/" + String(PART_BYTES),
        "Content-Range still describes what it did before",
    )
    check(len(r.body) == PART_BYTES, "and the body is still the uncompressed representation")
    client.close()


def case_compression_still_compresses_a_plain_body() raises:
    """The guard above must not become 'compression stopped working'."""
    var client = _gzip_client()
    var r = client.request("GET", "/big", List[UInt8](), _h("Accept-Encoding", "gzip"))
    check(r.status == 200, "a plain GET is 200")
    check(String(r.header("Content-Encoding")) == "gzip", "and is compressed")
    check(len(r.body) < BIG_BYTES, "the payload really shrank")
    client.close()


# ── Routes under compression ─────────────────────────────────────


def _repeat(n: Int) raises -> Response:
    """A repeating ASCII body ``n`` bytes long."""
    var resp = Response(status=200, reason="OK")
    var body = List[UInt8]()
    for i in range(n):
        body.append(UInt8(97 + (i % 26)))
    resp.headers.set("Content-Type", "text/plain; charset=utf-8")
    resp.body = body^
    return resp^


def _partial_route(req: NovaRequest) raises -> Response:
    """A hand-written 206 whose ``Content-Range`` means what it says."""
    var resp = _repeat(PART_BYTES)
    resp.status = 206
    resp.reason = String("Partial Content")
    resp.headers.set("Accept-Ranges", "bytes")
    resp.headers.set("Content-Range", "bytes 0-199/" + String(PART_BYTES))
    return resp^


def _big_route(req: NovaRequest) raises -> Response:
    """A 200 whose body is comfortably over the compression floor."""
    return _repeat(BIG_BYTES)


# ── Small helpers ────────────────────────────────────────────────


def _write_fixture() raises:
    """Ten bytes on disk; nothing here depends on their meaning."""
    var mkdir = Python.evaluate(
        "lambda p: __import__('os').makedirs(p, exist_ok=True)"
    )
    _ = mkdir(PythonObject(FIXTURE_DIR))
    var write = Python.evaluate("lambda p, c: open(p, 'w').write(c)")
    _ = write(PythonObject(FIXTURE_DIR + "/blob.txt"), PythonObject(FIXTURE_BODY))


def _static_client() raises -> TransportClient:
    """A forked server whose only feature is one static mount."""
    _write_fixture()
    var app = Nova()
    app.mount_static("/static", StaticFiles(FIXTURE_DIR))
    return TransportClient.from_app(app)


def _gzip_client() raises -> TransportClient:
    """A forked server that compresses everything it can reach.

    The floor is 32 bytes so the cases stay readable; brotli is off so the
    expected ``Content-Encoding`` is unambiguous.
    """
    var app = Nova()
    app.get("/part", _partial_route)
    app.get("/big", _big_route)
    var comp = CompressionMiddleware(32, 6, 5, False, True)
    app.add_middleware(comp.install())
    return TransportClient.from_app(app)


def _h(name: String, value: String) raises -> HeaderMap:
    """A one-header request map."""
    var h = HeaderMap()
    h.set(name, value)
    return h^


# ── Runner ───────────────────────────────────────────────────────


def main() raises:
    case_wire_206_carries_only_the_slice()
    case_wire_416_carries_no_payload()
    case_wire_304_travels_empty()
    case_head_answers_with_headers_only()
    case_head_answers_range_headers_without_the_slice()
    case_compression_leaves_content_range_alone()
    case_compression_still_compresses_a_plain_body()
    print("=== static range + HEAD on the wire: 7 cases passed ===")
