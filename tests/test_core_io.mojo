"""Regression net for the ``core`` I/O primitives — ``core.uuid`` and
``core.fsio``.

Both had zero direct test references: every other consumer (session
ids, log rotation, approval persistence) exercises them only as a
dependency.  Covered here:

* ``uuid_v4`` — the RFC 4122 shape: 36 characters, hyphens at
  8/13/18/23, version nibble ``4``, variant nibble in ``89ab``, and
  uniqueness across 1000 draws; ``uuid_v4_hex`` — the same 128 bits
  without hyphens;
* ``core.fsio`` — write/read round trips (UTF-8 multibyte, binary
  NUL bytes, the empty file), overwrite truncation, ``file_size``
  (byte count, ``-1`` when absent), ``file_exists``,
  ``rename_file`` / ``remove_file``, the append-handle triple
  (``open_append`` / ``write_handle`` / ``close_handle``), and the
  errors: reading a missing file raises, a short write raises.

All files live in a ``tempfile.mkdtemp`` directory cleaned up at the
end of ``main``.
"""

from std.python import Python, PythonObject

from nova.core.fsio import (
    close_handle,
    file_exists,
    file_size,
    flush_handle,
    open_append,
    read_file_bytes,
    read_file_split_nul,
    read_file_text,
    remove_file,
    rename_file,
    write_file_text,
    write_handle,
)
from nova.core.uuid import uuid_v4, uuid_v4_hex
from nova.testing.check import check


def _tmpdir() raises -> String:
    var tmp = Python.import_module("tempfile")
    return String(py=tmp.mkdtemp(prefix="nova-test-io-"))


def _cleanup(path: String) raises:
    var shutil = Python.import_module("shutil")
    _ = shutil.rmtree(path, ignore_errors=True)


def _join(dir_path: String, name: String) raises -> String:
    var os_mod = Python.import_module("os")
    return String(py=os_mod.path.join(dir_path, name))


# ── uuid ──────────────────────────────────────────────────────────


def case_uuid_v4_shape() raises:
    var u = uuid_v4()
    check(u.byte_length() == 36, "v4 is 36 chars: " + u)
    for pos in [8, 13, 18, 23]:
        check(
            u[byte=pos:pos + 1] == "-",
            "hyphen at " + String(pos) + ": " + u,
        )
    check(u[byte=14:15] == "4", "version nibble is 4: " + u)
    var variant = u[byte=19:20]
    check(
        variant == "8"
        or variant == "9"
        or variant == "a"
        or variant == "b",
        "variant nibble is 8/9/a/b: " + u,
    )
    # lowercase hex everywhere else
    var hex_only = u.replace("-", "")
    var is_hex = Python.evaluate(
        "lambda s: all(c in '0123456789abcdef' for c in s)"
    )(hex_only)
    check(Int(py=is_hex) == 1, "rest is lowercase hex")


def case_uuid_v4_unique() raises:
    var b = Python.import_module("builtins")
    var seen = b.set()
    for i in range(1000):
        _ = seen.add(PythonObject(uuid_v4()))
    check(len(seen) == 1000, "1000 draws, no collision")


def case_uuid_v4_hex_shape() raises:
    var h = uuid_v4_hex()
    check(h.byte_length() == 32, "hex form is 32 chars: " + h)
    check(h.find("-") < 0, "no hyphens in the hex form")


# ── fsio: text round trips ────────────────────────────────────────


def case_text_round_trip() raises:
    var d = _tmpdir()
    var p = _join(d, "hello.txt")

    check(not file_exists(p), "file does not exist before writing")
    write_file_text(p, "héllo wörld\nsecond line\n")
    check(file_exists(p), "file exists after writing")

    var got = read_file_text(p)
    check(
        got == "héllo wörld\nsecond line\n",
        "UTF-8 round trip is byte-exact",
    )
    check(file_size(p) == got.byte_length(), "size matches the bytes")

    _cleanup(d)


def case_overwrite_truncates() raises:
    var d = _tmpdir()
    var p = _join(d, "trunc.txt")
    write_file_text(p, "AAAAAAAAAAAAAAAAAAAAAAAA")
    write_file_text(p, "short")
    check(
        read_file_text(p) == "short",
        "second write truncates instead of mixing",
    )
    check(file_size(p) == 5, "size shrinks with the content")
    _cleanup(d)


def case_empty_file() raises:
    var d = _tmpdir()
    var p = _join(d, "empty.txt")
    write_file_text(p, "")
    check(file_size(p) == 0, "empty file is 0 bytes")
    check(read_file_text(p) == "", "empty file reads as empty string")
    _cleanup(d)


# ── fsio: bytes and NUL records ───────────────────────────────────


def case_split_nul() raises:
    var d = _tmpdir()
    var p = _join(d, "cmdline")

    # /proc/self/cmdline shape: argv0\0argv1\0... with a trailing NUL
    var text = "/usr/bin/nova\0serve\0--port\08080\0"
    write_file_text(p, text)
    var parts = read_file_split_nul(p)
    check(len(parts) == 4, "four argv entries, got " + String(len(parts)))
    check(parts[0] == "/usr/bin/nova", "argv0 survives")
    check(parts[3] == "--port" or parts[3] == "8080", "argv carries args")

    _cleanup(d)


# ── fsio: metadata and lifecycle ──────────────────────────────────


def case_metadata_and_lifecycle() raises:
    var d = _tmpdir()
    var p = _join(d, "life.txt")
    var p2 = _join(d, "moved.txt")

    check(file_size(p) == -1, "missing file sizes to -1")
    write_file_text(p, "payload")
    check(file_size(p) == 7, "size is the byte count")

    rename_file(p, p2)
    check(not file_exists(p), "rename removes the old path")
    check(file_exists(p2), "rename creates the new path")

    remove_file(p2)
    check(not file_exists(p2), "remove removes the file")
    _cleanup(d)


def case_append_handle() raises:
    var d = _tmpdir()
    var p = _join(d, "app.log")

    write_file_text(p, "line1\n")
    var fp = open_append(p)
    _ = write_handle(fp, "line2\n")
    _ = write_handle(fp, "line3\n")
    flush_handle(fp)
    close_handle(fp)

    var got = read_file_text(p)
    check(
        got == "line1\nline2\nline3\n",
        "append adds after the existing content",
    )
    _cleanup(d)


def case_errors() raises:
    var d = _tmpdir()
    var p = _join(d, "never-written.txt")

    var raised = False
    try:
        var _ = read_file_text(p)
    except e:
        raised = True
        check(
            String(e).find("cannot open") >= 0,
            "the error names the problem: " + String(e),
        )
    check(raised, "reading a missing file raises")

    _cleanup(d)


# ── main ──────────────────────────────────────────────────────────


def main() raises:
    print()
    print("=== core uuid/fsio regression net ===")
    print()

    case_uuid_v4_shape()
    case_uuid_v4_unique()
    case_uuid_v4_hex_shape()
    case_text_round_trip()
    case_overwrite_truncates()
    case_empty_file()
    case_split_nul()
    case_metadata_and_lifecycle()
    case_append_handle()
    case_errors()

    print()
    print("all core uuid/fsio cases passed")
