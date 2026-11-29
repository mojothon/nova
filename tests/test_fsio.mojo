"""``core/fsio`` — the libc-backed file helpers, previously
compile-only.

Every case works in a fresh temp directory: text/byte round-trips,
truncation, the NUL-split shapes ``/proc/self/cmdline`` needs
(including the >chunk-segment realloc path), and the metadata
helpers' missing-file contract.
"""

from std.collections import List
from std.python import Python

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
from nova.testing.check import check


def _tmpdir() raises -> String:
    return String(py=Python.import_module("tempfile").mkdtemp())


def _join(dir: String, name: String) raises -> String:
    return String(py=Python.import_module("os").path.join(dir, name))


def _write_raw(path: String, data: String) raises:
    """Write *data* verbatim (escapes already resolved) as bytes."""
    _ = Python.evaluate("lambda p, d: open(p, 'wb').write(d.encode('utf-8'))")(path, data)


def case_text_roundtrip_utf8() raises:
    var d = _tmpdir()
    var p = _join(d, "note.txt")
    var text = "h\u00e9llo \u4e16\u754c\n"
    write_file_text(p, text)
    check(read_file_text(p) == text, "text survives the round trip")
    check(file_size(p) == text.byte_length(), "size counts bytes, not chars")
    check(file_size(p) > 8, "multibyte chars take more than one byte each")
    check(file_exists(p), "a just-written file exists")


def case_write_truncates() raises:
    var d = _tmpdir()
    var p = _join(d, "trunc.txt")
    write_file_text(p, "aaaaaaaaaaaaaaaaaaaa")
    write_file_text(p, "bb")
    check(read_file_text(p) == "bb", "the second write replaces the first")
    check(file_size(p) == 2, "no tail from the longer first write")


def case_empty_file() raises:
    var d = _tmpdir()
    var p = _join(d, "empty.txt")
    write_file_text(p, "")
    check(read_file_text(p) == "", "empty text reads back empty")
    check(len(read_file_bytes(p)) == 0, "empty bytes reads back empty")
    check(len(read_file_split_nul(p)) == 0, "empty file splits into no segments")
    check(file_exists(p), "an empty file still exists")
    check(file_size(p) == 0, "an empty file is zero bytes")


def case_read_bytes_values() raises:
    var d = _tmpdir()
    var p = _join(d, "abc.bin")
    write_file_text(p, "ABC")
    var b = read_file_bytes(p)
    check(len(b) == 3, "three bytes in, three out")
    check(b[0] == 65 and b[1] == 66 and b[2] == 67, "the bytes are A, B, C")


def case_split_nul_shapes() raises:
    """``argv0\0argv1\0`` shapes: trailing NUL dropped, empty segments
    dropped, a missing trailing NUL still emits the last segment."""
    var d = _tmpdir()
    var p = _join(d, "cmdline")

    _write_raw(p, "a\0b\0")
    var two = read_file_split_nul(p)
    check(len(two) == 2, "two segments, got " + String(len(two)))

    _write_raw(p, "a\0\0b")
    var gap = read_file_split_nul(p)
    check(len(gap) == 2, "an empty segment is dropped, got " + String(len(gap)))
    check(gap[0] == "a" and gap[1] == "b", "the non-empty segments survive")

    _write_raw(p, "abc")
    var one = read_file_split_nul(p)
    check(len(one) == 1 and one[0] == "abc", "no NUL means one segment")

    _write_raw(p, "\u65e5\u672c\0x")
    var utf8 = read_file_split_nul(p)
    check(len(utf8) == 2, "multibyte segments split on NUL")
    check(utf8[0].byte_length() == 6, "two three-byte chars survive")


def case_split_nul_crosses_chunk_boundary() raises:
    """A 5000-byte segment crosses the 4096 chunk and forces the
    segment buffer to grow — the realloc path is only reachable with
    a segment larger than one chunk."""
    var d = _tmpdir()
    var p = _join(d, "big")
    var big = String()
    for _ in range(5000):
        big += "z"
    _write_raw(p, "a\0" + big + "\0b")
    var parts = read_file_split_nul(p)
    check(len(parts) == 3, "three segments, got " + String(len(parts)))
    check(parts[0] == "a", "the short first segment")
    check(parts[1].byte_length() == 5000, "the big segment keeps its length, got " + String(parts[1].byte_length()))
    check(parts[2] == "b", "the tail after a big segment survives")


def case_metadata_and_moves() raises:
    var d = _tmpdir()
    var missing = _join(d, "nope.txt")
    check(file_size(missing) == -1, "a missing file measures -1")
    check(not file_exists(missing), "a missing file does not exist")

    var p = _join(d, "one.txt")
    write_file_text(p, "payload")
    var moved = _join(d, "two.txt")
    rename_file(p, moved)
    check(not file_exists(p), "the old name is gone after rename")
    check(read_file_text(moved) == "payload", "the content travels with the rename")

    remove_file(moved)
    check(not file_exists(moved), "remove deletes")
    remove_file(moved)  # silent by design: a missing file is not an error
    check(not file_exists(moved), "a second remove is still silent")


def case_append_handle() raises:
    var d = _tmpdir()
    var p = _join(d, "log.txt")
    var fp = open_append(p)
    var n1 = write_handle(fp, "first ")
    check(n1 == 6, "write_handle reports the bytes written, got " + String(n1))
    check(write_handle(fp, "") == 0, "an empty append writes zero bytes")
    var n2 = write_handle(fp, "second")
    check(n2 == 6, "the second append reports six")
    flush_handle(fp)
    close_handle(fp)
    check(read_file_text(p) == "first second", "appends land in order")

    var fp2 = open_append(p)
    _ = write_handle(fp2, " third")
    close_handle(fp2)
    check(read_file_text(p) == "first second third", "reopening keeps appending")


def _open_msg_ok(msg: String, path: String) raises:
    check(
        msg.startswith("fsio: cannot open '") and msg.find(path) >= 0,
        "the error names the path: " + msg,
    )


def case_cannot_open_names_path() raises:
    """Every reader/writer raises fsio: cannot open naming the path."""
    var missing = "/tmp/nova-fsio-missing-no-such-dir/f"
    var caught = False
    try:
        _ = read_file_text(missing)
    except e:
        caught = True
        _open_msg_ok(String(e), missing)
    check(caught, "read_file_text on a missing path raises")

    caught = False
    try:
        _ = read_file_bytes(missing)
    except e:
        caught = True
        _open_msg_ok(String(e), missing)
    check(caught, "read_file_bytes on a missing path raises")

    caught = False
    try:
        _ = read_file_split_nul(missing)
    except e:
        caught = True
        _open_msg_ok(String(e), missing)
    check(caught, "read_file_split_nul on a missing path raises")

    caught = False
    try:
        write_file_text("/tmp/nova-fsio-missing-no-such-dir/f", "x")
    except e:
        caught = True
        _open_msg_ok(String(e), "/tmp/nova-fsio-missing-no-such-dir/f")
    check(caught, "write_file_text into a missing directory raises")

    caught = False
    try:
        _ = open_append("/tmp/nova-fsio-missing-no-such-dir/f")
    except e:
        caught = True
        _open_msg_ok(String(e), "/tmp/nova-fsio-missing-no-such-dir/f")
    check(caught, "open_append into a missing directory raises")


def main() raises:
    case_cannot_open_names_path()
    case_text_roundtrip_utf8()
    case_write_truncates()
    case_empty_file()
    case_read_bytes_values()
    case_split_nul_shapes()
    case_split_nul_crosses_chunk_boundary()
    case_metadata_and_moves()
    case_append_handle()
    print("all fsio cases passed")
