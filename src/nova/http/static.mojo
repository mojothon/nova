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

What a request costs, because the shape of the code follows from it:

* One ``stat`` per request, and that is where the size *and* the
  modification time come from — so a ``416`` (a request for bytes that do
  not exist) reads nothing, and ``Last-Modified`` is free. The time
  reaches us at **one-second** resolution: ``std.os.stat`` has no
  ``st_mtime``, but it does carry ``st_mtimespec``, whose ``_CTimeSpec``
  exposes ``tv_sec``.
* ``open``'s handle *does* have ``seek`` (it is ``std.os.path`` that has
  no ``getmtime``), so a range is read at its own offset: a 1 KiB slice
  of a 1 GiB file is a 1 KiB read, not a 1 GiB read that gets thrown
  away.
* The validator is the expensive part, and it comes in three kinds
  (``etag`` argument):

  * ``"content"`` (default) — :func:`~nova.http.negotiation.content_etag`,
    a **strong** validator over the bytes. A strong validator describes
    the *whole* representation, so a ranged answer still has to see every
    byte; what it does not have to do is keep them. Memory is the slice.
    A ``304`` / a ``HEAD`` is answered from that hash alone: one pass that
    keeps nothing.
  * ``"size-mtime"`` — :func:`~nova.http.negotiation.weak_etag`, the
    same single ``stat``. A ``304``, a ``416`` and a ``HEAD`` then cost no
    read at all, and a range costs only the seek. Blind to two things: a
    rewrite that keeps the length *and* lands in the same second.
  * ``"size"`` — :func:`~nova.http.negotiation.weak_size_etag`, also one
    ``stat``, for filesystems whose mtime is a lie (restored archives,
    ``cp -p``, build caches that preserve timestamps). Blind to any
    same-length rewrite.

Both conditional axes are answered: ``If-None-Match`` and
``If-Modified-Since``, with the precedence RFC 9110 §13.2.2 asks for —
when a client sends both, the ETag decides and the date is ignored.
"""

from std.collections import List
from std.os import path, stat

from flare.http import Response

from nova.http.httpdate import http_date
from nova.http.negotiation import (
    ContentHash,
    RangeResult,
    content_range_value,
    not_modified,
    parse_range,
    unsatisfied_range_value,
    weak_etag,
    weak_size_etag,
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
    var out = String(capacity_bytes=ext.byte_length())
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


comptime _READ_CHUNK = 65536


struct FileStat(Copyable, ImplicitlyCopyable, Movable):
    """What one ``stat`` told us about a file: its size and its date.

    ``mtime`` is in **whole seconds** because that is all the platform
    exposes (``stat().st_mtimespec.tv_sec``) and all an HTTP-date can
    carry anyway; ``-1`` means the date is unknown, in which case the
    date axis stays silent rather than guessing.
    """

    var size: Int
    var mtime: Int

    def __init__(out self, size: Int, mtime: Int):
        self.size = size
        self.mtime = mtime


def _file_stat(p: String) raises -> FileStat:
    """Size and modification time of *p* — one ``stat``, no open, no read."""
    var st = stat(p)
    return FileStat(st.st_size, st.st_mtimespec.tv_sec)


def _read_span(p: String, start: Int, count: Int) raises -> List[UInt8]:
    """Read at most *count* bytes from *start*, without reading the prefix.

    ``open``'s handle has ``seek``, so a range request costs the bytes it
    asked for instead of the file they sit in. ``count < 0`` reads to EOF;
    ``count == 0`` opens nothing.
    """
    var out = List[UInt8]()
    if count == 0:
        return out^
    var left = count
    with open(p, "r") as f:
        if start > 0:
            _ = f.seek(start, 0)
        while left != 0:
            var want = _READ_CHUNK if (left < 0 or left > _READ_CHUNK) else left
            var chunk = f.read_bytes(want)
            var n = len(chunk)
            if n == 0:
                break
            out.extend(chunk^)
            if left > 0:
                left -= n
    return out^


def _read_span_hashing(
    p: String,
    start: Int,
    count: Int,
    keep: Bool,
    mut acc: ContentHash,
) raises -> List[UInt8]:
    """One pass: hash every byte, keep only ``[start, start+count)``.

    A strong validator describes the whole representation, so answering a
    range from a content hash still has to see every byte of it — what it
    does not have to do is hold them, which is the difference between
    serving a 1 KiB slice of a 1 GiB file and reading 1 GiB into memory
    to throw most of it away. ``keep=False`` hashes and keeps nothing.
    """
    var out = List[UInt8]()
    var keep_to = start + count if count >= 0 else -1
    var offset = 0
    with open(p, "r") as f:
        while True:
            var chunk = f.read_bytes(_READ_CHUNK)
            var n = len(chunk)
            if n == 0:
                break
            acc.update(chunk)
            if keep:
                var lo = start if start > offset else offset
                var hi = offset + n
                if keep_to >= 0 and keep_to < hi:
                    hi = keep_to
                var i = lo
                while i < hi:
                    out.append(chunk[i - offset])
                    i += 1
            offset += n
    return out^


def _hash_etag(p: String) raises -> String:
    """The content validator of *p*, read in chunks and kept nowhere.

    For a ``304`` and for ``HEAD``: both need the validator and neither
    needs the bytes, so neither should pay to hold them.
    """
    var acc = ContentHash()
    with open(p, "r") as f:
        while True:
            var chunk = f.read_bytes(_READ_CHUNK)
            if len(chunk) == 0:
                break
            acc.update(chunk)
    return acc.etag()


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


def _is_safe_method(method: String) -> Bool:
    """Whether a conditional request header means "revalidate" here.

    ``If-None-Match`` / ``If-Modified-Since`` are defined for GET and HEAD
    (RFC 9110 §13.2.2). On a method that means to change something they
    are not a revalidation, and answering 304 would drop the request
    instead of carrying it out.
    """
    return method == "GET" or method == "HEAD"


def _with_last_modified(var resp: Response, mtime: Int) raises -> Response:
    """Stamp *mtime* onto *resp* as ``Last-Modified`` — when we have one.

    Absent rather than wrong: an unknown date, or one an HTTP-date cannot
    carry, leaves the header off. A client that gets no date falls back to
    the ETag, which is the stronger of the two anyway.
    """
    if mtime >= 0:
        var date = http_date(mtime)
        if date.byte_length() > 0:
            resp.headers.set("Last-Modified", date)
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
        etag: Which validator to publish. ``"content"`` (default) hashes
            the bytes — strong, costs one pass over the file.
            ``"size-mtime"`` and ``"size"`` are both one ``stat``: nothing
            is read for 304 / 416 / HEAD and a range costs only a seek,
            at the price of a genuinely weak validator. ``"size-mtime"``
            is blind to a rewrite that keeps the length *and* lands in
            the same second; ``"size"`` is blind to any same-length
            rewrite and exists for filesystems whose mtime lies.
            Anything not recognised means ``"content"``.
    """

    var base_dir: String
    var cache_seconds: Int
    var index: String
    var etag: String

    def __init__(
        out self,
        var base_dir: String,
        cache_seconds: Int = 0,
        index: String = "index.html",
        etag: String = "content",
    ):
        self.base_dir = base_dir^
        self.cache_seconds = cache_seconds
        self.index = index
        self.etag = etag

    def serve(
        self,
        url_path: String,
        if_none_match: String = "",
        if_modified_since: String = "",
        range_header: String = "",
        method: String = "GET",
    ) raises -> Response:
        """Read and serve the file at ``url_path`` relative to ``base_dir``.

        Args:
            url_path: URL path relative to the mount prefix
                      (e.g. ``"/logo.png"``).
            if_none_match: Raw ``If-None-Match`` header, answered with
                ``304`` when it matches the file's ETag — and it outranks
                *if_modified_since* when both are sent (RFC 9110 §13.2.2).
            if_modified_since: Raw ``If-Modified-Since`` header, answered
                with ``304`` when the file is not newer than that date.
                Only consulted when there is no ``If-None-Match``, and
                only for ``GET`` / ``HEAD`` — a conditional on a request
                that means to change something is not a revalidation.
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
                        self._serve_file(
                            idx_path,
                            if_none_match,
                            if_modified_since,
                            range_header,
                            method != "HEAD",
                            _is_safe_method(method),
                        ),
                        method,
                    )
            return Response(status=404, reason="Not Found")

        if not _native_file_exists(fs_path):
            return Response(status=404, reason="Not Found")

        return _head_is_headers_only(
            self._serve_file(
                fs_path,
                if_none_match,
                if_modified_since,
                range_header,
                method != "HEAD",
                _is_safe_method(method),
            ),
            method,
        )


    def _serve_file(
        self,
        fs_path: String,
        if_none_match: String = "",
        if_modified_since: String = "",
        range_header: String = "",
        want_body: Bool = True,
        revalidate: Bool = True,
    ) raises -> Response:
        """Answer from ``fs_path``, reading as little of it as possible.

        Args:
            fs_path: The file on disk.
            if_none_match: Raw ``If-None-Match``, answered with 304.
            if_modified_since: Raw ``If-Modified-Since``, answered with
                304 — and only read when there is no ``If-None-Match``.
            range_header: Raw ``Range``, answered with 206 / 416.
            want_body: ``False`` for a HEAD — the headers are identical
                and the payload is never read or built.
            revalidate: Whether the conditionals apply at all. ``False``
                for a method that is not ``GET`` / ``HEAD``: a conditional
                on a request that means to change something is not a
                revalidation, and answering it with 304 would be a lie.

        Order matters: a range is resolved *before* the validator, so an
        unsatisfiable range answers 416 even when ``If-None-Match`` would
        have matched (RFC 9110 §15.3.7 — the 416 is the more informative
        answer, and the client's cached copy is irrelevant to it).
        """
        var info = _file_stat(fs_path)
        var wanted = parse_range(range_header, info.size)
        var mime = _mime_type(_path_ext(fs_path))
        var cache_control = self._cache_control()

        if wanted.present and not wanted.satisfiable:
            return self._unsatisfied_range(info.size)

        if self.etag == "size" or self.etag == "size-mtime":
            return self._serve_by_stat(
                fs_path,
                info,
                wanted,
                if_none_match,
                if_modified_since,
                mime,
                cache_control,
                want_body,
                revalidate,
            )
        return self._serve_by_content(
            fs_path,
            info,
            wanted,
            if_none_match,
            if_modified_since,
            mime,
            cache_control,
            want_body,
            revalidate,
        )


    def _stat_etag(self, info: FileStat) -> String:
        """The weak validator for a mount that pays one ``stat``."""
        if self.etag == "size-mtime":
            # Second resolution: the platform hands out tv_sec only, so
            # the sub-second part is always zero. Honest, and no worse
            # than Last-Modified — which is why the ETag still outranks it.
            return weak_etag(info.size, info.mtime * 1_000_000_000)
        return weak_size_etag(info.size)


    def _serve_by_stat(
        self,
        fs_path: String,
        info: FileStat,
        wanted: RangeResult,
        if_none_match: String,
        if_modified_since: String,
        mime: String,
        cache_control: String,
        want_body: Bool,
        revalidate: Bool,
    ) raises -> Response:
        """``etag="size"`` / ``"size-mtime"``: the validator is one ``stat``.

        Nothing is read to answer a 304, a 416 or a HEAD, and a range is a
        seek — the request pays for the bytes it carries, not the file.
        """
        var etag = self._stat_etag(info)

        if revalidate and not wanted.present and not_modified(
            etag, if_none_match, info.mtime, if_modified_since
        ):
            return self._not_modified(mime, cache_control, etag, info.mtime)

        if wanted.present:
            var body = List[UInt8]()
            if want_body:
                body = _read_span(fs_path, wanted.start, wanted.length())
            return self._partial(
                mime, cache_control, etag, wanted, info, body^
            )

        var body = List[UInt8]()
        if want_body:
            body = _read_span(fs_path, 0, info.size)
        return self._ok(mime, cache_control, etag, body^, info)


    def _serve_by_content(
        self,
        fs_path: String,
        info: FileStat,
        wanted: RangeResult,
        if_none_match: String,
        if_modified_since: String,
        mime: String,
        cache_control: String,
        want_body: Bool,
        revalidate: Bool,
    ) raises -> Response:
        """``etag="content"`` (default): a strong validator over the bytes.

        Strong means it describes the whole representation, so a range
        answer hashes every byte — and keeps only the slice. A 304 and a
        HEAD never materialise a payload at all.
        """
        if wanted.present:
            var acc = ContentHash()
            var sliced = _read_span_hashing(
                fs_path, wanted.start, wanted.length(), want_body, acc
            )
            return self._partial(
                mime, cache_control, acc.etag(), wanted, info, sliced^
            )

        # No range, and nothing to revalidate against: the whole
        # representation, hashed as it goes.
        var conditional = revalidate and (
            if_none_match.byte_length() > 0
            or if_modified_since.byte_length() > 0
        )
        if want_body and not conditional:
            var acc = ContentHash()
            var body = _read_span_hashing(fs_path, 0, -1, True, acc)
            return self._ok(mime, cache_control, acc.etag(), body^, info)

        # A HEAD, or a client that believes it already has this: hash
        # without keeping anything. A revalidation *miss* then re-reads the
        # bytes it would have had anyway — one extra pass, in exchange for
        # not materialising a body for the hit that usually follows.
        var etag = _hash_etag(fs_path)
        if revalidate and not_modified(
            etag, if_none_match, info.mtime, if_modified_since
        ):
            return self._not_modified(mime, cache_control, etag, info.mtime)
        var body = List[UInt8]()
        if want_body:
            body = _read_span(fs_path, 0, info.size)
        return self._ok(mime, cache_control, etag, body^, info)


    def _ok(
        self,
        mime: String,
        cache_control: String,
        etag: String,
        var body: List[UInt8],
        info: FileStat,
    ) raises -> Response:
        """200 — a HEAD declares the length a GET would have sent, and
        carries no bytes."""
        var resp = Response(status=200, reason="OK")
        resp.headers.set("Content-Type", mime)
        resp.headers.set("Content-Length", String(info.size))
        resp.headers.set("Cache-Control", cache_control)
        resp.headers.set("Accept-Ranges", "bytes")
        resp.headers.set("ETag", etag)
        resp.body = body^
        return _with_last_modified(resp^, info.mtime)


    def _partial(
        self,
        mime: String,
        cache_control: String,
        etag: String,
        wanted: RangeResult,
        info: FileStat,
        var body: List[UInt8],
    ) raises -> Response:
        """206 — the slice, labelled with where it came from."""
        var partial = Response(status=206, reason="Partial Content")
        partial.headers.set("Content-Type", mime)
        partial.headers.set("Cache-Control", cache_control)
        partial.headers.set("Accept-Ranges", "bytes")
        partial.headers.set("ETag", etag)
        partial.headers.set(
            "Content-Range",
            content_range_value(wanted.start, wanted.end, info.size),
        )
        partial.headers.set("Content-Length", String(wanted.length()))
        partial.body = body^
        return _with_last_modified(partial^, info.mtime)


    def _not_modified(
        self, mime: String, cache_control: String, etag: String, mtime: Int
    ) raises -> Response:
        """304 — the headers a 200 would have carried, minus the payload.

        It keeps ``Last-Modified``: a client revalidating on the date
        alone has nothing else to set its clock by.
        """
        var fresh = Response(status=304, reason="Not Modified")
        fresh.headers.set("Content-Type", mime)
        fresh.headers.set("Cache-Control", cache_control)
        fresh.headers.set("Accept-Ranges", "bytes")
        fresh.headers.set("ETag", etag)
        return _with_last_modified(fresh^, mtime)


    def _unsatisfied_range(self, size: Int) raises -> Response:
        """416 — answered from the size, so it carries no validator.

        A request for bytes that do not exist is answered without opening
        the file: buying an ETag would mean reading the whole thing to
        hash it, which is exactly the amplification a cheap request should
        not be able to buy. RFC 9110 §15.5.17 asks for a ``Content-Range``
        here, not for a validator.
        """
        var unsatisfied = Response(status=416, reason="Range Not Satisfiable")
        unsatisfied.headers.set("Content-Type", "text/plain; charset=utf-8")
        unsatisfied.headers.set("Accept-Ranges", "bytes")
        unsatisfied.headers.set(
            "Content-Range", unsatisfied_range_value(size)
        )
        unsatisfied.headers.set("Content-Length", "0")
        return unsatisfied^


    def _cache_control(self) -> String:
        """``Cache-Control`` value this mount advertises."""
        if self.cache_seconds > 0:
            return "public, max-age=" + String(self.cache_seconds)
        return "no-cache"
