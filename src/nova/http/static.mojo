"""Static file serving for Nova applications.

Provides ``StaticFiles`` — a configurable handler that serves files from
a local directory, mapping URL paths to the file system.  Inspired by
Starlette ``StaticFiles`` and Express ``express.static()``.

Usage::

    from nova.http.static import StaticFiles

    # Mount at the app level — every request under /static/
    # is handled by StaticFiles.serve().
    app.mount_static("/static", StaticFiles("public/"))

Features:
* Automatic MIME-type detection from file extensions.
* ``Cache-Control`` header support (default: ``public, max-age=0``).
* Optional ``index`` file serving (e.g. ``index.html`` for ``/``).
* Path traversal protection (``..`` segments rejected → 403).
* Conditional requests: every response carries an ``ETag`` and honours
  ``If-None-Match`` with ``304 Not Modified``.
* Single-range requests: ``206 Partial Content`` + ``Content-Range``,
  ``416`` when the range cannot be satisfied.

Two honesty notes about this implementation:

* The validator is a **content hash** (:func:`nova.http.negotiation.content_etag`),
  not the usual size+mtime, because Mojo 1.0's ``std.os.path`` has no
  ``stat``. It therefore costs one hash pass over bytes already in
  memory, and a ``304`` still reads the file once.
* A ``Range`` request reads the whole file and slices it, because there
  is no portable seek in Mojo 1.0 either. Correct, not memory-optimal —
  which matches what :meth:`serve` already did for every request.
"""

from std.collections import List
from std.os import path

from flare.http import Response

from nova.http.negotiation import (
    content_etag,
    content_range_value,
    etag_matches,
    parse_range,
    unsatisfied_range_value,
)


# ── MIME type registry ──────────────────────────────────────────────
#
# Maps file extensions (lowercase, without dot) to HTTP Content-Type
# values.  Based on the IANA media-types registry; covers the most
# common web assets.


def _mime_type(ext: String) -> String:
    """Return the Content-Type for a lowercase file extension."""
    if ext == "html" or ext == "htm":
        return "text/html; charset=utf-8"
    if ext == "css":
        return "text/css; charset=utf-8"
    if ext == "js" or ext == "mjs":
        return "application/javascript; charset=utf-8"
    if ext == "json":
        return "application/json; charset=utf-8"
    if ext == "xml":
        return "application/xml; charset=utf-8"
    if ext == "txt":
        return "text/plain; charset=utf-8"
    if ext == "csv":
        return "text/csv; charset=utf-8"
    if ext == "png":
        return "image/png"
    if ext == "jpg" or ext == "jpeg":
        return "image/jpeg"
    if ext == "gif":
        return "image/gif"
    if ext == "svg":
        return "image/svg+xml"
    if ext == "ico":
        return "image/x-icon"
    if ext == "webp":
        return "image/webp"
    if ext == "woff":
        return "font/woff"
    if ext == "woff2":
        return "font/woff2"
    if ext == "ttf":
        return "font/ttf"
    if ext == "eot":
        return "application/vnd.ms-fontobject"
    if ext == "otf":
        return "font/otf"
    if ext == "mp3":
        return "audio/mpeg"
    if ext == "mp4":
        return "video/mp4"
    if ext == "webm":
        return "video/webm"
    if ext == "ogg":
        return "audio/ogg"
    if ext == "wav":
        return "audio/wav"
    if ext == "pdf":
        return "application/pdf"
    if ext == "zip":
        return "application/zip"
    if ext == "gz":
        return "application/gzip"
    if ext == "tar":
        return "application/x-tar"
    if ext == "wasm":
        return "application/wasm"
    return "application/octet-stream"


# ── Path helpers ────────────────────────────────────────────────────


def _path_join(base: String, rel: String) -> String:
    """Join *base* and *rel* with a single ``/`` separator."""
    var b = base
    if b.byte_length() > 0 and b.unsafe_ptr().unsafe_offset(b.byte_length() - 1)[] == UInt8(ord("/")):
        var b_trimmed = String(b[byte=0:b.byte_length() - 1])
        b = b_trimmed^
    var r = rel
    if r.byte_length() > 0 and r.unsafe_ptr().unsafe_offset(0)[] == UInt8(ord("/")):
        var r_trimmed = String(r[byte=1:r.byte_length()])
        r = r_trimmed^
    if b.byte_length() == 0:
        return r
    if r.byte_length() == 0:
        return b
    return b + "/" + r


def _path_ext(path: String) -> String:
    """Return the lowercase file extension (without dot) of *path*."""
    var n = path.byte_length()
    var dot = -1
    for i in range(n - 1, -1, -1):
        if Int(path.unsafe_ptr()[unsafe_offset=i]) == ord("."):
            dot = i
            break
    if dot < 0 or dot == n - 1:
        return ""
    var ext = String(path[byte=dot + 1:n])
    # Lowercase
    var out = String(capacity=ext.byte_length())
    var p = ext.unsafe_ptr()
    for i in range(ext.byte_length()):
        var c = Int(p[unsafe_offset=i])
        if c >= 65 and c <= 90:
            out += chr(c + 32)
        else:
            out += chr(c)
    return out^


def _is_safe_path(path: String) -> Bool:
    """Reject paths containing ``..`` segments to prevent path traversal."""
    var n = path.byte_length()
    var p = path.unsafe_ptr()
    for i in range(n - 1):
        if Int(p[unsafe_offset=i]) == ord(".") and Int(p[unsafe_offset=i + 1]) == ord("."):
            var before_ok = (i == 0) or (Int(p[unsafe_offset=i - 1]) == ord("/"))
            var after_ok = (i + 2 >= n) or (Int(p[unsafe_offset=i + 2]) == ord("/"))
            if before_ok and after_ok:
                return False
    return True


# ── Native file helpers (std.os.path + builtin open) ────────────────


def _native_file_exists(p: String) raises -> Bool:
    """Check if *p* is a regular file via ``std.os.path.isfile``."""
    return path.isfile(p)


def _native_is_dir(p: String) raises -> Bool:
    """Check if *p* is a directory via ``std.os.path.isdir``."""
    return path.isdir(p)


def _native_path_join(base: String, rel: String) raises -> String:
    """Join *base* and *rel* with a single ``/`` separator."""
    return path.join(base, rel)


def _native_read_file(p: String) raises -> List[UInt8]:
    """Read *p* as raw bytes via the builtin ``open`` (no Python hop).

    Reads in 64 KiB chunks until EOF, which keeps memory bounded for
    large static assets and works for binary files (no UTF-8 decoding).
    """
    var body = List[UInt8]()
    with open(p, "r") as f:
        while True:
            var chunk = f.read_bytes(65536)
            var n = len(chunk)
            if n == 0:
                break
            var start = len(body)
            body.resize(start + n, UInt8(0))
            for i in range(n):
                body[start + i] = chunk[i]
    return body^


# ── StaticFiles ────────────────────────────────────────────────────


def _head_is_headers_only(var resp: Response, method: String) raises -> Response:
    """RFC 9110 §9.3.2 — HEAD answers with GET's headers and no payload.

    Only the body goes. A client sends HEAD for the length and the validator
    it would have received, so ``Content-Length``, ``ETag``,
    ``Accept-Ranges`` and friends are all left exactly as the GET built them.
    ``Content-Length`` is re-declared *after* the payload is dropped, because
    the reactor re-frames the reply from the body it is handed.

    An already empty body — a 304, a 416 — is left alone: those have no
    length to advertise and must not gain a ``Content-Length: 0``.
    """
    if method == "HEAD" and len(resp.body) > 0:
        var length = String(len(resp.body))
        resp.body = List[UInt8]()
        resp.headers.set("Content-Length", length)
    return resp^


struct StaticFiles(Copyable, ImplicitlyCopyable, Movable):
    """Serve files from a directory on the local filesystem.

    Maps the URL path (relative to the mount point) to files under
    ``base_dir``.

    Fields:
        base_dir: Absolute or relative directory to serve files from.
        cache_seconds: Value for ``Cache-Control: public, max-age=N``.
            Default ``0`` means ``no-cache``.
        index: Filename served for directory requests (e.g. ``"index.html"``).
            Empty string disables index serving → returns 404 for directories.
    """

    var base_dir: String
    var cache_seconds: Int
    var index: String

    def __init__(
        out self,
        var base_dir: String,
        cache_seconds: Int = 0,
        index: String = "index.html",
    ):
        self.base_dir = base_dir^
        self.cache_seconds = cache_seconds
        self.index = index

    def serve(
        self,
        url_path: String,
        if_none_match: String = "",
        range_header: String = "",
        method: String = "GET",
    ) raises -> Response:
        """Read and serve the file at ``url_path`` relative to ``base_dir``.

        Args:
            url_path: URL path relative to the mount prefix
                      (e.g. ``"/logo.png"``).
            if_none_match: Raw ``If-None-Match`` header, answered with
                ``304`` when it matches the file's ETag.
            range_header: Raw ``Range`` header, answered with ``206``
                (or ``416`` — see below) when it asks for a byte range.
            method: Request method. ``"HEAD"`` gets the same headers a
                ``GET`` would have produced and no payload.

        Returns:
            ``Response`` with the file contents and correct ``Content-Type``.
            Returns 403 for unsafe paths, 404 for missing files / directories
            without an index file, 304 for an unchanged validator, 416 for a
            syntactically valid range that lies past EOF.
        """
        # Strip leading slash for fs path
        var rel = url_path
        if rel.byte_length() > 0 and rel.unsafe_ptr()[unsafe_offset=0] == UInt8(ord("/")):
            var rel_src = String(rel)
            rel = String(rel_src[byte=1:rel_src.byte_length()])
        if rel.byte_length() == 0:
            rel = String("")

        if not _is_safe_path(rel):
            return Response(status=403, reason="Forbidden")

        var fs_path = _native_path_join(self.base_dir, rel)

        # Index file resolution
        if _native_is_dir(fs_path):
            if self.index.byte_length() > 0:
                var idx_path = _native_path_join(fs_path, self.index)
                if _native_file_exists(idx_path):
                    return _head_is_headers_only(
                        self._serve_file(idx_path^, if_none_match, range_header),
                        method,
                    )
            return Response(status=404, reason="Not Found")

        if not _native_file_exists(fs_path):
            return Response(status=404, reason="Not Found")

        return _head_is_headers_only(
            self._serve_file(fs_path^, if_none_match, range_header), method
        )


    def _serve_file(
        self,
        fs_path: String,
        if_none_match: String = "",
        range_header: String = "",
    ) raises -> Response:
        """Read ``fs_path`` from disk and build a Response.

        Order matters: a range is resolved *before* the validator, so an
        unsatisfiable range answers 416 even when ``If-None-Match`` would
        have matched (RFC 9110 §15.3.7 — the 416 is the more informative
        answer, and the client's cached copy is irrelevant to it).
        """
        var body = _native_read_file(fs_path)
        var size = len(body)
        var etag = content_etag(body)
        var wanted = parse_range(range_header, size)

        if wanted.present and not wanted.satisfiable:
            var unsatisfied = Response(status=416, reason="Range Not Satisfiable")
            unsatisfied.headers.set("Content-Type", "text/plain; charset=utf-8")
            unsatisfied.headers.set("Accept-Ranges", "bytes")
            unsatisfied.headers.set("ETag", etag)
            unsatisfied.headers.set(
                "Content-Range", unsatisfied_range_value(size)
            )
            unsatisfied.headers.set("Content-Length", "0")
            return unsatisfied^

        # Determine MIME type from extension
        var ext = _path_ext(fs_path)
        var mime = _mime_type(ext)
        var cache_control = self._cache_control()

        # Unchanged and no range requested → 304, no body.
        if not wanted.present and etag_matches(if_none_match, etag):
            var fresh = Response(status=304, reason="Not Modified")
            fresh.headers.set("Content-Type", mime)
            fresh.headers.set("Cache-Control", cache_control)
            fresh.headers.set("Accept-Ranges", "bytes")
            fresh.headers.set("ETag", etag)
            return fresh^

        if wanted.present:
            var sliced = List[UInt8]()
            sliced.resize(wanted.length(), UInt8(0))
            for i in range(wanted.length()):
                sliced[i] = body[wanted.start + i]

            var partial = Response(status=206, reason="Partial Content")
            partial.headers.set("Content-Type", mime)
            partial.headers.set("Cache-Control", cache_control)
            partial.headers.set("Accept-Ranges", "bytes")
            partial.headers.set("ETag", etag)
            partial.headers.set(
                "Content-Range",
                content_range_value(wanted.start, wanted.end, size),
            )
            partial.headers.set("Content-Length", String(len(sliced)))
            partial.body = sliced^
            return partial^

        var resp = Response(status=200, reason="OK")
        resp.headers.set("Content-Type", mime)
        resp.headers.set("Content-Length", String(size))
        resp.headers.set("Cache-Control", cache_control)
        resp.headers.set("Accept-Ranges", "bytes")
        resp.headers.set("ETag", etag)
        resp.body = body^
        return resp^

    def _cache_control(self) -> String:
        """``Cache-Control`` value this mount advertises."""
        if self.cache_seconds > 0:
            return "public, max-age=" + String(self.cache_seconds)
        return "no-cache"
