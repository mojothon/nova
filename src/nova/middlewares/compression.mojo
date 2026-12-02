"""CompressionMiddleware — response body compression for Nova.

Negotiates ``Content-Encoding`` per RFC 9110 paragraph 12.5.3.
Inspects ``Accept-Encoding``, picks the best encoding from
{br, gzip, identity}, and compresses the response body accordingly.

Uses Flare's native gzip/brotli encoders (``compress_gzip`` /
``compress_brotli``) for zero-copy performance. Bodies smaller than
``min_size_bytes`` (default 1024) are passed through untouched.

Usage::

    var comp = CompressionMiddleware()
    app.add_middleware(comp.install()^)

    # Custom thresholds:
    var comp = CompressionMiddleware(min_size_bytes=512, gzip_level=4)
    app.add_middleware(comp.install()^)
"""

from nova.http import Response
from nova.http.encoding import compress_gzip, compress_brotli
from std.collections import List

from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.middlewares.configs import (
    CompressionConfig,
    middleware_config_compression,
)


# ── CompressionMiddleware ────────────────────────────────────────────────────

struct CompressionMiddleware(Movable, Copyable):
    """Negotiate and apply content-encoding compression.

    Fields:
        min_size_bytes: Bodies smaller than this are not compressed
            (default 1024).
        gzip_level: gzip compression level 1-9 (default 6).
        brotli_quality: Brotli quality 0-11 (default 5).
        enable_brotli: Whether to offer brotli (default True).
        enable_gzip: Whether to offer gzip (default True).
    """

    var min_size_bytes: Int
    var gzip_level: Int
    var brotli_quality: Int
    var enable_brotli: Bool
    var enable_gzip: Bool

    def __init__(out self):
        self.min_size_bytes = 1024
        self.gzip_level = 6
        self.brotli_quality = 5
        self.enable_brotli = True
        self.enable_gzip = True

    def __init__(
        out self,
        min_size_bytes: Int,
        gzip_level: Int,
        brotli_quality: Int,
        enable_brotli: Bool,
        enable_gzip: Bool,
    ):
        self.min_size_bytes = min_size_bytes
        self.gzip_level = gzip_level
        self.brotli_quality = brotli_quality
        self.enable_brotli = enable_brotli
        self.enable_gzip = enable_gzip

    def install(mut self) raises -> MiddlewareHandler:
        """Return a ``MiddlewareHandler`` carrying this instance's config."""
        var config = CompressionConfig(
            self.min_size_bytes,
            self.gzip_level,
            self.brotli_quality,
            self.enable_brotli,
            self.enable_gzip,
        )
        return MiddlewareHandler(
            _compression_fn,
            middleware_config_compression(config^),
            python_free=True,
        )


# ── Accept-Encoding negotiation ──────────────────────────────────────────────

def negotiate_encoding(accept: String, brotli_ok: Bool, gzip_ok: Bool) -> String:
    """Pick the best ``Content-Encoding`` from an ``Accept-Encoding`` header.

    Returns ``"br"``, ``"gzip"``, or ``"identity"``.
    """
    if accept.byte_length() == 0:
        return "identity"

    var best_q = 0
    var best_enc = "identity"
    var n = accept.byte_length()
    var src = accept.unsafe_ptr()
    var pos = 0

    while pos < n:
        # Find comma
        var end = n
        for i in range(pos, n):
            if src.unsafe_offset(i)[] == 44:  # ','
                end = i
                break

        # Extract entry name (before ';')
        var semi = end
        for i in range(pos, end):
            if src.unsafe_offset(i)[] == 59:  # ';'
                semi = i
                break

        # Read name (pos .. semi), trimmed: entries come as
        # "gzip, deflate, br" — the space after a comma is part of the
        # next entry, and a name that keeps it (" br") matches nothing.
        var name_start = pos
        while name_start < semi and src.unsafe_offset(name_start)[] == 32:
            name_start += 1
        var name_end = semi
        while name_end > name_start and src.unsafe_offset(name_end - 1)[] == 32:
            name_end -= 1
        var name_len = name_end - name_start
        var lower = String(capacity_bytes=name_len + 1)
        for i in range(name_start, name_end):
            var c = src.unsafe_offset(i)[]
            if c >= 65 and c <= 90:  # A-Z → a-z
                lower += chr(Int(c) + 32)
            else:
                lower += chr(Int(c))

        # Parse q value
        var q = 1000
        if semi < end:
            # Look for "q=" in params
            var rest_start = semi + 1
            for i in range(rest_start, end):
                var c = src.unsafe_offset(i)[]
                if c == 113 or c == 81:  # 'q' or 'Q'
                    if i + 1 < end and src.unsafe_offset(i + 1)[] == 61:  # '='
                        q = _parse_q_value(src, i + 2, end)
                        break

        if lower == "*":
            if best_q == 0:
                best_q = q
                best_enc = "identity"
        elif lower == "br" and brotli_ok:
            if q > best_q or (q == best_q and best_enc != "br"):
                best_q = q
                best_enc = "br"
        elif lower == "gzip" and gzip_ok:
            if q > best_q or (q == best_q and best_enc == "identity"):
                best_q = q
                best_enc = "gzip"
        elif lower == "identity":
            if q > best_q:
                best_q = q
                best_enc = "identity"

        pos = end + 1

    if best_q == 0:
        return "identity"
    return best_enc


def _parse_q_value(src: Pointer[UInt8, _], start: Int, end: Int) -> Int:
    """Parse a ``q=0.XXX`` value into a 0-1000 integer."""
    var i = start
    # Skip whitespace
    while i < end and (src.unsafe_offset(i)[] == 32 or src.unsafe_offset(i)[] == 9):
        i += 1
    if i >= end:
        return 1000
    if src.unsafe_offset(i)[] == 49:  # '1'
        return 1000
    if src.unsafe_offset(i)[] != 48:  # '0'
        return 1000
    i += 1
    if i >= end or src.unsafe_offset(i)[] != 46:  # '.'
        return 0
    i += 1
    var places = 0
    var q = 0
    while i < end and places < 3:
        var c = src.unsafe_offset(i)[]
        if c < 48 or c > 57:
            break
        q = q * 10 + (Int(c) - 48)
        places += 1
        i += 1
    while places < 3:
        q *= 10
        places += 1
    return q


# ── Middleware function ──────────────────────────────────────────────────────

def _compression_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Compress the response body based on Accept-Encoding.

    Reads its config from the key the pipeline reports for the middleware now
    running, so two ``CompressionMiddleware`` instances in one process each
    keep their own thresholds.
    """
    var config = pipeline.cfg().value()[].compression.copy()
    var min_size = config.min_size_bytes
    var gzip_level = config.gzip_level
    var brotli_q = config.brotli_quality
    var brotli_ok = config.enable_brotli
    var gzip_ok = config.enable_gzip

    var accept = req.header("Accept-Encoding")
    var encoding = negotiate_encoding(accept, brotli_ok, gzip_ok)

    var resp = pipeline.next(req^)

    # Don't compress if already encoded, too small, or identity
    if encoding == "identity":
        return resp^
    if len(resp.body) < min_size:
        return resp^
    if resp.headers.contains("content-encoding"):
        return resp^

    # A Content-Range names bytes of the *uncompressed* representation: gzip
    # the payload and that header points at bytes that no longer exist, so a
    # client following Range semantics decodes compressed bytes as the slice
    # it asked for. The status is checked as well as the header — a partial
    # reply that forgot its Content-Range is still a partial reply.
    if resp.headers.contains("Content-Range"):
        return resp^
    if resp.status == 206:
        return resp^

    # These are defined to carry no payload at all. With `min_size` set to
    # zero the size guard above no longer stops them, and gzipping nothing
    # produces a 20-byte stream that turns a bodyless 204 into a lying one.
    if resp.status < 200 or resp.status == 204 or resp.status == 304:
        return resp^

    try:
        if encoding == "br" and brotli_ok:
            var compressed = compress_brotli(
                Span[UInt8, _](resp.body), brotli_q
            )
            resp.body = compressed^
            resp.headers.set("Content-Encoding", "br")
        elif encoding == "gzip" and gzip_ok:
            var compressed = compress_gzip(
                Span[UInt8, _](resp.body), gzip_level
            )
            resp.body = compressed^
            resp.headers.set("Content-Encoding", "gzip")

        resp.headers.set("Content-Length", String(len(resp.body)))
        resp.headers.append("Vary", "Accept-Encoding")
    except:
        # Compression failed — return uncompressed body
        pass

    return resp^
