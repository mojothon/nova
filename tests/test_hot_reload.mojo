"""Tests for nova.cli.dev — DevServer struct and file snapshot utilities."""

from std.python import Python, PythonObject
from std.collections import List

from nova.cli.dev import DevServer, FileSnapshot


def assert_true(cond: Bool, msg: String = "") raises:
    if not cond:
        raise Error("ASSERTION FAILED" + (" — " + msg if msg != "" else ""))


def assert_equal_int(a: Int, b: Int, msg: String = "") raises:
    if a != b:
        var _py_str = Python.evaluate("lambda v: str(v)")
        var s = String(_py_str(Python.int(a))) + " != " + String(_py_str(Python.int(b)))
        raise Error("ASSERTION FAILED: " + s + ((" — " + msg) if msg != "" else ""))


def assert_equal_str(a: String, b: String, msg: String = "") raises:
    if a != b:
        raise Error("ASSERTION FAILED: '" + a + "' != '" + b + "'" + ((" — " + msg) if msg != "" else ""))


# ── Tests: FileSnapshot ────────────────────────────────────────────────


def test_snapshot_create() raises:
    var snap = FileSnapshot("src/main.mojo", 1234567.89, 4096)
    assert_equal_str(snap.path, "src/main.mojo")
    assert_equal_int(snap.size, 4096)


def test_snapshot_copy() raises:
    var s1 = FileSnapshot("a.mojo", 100.0, 200)
    var s2 = s1.copy()
    assert_equal_str(s2.path, "a.mojo")
    assert_equal_int(s2.size, 200)


# ── Tests: DevServer ──────────────────────────────────────────────────


def _make_watch_tmp() raises -> List[String]:
    var d = List[String]()
    d.append("/tmp/nova_hot_reload_probe")
    return d^


def _write_file(path: String, contents: String) raises:
    var builtins = Python.import_module("builtins")
    var f = builtins.open(PythonObject(path), PythonObject("w"))
    _ = f.write(PythonObject(contents))
    _ = f.close()


def _make_cmd() raises -> List[String]:
    var cmd = List[String]()
    cmd.append("nova")
    cmd.append("serve")
    cmd.append("app.mojo")
    return cmd^


def _make_watch_dirs() raises -> List[String]:
    var dirs = List[String]()
    dirs.append("src/")
    return dirs^


def _make_watch_tests() raises -> List[String]:
    var dirs = List[String]()
    dirs.append("tests/")
    return dirs^


def test_devserver_create() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_dirs())
    assert_equal_int(len(dev._cmd), 3)
    assert_equal_str(dev._cmd[0], "nova")


def test_devserver_set_poll_interval() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_dirs())
    dev.set_poll_interval(0.5)
    assert_true(dev._poll_interval > 0.49, "interval ~0.5")


def test_devserver_add_exclude() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_dirs())
    dev.add_exclude("__pycache__")
    dev.add_exclude(".pyc")
    dev.add_exclude(".db")
    assert_equal_int(len(dev._exclude_patterns), 3)


def test_devserver_cmd_to_py_list() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_dirs())
    var py_list = dev._cmd_to_py_list()
    var _len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=Python.int(_len(py_list)))
    assert_equal_int(n, 3)


# ── Tests: File scanning (partial) ────────────────────────────────────


def test_devserver_build_snapshot() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_tests())
    dev._build_snapshot()
    var _len = Python.evaluate("lambda x: len(x)")
    var n = Int(py=Python.int(_len(dev._snapshots)))
    assert_true(n > 0, "snapshot captures test files")


def test_devserver_has_changes_detects_edit() raises:
    """An edit after the snapshot must actually be seen.

    ``_has_changes`` wraps its whole body in ``except: pass``, so a broken
    snapshot value would switch change detection *off* silently — the
    no-change test would stay green while hot reload quietly did nothing.
    This pins the True side, and pins it through file *size* so it cannot
    go flaky on filesystem timestamp granularity.
    """
    var watch = "/tmp/nova_hot_reload_probe"
    var path = watch + "/watched.txt"
    try:
        Python.import_module("os").makedirs(PythonObject(watch))
    except:
        pass
    _write_file(path, "aaa")

    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_tmp())
    dev._build_snapshot()
    assert_true(not dev._has_changes(), "stable right after snapshot")

    # Longer contents => different size even if mtime lands on the same tick.
    _write_file(path, "aaa and considerably more content")
    assert_true(
        dev._has_changes(), "edit after snapshot must be detected"
    )

    dev._build_snapshot()
    assert_true(not dev._has_changes(), "rescan must clear the change")

    try:
        Python.import_module("os").remove(PythonObject(path))
        Python.import_module("os").rmdir(PythonObject(watch))
    except:
        pass


def test_devserver_has_changes_no_change() raises:
    var dev = DevServer.from_cmd(_make_cmd(), _make_watch_tests())
    dev._build_snapshot()
    var has_changed = dev._has_changes()
    assert_true(not has_changed, "no changes immediately after snapshot")


# ── Test runner ───────────────────────────────────────────────────────




def test_devserver_exclude_and_detect() raises:
    """Exclude patterns keep files out; new files and mtime bumps count.

    Three contracts in one workspace: an excluded ``.log`` file never
    enters the snapshot (the ``find != -1`` match and the ``skip``
    branch must both agree); a file created AFTER the snapshot is a
    change (the ``prev is None`` arm); rewriting a file with the
    SAME byte length still counts (mtime-only divergence — the
    ``or`` in ``mtime_changed or size_changed`` is load-bearing).
    """
    var tmp = Python.import_module("tempfile").mkdtemp(
        prefix="nova_dev_exclude_",
    )
    var root = String(py=tmp)
    _write_file(root + "/app.mojo", "fn main() {}")
    _write_file(root + "/noise.log", "junk")

    var dirs = List[String]()
    dirs.append(root)
    var dev = DevServer.from_cmd(_make_cmd(), dirs^)
    dev.add_exclude(".log")
    dev._build_snapshot()

    var key_log = Python.evaluate("lambda r, n: __import__('os').path.join(r, n)")(tmp, "noise.log")
    var has_log = Python.evaluate("lambda d, k: k in d")(dev._snapshots, key_log)
    assert_true(
        Int(py=Python.int(has_log)) == 0,
        "excluded .log file must not be tracked",
    )
    var key_app = Python.evaluate("lambda r, n: __import__('os').path.join(r, n)")(tmp, "app.mojo")
    var has_app = Python.evaluate("lambda d, k: k in d")(dev._snapshots, key_app)
    assert_true(
        Int(py=Python.int(has_app)) == 1,
        "the watched source file IS tracked",
    )

    # new file after snapshot
    _write_file(root + "/extra.mojo", "fn extra() {}")
    assert_true(dev._has_changes(), "a new file is a change")

    # mtime-only change: same byte length, different bytes
    _ = Python.evaluate("lambda m: m.sleep(0.05)")(Python.import_module("time"))
    _write_file(root + "/app.mojo", "fn main() {}~")
    assert_true(
        dev._has_changes(),
        "same-size rewrite still counts (mtime-only)",
    )

def main() raises:
    var tests = List[String]()
    tests.append("test_snapshot_create")
    tests.append("test_snapshot_copy")
    tests.append("test_devserver_create")
    tests.append("test_devserver_set_poll_interval")
    tests.append("test_devserver_add_exclude")
    tests.append("test_devserver_cmd_to_py_list")
    tests.append("test_devserver_build_snapshot")
    tests.append("test_devserver_has_changes_no_change")
    tests.append("test_devserver_has_changes_detects_edit")
    tests.append("test_devserver_exclude_and_detect")

    var passed = 0
    var failed = 0
    var _out = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")

    for i in range(len(tests)):
        var name = tests[i]
        try:
            if name == "test_snapshot_create":
                test_snapshot_create()
            elif name == "test_devserver_exclude_and_detect":
                test_devserver_exclude_and_detect()
            if name == "test_snapshot_copy":
                test_snapshot_copy()
            if name == "test_devserver_create":
                test_devserver_create()
            if name == "test_devserver_set_poll_interval":
                test_devserver_set_poll_interval()
            if name == "test_devserver_add_exclude":
                test_devserver_add_exclude()
            if name == "test_devserver_cmd_to_py_list":
                test_devserver_cmd_to_py_list()
            if name == "test_devserver_build_snapshot":
                test_devserver_build_snapshot()
            if name == "test_devserver_has_changes_no_change":
                test_devserver_has_changes_no_change()
            if name == "test_devserver_has_changes_detects_edit":
                test_devserver_has_changes_detects_edit()
            passed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  PASS: " + name + "\n"))
        except:
            failed += 1
            var _out2 = Python.evaluate("lambda s: __import__('sys').stdout.write(s)")
            _ = _out2(PythonObject("  FAIL: " + name + "\n"))

    var _py_str = Python.evaluate("lambda v: str(v)")
    var total = passed + failed
    _ = _out(PythonObject(
        "\nResults: " + String(_py_str(PythonObject(passed))) + "/"
        + String(_py_str(PythonObject(total))) + " passed\n"
    ))

    # Counted failures are worthless unless they reach the runner: every
    # segment is judged by this process's exit status (run_tests.sh sets
    # -o pipefail), so reporting "22/23" while exiting 0 keeps a red suite
    # green. Raise instead of silently returning.
    if failed > 0:
        raise Error(String(failed) + "/" + String(total) + " tests failed")
