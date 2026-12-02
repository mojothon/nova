"""Compression middleware — what it compresses, and what it must not touch.

``Content-Range`` names bytes of the *uncompressed* representation. Gzipping
a 206 leaves that header pointing at bytes that are no longer on the wire, so
a client that trusts it decodes a gzip stream as the slice it asked for. That
is the bug this file exists to keep dead: the middleware skips a response that
carries ``Content-Range``, and skips on the status as well — a partial reply
that forgot its ``Content-Range`` is still a partial reply.

The bodyless statuses are here for the same reason. ``1xx``/``204``/``304``
are defined to carry no payload, and with ``min_size_bytes`` set to zero the
size guard no longer stands between them and the encoder — gzipping nothing
produces a 20-byte stream, which turns an honest 204 into a lying one.

These run through ``TestClient``: the question is what the middleware does to
a ``Response``, and that is decided before any socket is involved. What the
wire does with the result belongs to ``test_static_range_wire.mojo``.

One case is about *which* configuration a running middleware reads. Every
middleware used to stash its config in a single ``sys`` slot named after its
own type, so a second instance silently retuned the first — last install wins,
process-wide. ``case_two_apps_keep_their_own_config`` pins that down: two
apps in one process, two thresholds, each answer its own.
"""

from std.collections import List

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.middlewares import CompressionMiddleware
from nova.middlewares.compression import negotiate_encoding
from nova.testing.check import check
from nova.testing.client import TestClient


comptime BIG_BYTES = 4096
comptime PART_BYTES = 200


# ── Cases ────────────────────────────────────────────────────────


def case_compresses_a_plain_body() raises:
    """A big, unlabelled body is what the middleware is for."""
    var app = Nova()
    app.get("/big", _repeat_route)
    app.add_middleware(_install(32, False))
    var client = TestClient.from_app(app)
    var r = client.get("/big", _h("Accept-Encoding", "gzip"))
    check(r.status == 200, "a plain GET is 200, got " + String(r.status))
    check(
        String(r.headers.get("Content-Encoding")) == "gzip",
        "and is announced as gzip",
    )
    check(len(r.body) < BIG_BYTES, "the payload really shrank")
    check(
        String(r.headers.get("Content-Length")) == String(len(r.body)),
        "Content-Length was rewritten to match what is now on the wire",
    )
    check(
        String(r.headers.get("Vary")).find("Accept-Encoding") >= 0,
        "and caches are told the answer depends on the request",
    )


def case_leaves_small_bodies_alone() raises:
    """Below the floor, compressing costs more than it saves."""
    var app = Nova()
    app.get("/small", _small_route)
    app.add_middleware(_install(1024, False))
    var client = TestClient.from_app(app)
    var r = client.get("/small", _h("Accept-Encoding", "gzip"))
    check(
        String(r.headers.get("Content-Encoding")) == "",
        "a body under the floor is not encoded",
    )
    check(len(r.body) == 10, "and arrives byte for byte")


def case_leaves_an_already_encoded_body_alone() raises:
    """A second pass would hand the client a stream it cannot decode."""
    var app = Nova()
    app.get("/pre", _precompressed_route)
    app.add_middleware(_install(32, False))
    var client = TestClient.from_app(app)
    var r = client.get("/pre", _h("Accept-Encoding", "gzip"))
    check(
        String(r.headers.get("Content-Encoding")) == "gzip",
        "the declared encoding is left as it was",
    )
    check(len(r.body) == BIG_BYTES, "and the body is not compressed twice")


def case_same_q_tiebreaks() raises:
    """Equal quality values have stable winners."""
    check(
        negotiate_encoding("gzip;q=1.0, br;q=1.0", True, True) == "br",
        "an equal-q br is not displaced by gzip (br was picked first)",
    )
    check(
        negotiate_encoding("identity;q=1.0, gzip;q=1.0", False, True) == "gzip",
        "an equal-q gzip displaces identity",
    )


def case_identity_encoding_sends_uncompressed() raises:
    """A client offering only identity gets the body as-is."""
    var app = Nova()
    app.get("/big", _repeat_route)
    app.add_middleware(_install(32, False))
    var client = TestClient.from_app(app)
    var r = client.get("/big", _h("Accept-Encoding", "identity"))
    check(
        String(r.headers.get("Content-Encoding")) == "",
        "identity means no Content-Encoding, got "
        + String(r.headers.get("Content-Encoding")),
    )
    check(len(r.body) == BIG_BYTES, "the body is byte-identical")


def case_leaves_a_206_alone() raises:
    """``Content-Range`` describes the uncompressed bytes; so must the body."""
    var app = Nova()
    app.get("/part", _partial_route)
    app.add_middleware(_install(32, False))
    var client = TestClient.from_app(app)
    var r = client.get("/part", _h("Accept-Encoding", "gzip"))
    check(r.status == 206, "the route answers 206, got " + String(r.status))
    check(
        String(r.headers.get("Content-Encoding")) == "",
        "but is not encoded: the range names uncompressed bytes",
    )
    check(
        String(r.headers.get("Content-Range")) == "bytes 0-199/" + String(PART_BYTES),
        "and Content-Range still describes what it did before",
    )
    check(len(r.body) == PART_BYTES, "the body is still the representation asked for")


def case_leaves_a_206_without_its_header_alone() raises:
    """A partial reply is a partial reply even when it forgets to say so."""
    var app = Nova()
    app.get("/bare", _bare_206_route)
    app.add_middleware(_install(32, False))
    var client = TestClient.from_app(app)
    var r = client.get("/bare", _h("Accept-Encoding", "gzip"))
    check(r.status == 206, "the route answers 206, got " + String(r.status))
    check(
        String(r.headers.get("Content-Encoding")) == "",
        "the status alone is enough to keep compression off",
    )
    check(len(r.body) == PART_BYTES, "nothing was re-encoded")


def case_leaves_bodyless_statuses_alone_at_zero_threshold() raises:
    """304 and 204 carry nothing — not even an empty gzip stream."""
    var app = Nova()
    app.get("/revalidated", _not_modified_route)
    app.get("/empty", _no_content_route)
    # The floor is zero, so size no longer protects these: only the status does.
    app.add_middleware(_install(0, False))
    var client = TestClient.from_app(app)

    var n = client.get("/revalidated", _h("Accept-Encoding", "gzip"))
    check(n.status == 304, "a revalidation hit is 304, got " + String(n.status))
    check(
        String(n.headers.get("Content-Encoding")) == "",
        "a 304 is not encoded",
    )
    check(len(n.body) == 0, "and carries no payload at all")

    var e = client.get("/empty", _h("Accept-Encoding", "gzip"))
    check(e.status == 204, "an empty answer is 204, got " + String(e.status))
    check(
        String(e.headers.get("Content-Encoding")) == "",
        "a 204 is not encoded",
    )
    check(len(e.body) == 0, "and carries no payload at all")


def case_two_apps_keep_their_own_config() raises:
    """Two apps in one process: the later install must not retune the earlier.

    The config used to live in a single ``sys`` slot, so this was last-wins —
    whichever app installed last decided how *both* of them compressed.
    """
    var loose = Nova()
    loose.get("/big", _repeat_route)
    loose.add_middleware(_install(32, False))

    var strict = Nova()
    strict.get("/big", _repeat_route)
    strict.add_middleware(_install(8192, False))

    var a = TestClient.from_app(loose)
    var b = TestClient.from_app(strict)

    var ra = a.get("/big", _h("Accept-Encoding", "gzip"))
    check(
        String(ra.headers.get("Content-Encoding")) == "gzip",
        "the first app keeps its own threshold",
    )
    var rb = b.get("/big", _h("Accept-Encoding", "gzip"))
    check(
        String(rb.headers.get("Content-Encoding")) == "",
        "the second app's higher threshold still applies",
    )
    # Ask the first app again — the answer must not depend on request order.
    var ra2 = a.get("/big", _h("Accept-Encoding", "gzip"))
    check(
        String(ra2.headers.get("Content-Encoding")) == "gzip",
        "and it still holds after the other app served a request",
    )


# ── Routes ───────────────────────────────────────────────────────


def _repeat_route(req: NovaRequest) raises -> Response:
    """A highly compressible body over the floor."""
    return _repeat(BIG_BYTES)


def _small_route(req: NovaRequest) raises -> Response:
    """Ten bytes, well under any sane floor."""
    return _repeat(10)


def _precompressed_route(req: NovaRequest) raises -> Response:
    """A body that already declares an encoding."""
    var resp = _repeat(BIG_BYTES)
    resp.headers.set("Content-Encoding", "gzip")
    return resp^


def _partial_route(req: NovaRequest) raises -> Response:
    """A hand-written 206 whose ``Content-Range`` means what it says."""
    var resp = _repeat(PART_BYTES)
    resp.status = 206
    resp.reason = String("Partial Content")
    resp.headers.set("Content-Range", "bytes 0-199/" + String(PART_BYTES))
    return resp^


def _bare_206_route(req: NovaRequest) raises -> Response:
    """A 206 that never got around to labelling its range."""
    var resp = _repeat(PART_BYTES)
    resp.status = 206
    resp.reason = String("Partial Content")
    return resp^


def _not_modified_route(req: NovaRequest) raises -> Response:
    """A revalidation hit: a status and a validator, nothing else."""
    var resp = Response(status=304, reason="Not Modified")
    resp.headers.set("ETag", String("\"abc\""))
    return resp^


def _no_content_route(req: NovaRequest) raises -> Response:
    """204 — defined to have no payload."""
    return Response(status=204, reason="No Content")


# ── Small helpers ────────────────────────────────────────────────


def _repeat(n: Int) raises -> Response:
    """A repeating ASCII body ``n`` bytes long."""
    var resp = Response(status=200, reason="OK")
    var body = List[UInt8]()
    for i in range(n):
        body.append(UInt8(97 + (i % 26)))
    resp.body = body^
    return resp^


def _install(min_size: Int, brotli: Bool) raises -> MiddlewareHandler:
    """A compression middleware with an unambiguous encoding to pick.

    Brotli is off so that ``Content-Encoding`` can only ever be ``gzip``.
    """
    var comp = CompressionMiddleware(min_size, 6, 5, brotli, True)
    return comp.install()


def _h(name: String, value: String) raises -> HeaderMap:
    """A one-header request map."""
    var h = HeaderMap()
    h.set(name, value)
    return h^


# ── Runner ───────────────────────────────────────────────────────


def case_negotiate_defaults() raises:
    """An absent header, a bare identity, and a bare wildcard all mean
    "send whatever" — identity is the honest name for that."""
    check(negotiate_encoding("", False, False) == "identity", "no header means identity")
    check(negotiate_encoding("*", False, False) == "identity", "the wildcard alone is identity")
    check(
        negotiate_encoding("identity", False, False) == "identity",
        "an explicit identity stays identity",
    )
    check(
        negotiate_encoding("compress, deflate", False, False) == "identity",
        "encodings the server cannot speak are skipped",
    )


def case_negotiate_capability_and_preference() raises:
    """The br codec beats gzip on a tie; a server that cannot speak br falls to
    gzip; a server that speaks neither stays at identity."""
    check(
        negotiate_encoding("gzip, br", True, True) == "br",
        "br wins the tie against gzip",
    )
    check(
        negotiate_encoding("br, gzip", True, True) == "br",
        "the tie is not order-dependent",
    )
    check(
        negotiate_encoding("br, gzip", False, True) == "gzip",
        "without brotli support gzip is the best on offer",
    )
    check(
        negotiate_encoding("gzip", True, True) == "gzip",
        "gzip alone is gzip",
    )
    check(
        negotiate_encoding("br", False, True) == "identity",
        "an unsupported br alone leaves identity",
    )


def case_negotiate_q_values() raises:
    check(
        negotiate_encoding("gzip;q=1.0, br;q=0.9", True, True) == "gzip",
        "gzip at 1.0 beats br at 0.9",
    )
    check(
        negotiate_encoding("br;q=0.5, gzip", True, True) == "gzip",
        "an unprefenced gzip beats a half-priced br",
    )
    check(
        negotiate_encoding("gzip;q=0", True, True) == "identity",
        "gzip refused means identity",
    )
    check(
        negotiate_encoding("br;q=0", True, True) == "identity",
        "a refused br never lingers as the best",
    )
    check(
        negotiate_encoding("GZIP", False, True) == "gzip",
        "names are matched case-insensitively",
    )
    check(
        negotiate_encoding("*;q=0.5, gzip;q=0.4", False, True) == "identity",
        "a wildcard at 0.5 outranks gzip at 0.4",
    )
    check(
        negotiate_encoding("*;q=0.1, gzip", False, True) == "gzip",
        "a real offer outranks a cheap wildcard",
    )


def main() raises:
    case_compresses_a_plain_body()
    case_leaves_small_bodies_alone()
    case_leaves_an_already_encoded_body_alone()
    case_same_q_tiebreaks()
    case_identity_encoding_sends_uncompressed()
    case_leaves_a_206_alone()
    case_leaves_a_206_without_its_header_alone()
    case_leaves_bodyless_statuses_alone_at_zero_threshold()
    case_two_apps_keep_their_own_config()
    case_negotiate_defaults()
    case_negotiate_capability_and_preference()
    case_negotiate_q_values()
    print("=== compression middleware: 10 cases passed ===")
