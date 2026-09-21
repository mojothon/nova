"""Minimal libc-backed file IO — no Python ``open()`` round-trips.

nova's low-frequency file paths (template compilation, migration
script loading, scaffolding, worker ``/proc`` reads) used to borrow
Python's ``open()`` just to move bytes.  That costs a GIL round-trip
per file and drags the CPython runtime into code paths that have no
other Python dependency.  These helpers go straight to libc instead:

* ``read_file_text(path)`` — whole file as a UTF-8 ``String``
* ``read_file_bytes(path)`` — whole file as a ``List[UInt8]``
* ``write_file_text(path, content)`` — write (truncate) UTF-8 text

Pointers are passed as plain ``UInt64`` addresses (the same convention
as ``nova.orm.sqlite_ffi``), and the read buffer comes from ``malloc``
because file sizes are runtime values — the zero-init + checksum
discipline of ``nova.core.clock`` is not needed here since ``fread``
reports exactly how many bytes it wrote into the buffer.

Files are read in one ``fread``; callers are template/migration/config
paths where the whole payload is needed anyway.  Errors raise with the
path embedded — callers add their own context on top.
"""

from std.ffi import c_int, external_call
from std.memory import Pointer
from std.collections import List


def _fopen(path: String, mode: String) -> UInt64:
    """``fopen(path, mode)`` as a raw address (0 = failure)."""
    var p_ = path.copy()
    var m_ = mode.copy()
    return external_call["fopen", UInt64](
        p_.as_c_string_slice(), m_.as_c_string_slice()
    )


def read_file_text(path: String) raises -> String:
    """Read the whole file at *path* as a UTF-8 ``String``.

    Raises:
        Error: If the file cannot be opened or read.
    """
    var f = _fopen(path, "rb")
    if f == 0:
        raise Error("fsio: cannot open '" + path + "'")
    _ = external_call["fseek", c_int](f, c_int(0), c_int(2))
    var size = Int(external_call["ftell", c_int](f))
    _ = external_call["rewind", NoneType](f)
    var out = String()
    if size > 0:
        var buf = external_call["malloc", UInt64](size)
        if buf == 0:
            _ = external_call["fclose", c_int](f)
            raise Error("fsio: out of memory reading '" + path + "'")
        var n = Int(
            external_call["fread", c_int](
                buf, c_int(1), c_int(size), f
            )
        )
        var p = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(buf)
        )
        out = String(
            unsafe_from_utf8=Span[UInt8](unsafe_ptr=p, length=n)
        )
        _ = external_call["free", NoneType](buf)
    _ = external_call["fclose", c_int](f)
    return out


def read_file_bytes(path: String) raises -> List[UInt8]:
    """Read the whole file at *path* as a ``List[UInt8]``.

    Raises:
        Error: If the file cannot be opened or read.
    """
    var f = _fopen(path, "rb")
    if f == 0:
        raise Error("fsio: cannot open '" + path + "'")
    _ = external_call["fseek", c_int](f, c_int(0), c_int(2))
    var size = Int(external_call["ftell", c_int](f))
    _ = external_call["rewind", NoneType](f)
    var out = List[UInt8]()
    if size > 0:
        var buf = external_call["malloc", UInt64](size)
        if buf == 0:
            _ = external_call["fclose", c_int](f)
            raise Error("fsio: out of memory reading '" + path + "'")
        var n = Int(
            external_call["fread", c_int](
                buf, c_int(1), c_int(size), f
            )
        )
        var p = Pointer[UInt8, MutUntrackedOrigin](
            unsafe_from_address=Int(buf)
        )
        for i in range(n):
            out.append((p.unsafe_offset(i)).unsafe_load())
        _ = external_call["free", NoneType](buf)
    _ = external_call["fclose", c_int](f)
    return out^


def read_file_split_nul(path: String) raises -> List[String]:
    """Read the whole file at *path* and split it on NUL bytes.

    Empty segments are dropped — this is the shape of
    ``/proc/self/cmdline`` (``argv0\\0argv1\\0…\\0``).  Segments are
    sliced as raw UTF-8 spans, so non-ASCII paths survive untouched.

    Deliberately does **not** size the payload with ``fseek``/``ftell``
    (unlike ``read_file_text``): those report 0 on procfs pseudo-files,
    which is exactly the primary consumer here.  Instead it reads in
    chunks until ``fread`` short-reads, so any file (procfs, pipes,
    regular) works.

    Raises:
        Error: If the file cannot be opened.
    """
    var f = _fopen(path, "rb")
    if f == 0:
        raise Error("fsio: cannot open '" + path + "'")
    var out = List[String]()
    comptime chunk = 4096
    var buf = external_call["malloc", UInt64](chunk)
    if buf == 0:
        _ = external_call["fclose", c_int](f)
        raise Error("fsio: out of memory reading '" + path + "'")
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=Int(buf)
    )
    # 段缓冲:cmdline 单参数上限 128KB,按需翻倍扩容
    var seg_cap = chunk
    var seg = external_call["malloc", UInt64](seg_cap)
    if seg == 0:
        _ = external_call["free", NoneType](buf)
        _ = external_call["fclose", c_int](f)
        raise Error("fsio: out of memory reading '" + path + "'")
    var sp = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=Int(seg)
    )
    var seg_len = 0
    while True:
        var n = Int(
            external_call["fread", c_int](
                buf, c_int(1), c_int(chunk), f
            )
        )
        if n <= 0:
            break
        for i in range(n):
            var b = (p.unsafe_offset(i)).unsafe_load()
            if b == 0:
                if seg_len > 0:
                    out.append(
                        String(
                            unsafe_from_utf8=Span[UInt8](
                                unsafe_ptr=sp, length=seg_len,
                            )
                        )
                    )
                    seg_len = 0
            else:
                if seg_len == seg_cap:
                    var new_cap = seg_cap * 2
                    var nseg = external_call["realloc", UInt64](
                        seg, new_cap
                    )
                    if nseg == 0:
                        _ = external_call["free", NoneType](seg)
                        _ = external_call["free", NoneType](buf)
                        _ = external_call["fclose", c_int](f)
                        raise Error(
                            "fsio: out of memory reading '" + path + "'"
                        )
                    seg = nseg
                    sp = Pointer[UInt8, MutUntrackedOrigin](
                        unsafe_from_address=Int(seg)
                    )
                    seg_cap = new_cap
                (sp.unsafe_offset(seg_len)).unsafe_write(copy=b)
                seg_len += 1
        if n < chunk:
            break
    if seg_len > 0:
        out.append(
            String(
                unsafe_from_utf8=Span[UInt8](
                    unsafe_ptr=sp, length=seg_len,
                )
            )
        )
    _ = external_call["free", NoneType](seg)
    _ = external_call["free", NoneType](buf)
    _ = external_call["fclose", c_int](f)
    return out^


def write_file_text(path: String, content: String) raises:
    """Write *content* (UTF-8) to *path*, truncating any existing file.

    Raises:
        Error: If the file cannot be opened or fully written.
    """
    var f = _fopen(path, "wb")
    if f == 0:
        raise Error("fsio: cannot open '" + path + "' for writing")
    var c_ = content.copy()
    var n = c_.byte_length()
    var written = external_call["fwrite", c_int](
        c_.as_c_string_slice(), c_int(1), c_int(n), f
    )
    _ = external_call["fclose", c_int](f)
    if Int(written) != n:
        raise Error(
            "fsio: short write to '" + path + "' ("
            + String(Int(written)) + "/" + String(n) + " bytes)"
        )


# ── Metadata ─────────────────────────────────────────────────────────────────


def file_size(path: String) raises -> Int:
    """Size of *path* in bytes, or ``-1`` when it does not exist.

    Existence is probed by opening for reading, which is also the only
    thing a rotation decision needs — no ``stat`` FFI surface, and the
    answer cannot go stale between the check and the rename.
    """
    var f = _fopen(path, "rb")
    if f == 0:
        return -1
    _ = external_call["fseek", c_int](f, c_int(0), c_int(2))
    var size = Int(external_call["ftell", c_int](f))
    _ = external_call["fclose", c_int](f)
    return size


def file_exists(path: String) raises -> Bool:
    """True when *path* is a readable file."""
    return file_size(path) >= 0


def rename_file(old_path: String, new_path: String) raises:
    """``rename(2)`` *old_path* → *new_path* (overwrites the target).

    Raises:
        Error: If libc reports failure (missing source, cross-device,
            or a permission problem).
    """
    var o = old_path.copy()
    var n = new_path.copy()
    var rc = Int(
        external_call["rename", c_int](
            o.as_c_string_slice(), n.as_c_string_slice()
        )
    )
    if rc != 0:
        raise Error(
            "fsio: cannot rename '" + old_path + "' to '" + new_path + "'"
        )


def remove_file(path: String) raises:
    """Delete *path*; a missing file is not an error.

    Silent-by-design: callers use this to drop a rotated-away backup
    whose existence depends on rotation history, and a log sink must
    never fail a write because a cleanup target was already gone.
    """
    var p = path.copy()
    _ = external_call["remove", c_int](p.as_c_string_slice())


# ── Handle-based appending ───────────────────────────────────────────────────


def open_append(path: String) raises -> UInt64:
    """Open *path* for appending (``"ab"``), creating it when absent.

    Returns the ``FILE*`` address; the caller owns it until
    :func:`close_handle`.

    Raises:
        Error: If the file cannot be opened.
    """
    var f = _fopen(path, "ab")
    if f == 0:
        raise Error("fsio: cannot open '" + path + "' for appending")
    return f


def write_handle(fp: UInt64, text: String) raises -> Int:
    """Append *text* to an open handle; returns the bytes written.

    Raises:
        Error: On a short write (disk full, ``EPIPE`` …).
    """
    var t = text.copy()
    var n = t.byte_length()
    if n == 0:
        return 0
    var written = Int(
        external_call["fwrite", c_int](
            t.as_c_string_slice(), c_int(1), c_int(n), fp
        )
    )
    if written != n:
        raise Error(
            "fsio: short write (" + String(written) + "/" + String(n)
            + " bytes)"
        )
    return written


def flush_handle(fp: UInt64):
    """Flush a handle's user-space buffer to the kernel."""
    _ = external_call["fflush", c_int](fp)


def close_handle(fp: UInt64):
    """Flush and close a handle obtained from :func:`open_append`."""
    _ = external_call["fclose", c_int](fp)
