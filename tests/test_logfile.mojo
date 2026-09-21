"""Tests for Nova file logging — size-rotating NDJSON sink.

Covers:
- Writing records to a configured log file (stderr + file fan-out)
- Rotation once the file exceeds ``max_bytes`` (``<path>.1`` appears)
- ``backup_count`` caps the number of retained rotated files
- ``log_close_file`` is idempotent and stops file writes
- Re-configuring with a new path replaces the previous sink
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.observability.logger import (
    log_configure_file,
    log_close_file,
    log_json,
    log_info,
    log_warn,
    log_error,
    fields_of_str,
)


# ── Helpers ──────────────────────────────────────────────────────────────

def assert_true(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def assert_contains(s: String, sub: String, msg: String) raises:
    if not _has_substring(s, sub):
        raise Error("FAIL: " + msg + " (missing '" + sub + "' in '" + s + "')")


def _has_substring(s: String, sub: String) -> Bool:
    var sn = s.byte_length()
    var subn = sub.byte_length()
    if subn > sn or subn == 0:
        return subn == 0
    var sp = s.unsafe_ptr()
    var sbp = sub.unsafe_ptr()
    for i in range(sn - subn + 1):
        var matched = True
        for j in range(subn):
            if sp.unsafe_offset(i + j)[] != sbp.unsafe_offset(j)[]:
                matched = False
                break
        if matched:
            return True
    return False


def _read_file(path: String) raises -> String:
    """Read a text file via Python interop (returns raw contents)."""
    var content = Python.evaluate("lambda p: open(p, encoding='utf-8').read()")(
        PythonObject(path)
    )
    return String(content)


def _path_exists(path: String) raises -> Bool:
    var exists = Python.evaluate(
        "lambda p: int(__import__('os').path.exists(p))"
    )(PythonObject(path))
    return Int(py=Python.int(exists)) == 1


def _remove_file(path: String) raises:
    """Remove *path* if it exists (ignore when absent)."""
    _ = Python.evaluate(
        "lambda p: (__import__('os').path.exists(p) and __import__('os').remove(p)) or True"
    )(PythonObject(path))


def _count_substring(s: String, sub: String) -> Int:
    """Number of non-overlapping occurrences of *sub* in *s*."""
    var hits = 0
    var start = 0
    while True:
        var at = _index_of_from(s, sub, start)
        if at < 0:
            break
        hits += 1
        start = at + sub.byte_length()
    return hits


def _index_of(s: String, sub: String) -> Int:
    """Byte offset of the first occurrence of *sub* in *s* (``-1`` when absent)."""
    return _index_of_from(s, sub, 0)


def _index_of_from(s: String, sub: String, start: Int) -> Int:
    """``_index_of`` searching only from byte offset *start* onwards."""
    var sn = s.byte_length()
    var subn = sub.byte_length()
    if subn == 0 or subn > sn or start < 0 or start > sn - subn:
        return -1
    var sp = s.unsafe_ptr()
    var sbp = sub.unsafe_ptr()
    for i in range(start, sn - subn + 1):
        var matched = True
        for j in range(subn):
            if sp.unsafe_offset(i + j)[] != sbp.unsafe_offset(j)[]:
                matched = False
                break
        if matched:
            return i
    return -1


def _all_lines_are_json(blob: String) raises -> Bool:
    """True when every non-empty line of *blob* parses as a JSON object.

    A truncated record (rotation that cut a line in half) fails here,
    which is exactly the failure a byte-counting rotator can produce.
    """
    var lines = Python.evaluate("lambda t: [l for l in t.split(chr(10)) if l.strip()]")(
        PythonObject(blob)
    )
    var n = Int(py=Python.int(Python.evaluate("lambda l: len(l)")(lines)))
    for i in range(n):
        # A malformed line raises out of ``json.loads``; swallow it so the
        # caller reports one readable FAIL instead of a Python traceback.
        try:
            var parsed = Int(
                py=Python.int(
                    Python.evaluate(
                        "lambda l, i: int(isinstance(__import__('json').loads(l[i]), dict))"
                    )(lines, Python.int(i))
                )
            )
            if parsed == 0:
                return False
        except e:
            return False
    return True


def _cleanup(*, base: String) raises:
    """Detach the sink and remove base + rotated backups."""
    log_close_file()
    _remove_file(base)
    _remove_file(base + ".1")
    _remove_file(base + ".2")
    _remove_file(base + ".3")
    _remove_file(base + ".4")
    _remove_file(base + ".5")


# ═══════════════════════════════════════════════════════════════════════
# Tests
# ═══════════════════════════════════════════════════════════════════════

def test_write_and_read() raises:
    var base = "/tmp/nova_logfile_write.log"
    _cleanup(base=base)
    log_configure_file(base, max_bytes=1024 * 1024, backup_count=2)
    log_info("hello file logger")
    log_warn("warning with field", fields_of_str("code", "42"))
    log_close_file()

    var content = _read_file(base)
    # Python json.dumps default separators produce spaces after ':' and ','.
    assert_contains(content, '"level": "info"', "info record written")
    assert_contains(content, "hello file logger", "info message present")
    assert_contains(content, '"level": "warn"', "warn record written")
    assert_contains(content, '"code": "42"', "structured field written")
    _cleanup(base=base)
    print("[PASS] write_and_read")


def test_rotation_creates_backup() raises:
    var base = "/tmp/nova_logfile_rotate.log"
    _cleanup(base=base)
    # Small max_bytes so a handful of records force rotation.
    log_configure_file(base, max_bytes=120, backup_count=2)
    for i in range(10):
        log_info("rotate-message-" + String(i))
    log_close_file()

    assert_true(_path_exists(base), "primary file exists after rotation")
    assert_true(_path_exists(base + ".1"), "rotated backup .1 exists")
    _cleanup(base=base)
    print("[PASS] rotation_creates_backup")


def test_backup_count_caps_files() raises:
    var base = "/tmp/nova_logfile_cap.log"
    _cleanup(base=base)
    # backup_count=1 → only .1 may exist, never .2.
    log_configure_file(base, max_bytes=80, backup_count=1)
    for i in range(30):
        log_info("cap-message-" + String(i))
    log_close_file()

    assert_true(_path_exists(base + ".1"), "backup .1 retained")
    assert_true(not _path_exists(base + ".2"), "backup .2 must NOT exist (count=1)")
    _cleanup(base=base)
    print("[PASS] backup_count_caps_files")


def test_close_stops_writes_and_idempotent() raises:
    var base = "/tmp/nova_logfile_close.log"
    _cleanup(base=base)
    log_configure_file(base, max_bytes=1024 * 1024, backup_count=2)
    log_info("before close")
    log_close_file()
    log_close_file()  # idempotent — must not raise

    var size_before = Int(
        py=Python.int(
            Python.evaluate("lambda p: __import__('os').path.getsize(p)")(
                PythonObject(base)
            )
        )
    )
    log_info("after close")  # must NOT hit the file
    var size_after = Int(
        py=Python.int(
            Python.evaluate("lambda p: __import__('os').path.getsize(p)")(
                PythonObject(base)
            )
        )
    )
    assert_true(size_after == size_before, "no writes after close")
    _cleanup(base=base)
    print("[PASS] close_stops_writes_and_idempotent")


def test_reconfigure_replaces_sink() raises:
    var base1 = "/tmp/nova_logfile_re1.log"
    var base2 = "/tmp/nova_logfile_re2.log"
    _cleanup(base=base1)
    _cleanup(base=base2)
    log_configure_file(base1, max_bytes=1024 * 1024, backup_count=2)
    log_info("to first")
    log_configure_file(base2, max_bytes=1024 * 1024, backup_count=2)
    log_info("to second")
    log_close_file()

    var c1 = _read_file(base1)
    var c2 = _read_file(base2)
    assert_contains(c1, "to first", "first sink got its record")
    assert_true(not _has_substring(c1, "to second"), "first sink closed after reconfigure")
    assert_contains(c2, "to second", "second sink got its record")
    _cleanup(base=base1)
    _cleanup(base=base2)
    print("[PASS] reconfigure_replaces_sink")


def test_rotation_preserves_records() raises:
    """Rotation splits the stream — it must not lose, duplicate or cut records."""
    var base = "/tmp/nova_logfile_preserve.log"
    _cleanup(base=base)
    log_configure_file(base, max_bytes=120, backup_count=2)
    for i in range(10):
        log_info("preserve-" + String(i))
    log_close_file()

    # Gather every surviving shard into one blob.
    var blobs = List[String]()
    var names = List[String]()
    names.append(base)
    names.append(base + ".1")
    names.append(base + ".2")
    for i in range(3):
        if _path_exists(names[i]):
            blobs.append(_read_file(names[i]))
    assert_true(len(blobs) >= 2, "rotation produced more than one shard")

    var joined = String("")
    for i in range(len(blobs)):
        joined += blobs[i]

    # 1) The newest record survives — rotation must never drop fresh data.
    assert_true(
        _count_substring(joined, "preserve-9") == 1,
        "newest record kept after rotation",
    )
    # 2) No record is duplicated: a rotation that re-appends the tail of the
    #    previous file (or reopens without truncating) shows up here.
    for i in range(10):
        var msg = "preserve-" + String(i)
        assert_true(
            _count_substring(joined, msg) <= 1,
            "record '" + msg + "' not duplicated across shards",
        )
    # 3) No record cut in half — every line is still a whole JSON object.
    for i in range(len(blobs)):
        assert_true(_all_lines_are_json(blobs[i]), "shard has only whole records")
    _cleanup(base=base)
    print("[PASS] rotation_preserves_records")


# ── Runner ───────────────────────────────────────────────────────────────

def main() raises:
    # Ensure we start without a leftover file sink (idempotent close).
    log_close_file()

    test_write_and_read()
    test_rotation_creates_backup()
    test_backup_count_caps_files()
    test_close_stops_writes_and_idempotent()
    test_reconfigure_replaces_sink()
    test_rotation_preserves_records()

    print("")
    print("All logfile tests passed!")
