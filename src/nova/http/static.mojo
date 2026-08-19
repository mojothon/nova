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
"""

from std.collections import List
from std.python import Python, PythonObject

from flare.http import Response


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


# ── Python file helpers (replaces std.os which isn't available) ─────


def _py_file_exists(path: String) raises -> Bool:
    """Check existence via Python ``os.path.isfile``."""
    var py_fn = Python.evaluate(
        "lambda p: __import__('os').path.isfile(p)"
    )
    return Int(py=Python.int(py_fn(PythonObject(path)))) == 1


def _py_is_dir(path: String) raises -> Bool:
    """Check if path is a directory via Python ``os.path.isdir``."""
    var py_fn = Python.evaluate(
        "lambda p: __import__('os').path.isdir(p)"
    )
    return Int(py=Python.int(py_fn(PythonObject(path)))) == 1


def _py_path_join(base: String, rel: String) raises -> String:
    """Join paths via Python ``os.path.join``."""
    var py_fn = Python.evaluate(
        "lambda b, r: __import__('os').path.join(b, r)"
    )
    return String(py_fn(PythonObject(base), PythonObject(rel)))


def _py_read_file(path: String) raises -> List[UInt8]:
    """Read a file as bytes via Python ``open``."""
    var py_fn = Python.evaluate("lambda p: open(p, 'rb').read()")
    var data = py_fn(PythonObject(path))
    var n = Int(py=Python.int(Python.evaluate("lambda d: len(d)")(data)))
    var body = List[UInt8]()
    if n > 0:
        body.resize(n, UInt8(0))
        for i in range(n):
            body[i] = UInt8(Int(py=Python.int(data[i])))
    return body^


# ── StaticFiles ────────────────────────────────────────────────────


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

    def serve(self, url_path: String) raises -> Response:
        """Read and serve the file at ``url_path`` relative to ``base_dir``.

        Args:
            url_path: URL path relative to the mount prefix
                      (e.g. ``"/logo.png"``).

        Returns:
            ``Response`` with the file contents and correct ``Content-Type``.
            Returns 403 for unsafe paths, 404 for missing files / directories
            without an index file.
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

        var fs_path = _py_path_join(self.base_dir, rel)

        # Index file resolution
        if _py_is_dir(fs_path):
            if self.index.byte_length() > 0:
                var idx_path = _py_path_join(fs_path, self.index)
                if _py_file_exists(idx_path):
                    return self._serve_file(idx_path^)
            return Response(status=404, reason="Not Found")

        if not _py_file_exists(fs_path):
            return Response(status=404, reason="Not Found")

        return self._serve_file(fs_path^)

    def _serve_file(self, fs_path: String) raises -> Response:
        """Read ``fs_path`` from disk and build a Response."""
        var body = _py_read_file(fs_path)

        # Determine MIME type from extension
        var ext = _path_ext(fs_path)
        var mime = _mime_type(ext)

        var resp = Response(status=200, reason="OK")
        resp.headers.set("Content-Type", mime)
        resp.headers.set("Content-Length", String(len(body)))

        # Cache-Control
        if self.cache_seconds > 0:
            resp.headers.set(
                "Cache-Control",
                "public, max-age=" + String(self.cache_seconds),
            )
        else:
            resp.headers.set("Cache-Control", "no-cache")

        resp.body = body^
        return resp^
