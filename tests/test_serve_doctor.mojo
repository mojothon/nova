# ── nova serve --doctor: pre-flight diagnostics contract ─────────────
#
# What makes the doctor safe to run against a live deployment is what
# it *doesn't* do: it never binds the port, never forks anything and
# never imports (compiles/runs) the application.  Those three promises
# are asserted here, alongside the report shape (checks[] with detail +
# fix) and the exit-code contract ("0 = a real serve would come up").
#
# Run: pixi run mojo run -I src tests/test_serve_doctor.mojo

from std.collections import List
from std.python import Python, PythonObject

from flare.net import SocketAddr

from nova.cli.doctor import (
    _count_of,
    _find_on_path,
    _int_after,
    _json_bool,
    _json_str,
    _json_value,
    _port_accepting,
    build_report,
)
from nova.cli.options import ServeOptions
from nova.http import HttpServer
from nova.testing.check import check

comptime FREE_PORT: Int = 18502
"""Port nothing listens on during this suite."""
comptime BUSY_PORT: Int = 18501
"""Port this suite binds itself to fake a stale server."""
comptime REAL_ENTRY: String = "src/main.mojo"
"""A real, servable entry file (the framework's own demo app)."""


def _dict_has(doc: PythonObject, key: String) raises -> Bool:
    """``True`` when *doc* contains *key*."""
    return Bool(
        py=Python.evaluate("lambda d, k: k in d")(doc, PythonObject(key))
    )


def _json_of(raw: String) raises -> PythonObject:
    """Parse *raw* as JSON — the report must be machine-readable."""
    var json_mod = Python.import_module("json")
    return json_mod.loads(PythonObject(raw))


def _report(var opts: ServeOptions) raises -> PythonObject:
    """Build a report for *opts* and return it parsed as JSON."""
    var report = build_report(opts^)
    return _json_of(report.to_json())


def _status_of(doc: PythonObject, name: String) raises -> String:
    """Status of the check called *name*; empty when absent."""
    var checks = doc["checks"]
    var n = Int(py=Python.import_module("builtins").len(checks))
    for i in range(n):
        if String(checks[i]["name"]) == name:
            return String(checks[i]["status"])
    return ""


def _bool_field(doc: PythonObject, section: String, key: String) raises -> String:
    """Read a boolean report field as the string ``"true"``/``"false"``."""
    var value = doc[section][key]
    return String(
        py=Python.evaluate("lambda v: 'true' if v else 'false'")(value)
    )


def _detail_of(doc: PythonObject, name: String) raises -> String:
    """Detail of the check called *name*; empty when absent."""
    var checks = doc["checks"]
    var n = Int(py=Python.import_module("builtins").len(checks))
    for i in range(n):
        if String(checks[i]["name"]) == name:
            return String(checks[i]["detail"])
    return ""


def _tmp_entry(body: String) raises -> String:
    """Write *body* to a temp file and return its path."""
    var tempfile = Python.import_module("tempfile")
    var os = Python.import_module("os")
    var fd_path = Python.evaluate(
        "lambda t: t.mkstemp(suffix='.mojo', prefix='nova_doctor_')"
    )(tempfile)
    var fd = fd_path[0]
    var path = String(fd_path[1])
    _ = Python.evaluate("lambda o, f, b: o.write(f, b.encode())")(
        os, fd, PythonObject(body)
    )
    _ = Python.evaluate("lambda o, f: o.close(f)")(os, fd)
    return path


def _remove_file(path: String) raises:
    """Delete *path*, ignoring errors."""
    _ = Python.evaluate("lambda o, p: o.remove(p) if o.path.exists(p) else None")(
        Python.import_module("os"), PythonObject(path)
    )


def test_report_shape() raises:
    """The report carries platform, interpreter, app, topology, checks."""
    var doc = _report(ServeOptions(port=FREE_PORT, entry=REAL_ENTRY))

    var sections = List[String]()
    sections.append("platform")
    sections.append("interpreter")
    sections.append("app")
    sections.append("topology")
    sections.append("checks")
    sections.append("summary")
    for i in range(len(sections)):
        check(
            _dict_has(doc, sections[i]),
            "report must contain the '" + sections[i] + "' section",
        )

    check(
        Int(py=Python.import_module("builtins").len(doc["checks"])) > 0,
        "report must contain at least one check",
    )
    check(
        String(doc["app"]["inspected"]) == "static",
        "the app must be inspected statically, not imported",
    )
    check(
        _bool_field(doc, "app", "imported") == "false",
        "the report must state that the app was not imported",
    )


def test_every_check_carries_detail_and_fix() raises:
    """Every check[] entry has name, status, detail and fix."""
    var opts = ServeOptions(port=FREE_PORT, entry="nope/missing.mojo")
    var doc = _report(opts^)
    var checks = doc["checks"]
    var n = Int(py=Python.import_module("builtins").len(checks))

    var keys = List[String]()
    keys.append("name")
    keys.append("status")
    keys.append("detail")
    keys.append("fix")
    for i in range(n):
        var entry = checks[i]
        for j in range(len(keys)):
            check(
                _dict_has(entry, keys[j]),
                "check " + String(i) + " must carry '" + keys[j] + "'",
            )
        var status = String(entry["status"])
        check(
            status == "pass" or status == "warn" or status == "fail",
            "check " + String(entry["name"]) + " has status '" + status + "'",
        )


def test_healthy_startup_exits_zero() raises:
    """A servable entry on a free port: nothing would stop the serve."""
    check(
        not _port_accepting(FREE_PORT),
        "port " + String(FREE_PORT) + " must be free for this test",
    )
    var opts = ServeOptions(port=FREE_PORT, entry=REAL_ENTRY)
    var report = build_report(opts^)
    check(
        not report.failed(),
        "a servable entry must not report a blocking failure",
    )
    check(report.exit_code() == 0, "exit code must be 0 when nothing blocks")


def test_missing_entry_fails() raises:
    """A missing entry is a blocking failure — and still yields a report."""
    var opts = ServeOptions(port=FREE_PORT, entry="does/not/exist.mojo")
    var report = build_report(opts^)

    check(report.failed(), "a missing entry must fail the doctor")
    check(report.exit_code() == 1, "a blocking failure must exit 1")

    var doc = _json_of(report.to_json())
    check(
        _status_of(doc, "entry-file") == "fail",
        "the entry-file check must fail",
    )
    check(
        _detail_of(doc, "entry-file").byte_length() > 0,
        "a failed check must explain itself in 'detail'",
    )


def test_busy_port_fails() raises:
    """An occupied port fails the way a real bind failure would."""
    # Bound by *this* process, so the doctor's connect probe answers.
    var server = HttpServer.bind(SocketAddr.localhost(UInt16(BUSY_PORT)))
    var opts = ServeOptions(port=BUSY_PORT, entry=REAL_ENTRY)
    var report = build_report(opts^)

    check(report.failed(), "an occupied port must fail the doctor")
    var doc = _json_of(report.to_json())
    check(
        _status_of(doc, "port-free") == "fail",
        "the port-free check must report 'fail'",
    )
    check(
        _detail_of(doc, "port-free").find("already accepting") >= 0,
        "the port-free detail must say the port is taken",
    )
    # The listener outlived the doctor: proves the probe never bound the
    # port itself (a bind would have stolen or shadowed it).
    check(
        _port_accepting(BUSY_PORT),
        "the test listener must still own the port after the doctor ran",
    )
    _ = server


def test_doctor_never_binds() raises:
    """After doctoring a free port, the port is still free."""
    check(
        not _port_accepting(FREE_PORT),
        "port " + String(FREE_PORT) + " must start free",
    )
    var opts = ServeOptions(port=FREE_PORT, entry=REAL_ENTRY)
    _ = build_report(opts^)
    check(
        not _port_accepting(FREE_PORT),
        "the doctor must not leave a listener behind",
    )


def test_doctor_never_imports_the_app() raises:
    """An un-compilable entry still gets a report — it is never run.

    If the doctor imported (compiled/executed) the entry, this file
    would blow up instead of producing a report; that is exactly the
    side effect a diagnostics tool must not have.
    """
    var path = _tmp_entry("this is not valid mojo @@@ {{{ completely bogus\n")
    try:
        var opts = ServeOptions(port=FREE_PORT, entry=path)
        var report = build_report(opts^)
        var doc = _json_of(report.to_json())

        check(
            _bool_field(doc, "app", "found") == "true",
            "the entry file itself should be reported as found",
        )
        check(
            _bool_field(doc, "app", "imported") == "false",
            "the app must never be imported",
        )
        check(
            _bool_field(doc, "app", "declares_app") == "false",
            "a bogus entry declares no app",
        )
        check(
            _status_of(doc, "app-declared") == "fail",
            "a bogus entry must fail the app-declared check",
        )
    finally:
        _remove_file(path)


def test_json_escaping_and_value_literals() raises:
    """The JSON renderers, unit-pinned: escaping, literal passthrough.

    Report-level tests parse ``to_json()`` with ``json.loads`` — good
    for gross breakage, but the docs are mostly ASCII, so none of the
    escape branches was ever exercised, and a literal value ("8000",
    "true") rendered quoted instead of bare would still parse (it just
    changes the TYPE, which nothing checked).  Each branch gets a
    witness here.
    """
    # 1. _json_str: backslash, quote, \n, \t, \r all round-trip.  The
    #    backslash must be escaped FIRST — a reordered escape doubles
    #    the backslash the quote-escape inserts.
    var nasty = "a\\b\"c\nd\te\rf"
    var parsed = _json_of(_json_str(nasty))
    check(String(parsed) == nasty, "the escaped string must round-trip")

    # 2. _json_value: bare for JSON literals, quoted otherwise.  Quoting
    #    "8000" would flip the report field's TYPE, not its validity.
    check(_json_value("true") == "true", "a bool literal stays bare")
    check(_json_value("false") == "false", "false stays bare")
    check(_json_value("null") == "null", "null stays bare")
    check(_json_value("8000") == "8000", "an integer literal stays bare")
    check(_json_value("True") == "\"True\"", "a non-literal is quoted")
    check(_json_value("") == "\"\"", "the empty string is quoted")
    check(_json_bool(True) == "true", "bool renderer true")
    check(_json_bool(False) == "false", "bool renderer false")

    # 3. _int_after: digits, Mojo's '_' digit separator, and the two
    #    default fallbacks.
    check(
        _int_after("graceful_shutdown_ms=10_000 ms", "graceful_shutdown_ms=", 0)
        == 10000,
        "the digit separator must be tolerated",
    )
    check(_int_after("abc=12x", "abc=", 0) == 12, "digits stop at non-digit")
    check(_int_after("nothing here", "=", 7) == 7, "missing marker -> default")
    check(_int_after("k=", "k=", 9) == 9, "marker without digits -> default")




def _check_text(doc: PythonObject, name: String) raises -> String:
    """detail + fix concatenated, to pin advice text."""
    var checks = doc["checks"]
    var n = Int(py=Python.import_module("builtins").len(checks))
    for i in range(n):
        if String(checks[i]["name"]) == name:
            return String(checks[i]["detail"]) + "|" + String(checks[i]["fix"])
    return ""


def test_advice_branches_track_the_options() raises:
    """Each WARN branch fires exactly when its condition holds.

    The plain entry (no reuse_port, no graceful window, two routes)
    and the real entry (armed, reuse_port, graceful) sit on opposite
    sides of every advice branch, so flipping any branch's condition
    swaps one of the two reports.
    """
    var plain = _tmp_entry(
        "from nova import Nova\n"
        + "app = Nova()\n"
        + "def h():\n"
        + "    return \"hi\"\n"
        + "app.get(\"/\", h)\n"
        + "app.get(\"/health\", h)\n"
        + "app.run(host=\"127.0.0.1\", port=18500)\n"
    )
    var pd = _report(ServeOptions(port=FREE_PORT, entry=plain))
    var rd = _report(ServeOptions(port=FREE_PORT, entry=REAL_ENTRY))

    # routes: two registrations PASS on both entries
    check(_status_of(pd, "routes-registered") == "pass",
          "two routes must register as PASS")

    # port-range: a valid port passes, port 0 fails with the fix
    check(_status_of(pd, "port-range") == "pass",
          "a valid port passes the range check")
    var bad = _report(ServeOptions(port=0, entry=plain))
    check(_status_of(bad, "port-range") == "fail",
          "port 0 must fail the range check")
    check(_detail_of(bad, "port-free").find("skipped") >= 0,
          "port-free must be skipped for an invalid port")

    # host exposure: only the wildcard bind warns
    check(_status_of(pd, "host-exposure") == "pass",
          "loopback binding must not warn")
    var wild = _report(ServeOptions(host="0.0.0.0", port=FREE_PORT, entry=plain))
    check(_status_of(wild, "host-exposure") == "warn",
          "0.0.0.0 must warn about interface exposure")

    # reuse-port: plain entry with several workers warns
    var multi = _report(ServeOptions(port=FREE_PORT, workers=4, entry=plain))
    check(_status_of(multi, "reuse-port") == "warn",
          "several workers without reuse_port must warn")
    check(_status_of(rd, "reuse-port") == "pass",
          "the real entry arms reuse_port")

    # graceful: plain entry with several workers warns
    check(_status_of(multi, "graceful-shutdown") == "warn",
          "several workers without a grace window must warn")
    # a single worker needs no grace window: no warning (751 #cmp1)
    var solo = _report(ServeOptions(port=FREE_PORT, workers=1, entry=plain))
    check(_status_of(solo, "graceful-shutdown") == "pass",
          "a single worker without a grace window must not warn")
    check(_status_of(rd, "graceful-shutdown") == "pass",
          "the real entry sets graceful_shutdown_ms")

    # workers==cores must stay PASS (not oversubscribed)
    var detail = _detail_of(pd, "workers")
    var b = Python.import_module("builtins")
    var cores = Int(py=b.int(Python.evaluate(
        "lambda d: d.split('on ')[1].split(' ')[0]"
    )(PythonObject(detail))))
    var even = _report(ServeOptions(port=FREE_PORT, workers=cores, entry=plain))
    check(_status_of(even, "workers") == "pass",
          "one worker per core is not oversubscription")
    var over = _report(ServeOptions(port=FREE_PORT, workers=cores * 100, entry=plain))
    check(_status_of(over, "workers") == "warn",
          "100x oversubscription must warn")

    # the counter: two separators in 'a|b|a' mean exactly two hits
    _remove_file(plain)


def test_counter_path_scan_and_edge_ports() raises:
    """The counter counts, the PATH scan walks, edge ports speak.

    _count_of must count non-overlapping hits from the first byte,
    the PATH walk must find a real binary, port 1 must pass the
    range check (it is a legal port), and a single worker without
    reuse_port must not warn.
    """
    # -- the counter counts from the very first byte (255) --
    check(_count_of("a|b|a", "|") == 2,
          "two separators mean exactly two hits")
    check(_count_of("|||", "||") == 2,
          "the next search starts past the hit, abutting counts")

    # -- the PATH walk finds something real (313-322) --
    var found = _find_on_path("pixi")
    check(found.byte_length() > 0,
          "pixi is on PATH and the walk must find it")

    # -- port 1 is legal: the range check must pass (634/652) --
    var doc1 = _report(ServeOptions(port=1, entry=REAL_ENTRY))
    check(_status_of(doc1, "port-range") == "pass",
          "port 1 is a legal TCP port")
    check(_detail_of(doc1, "port-free").find("skipped") == -1,
          "port-free must run for a legal port")

    # port 65535 is also legal (the top of the range)
    var doc_hi = _report(ServeOptions(port=65535, entry=REAL_ENTRY))
    check(_status_of(doc_hi, "port-range") == "pass",
          "port 65535 is a legal TCP port")
    check(_detail_of(doc_hi, "port-free").find("skipped") == -1,
          "port-free must run for the top-of-range port")

    # -- a no-routes entry must WARN (495) --
    var bare = _tmp_entry(
        "from nova import Nova\n"
        + "app = Nova()\n"
        + "app.run(host=\"127.0.0.1\", port=18500)\n"
    )
    var bd = _report(ServeOptions(port=FREE_PORT, entry=bare))
    check(_status_of(bd, "routes-registered") == "warn",
          "zero routes must warn: every path would 404")

    # -- a single worker needs no reuse_port (731) --
    var plain2 = _tmp_entry(
        "from nova import Nova\n"
        + "app = Nova()\n"
        + "def h():\n"
        + "    return \"hi\"\n"
        + "app.get(\"/\", h)\n"
        + "app.run(host=\"127.0.0.1\", port=18500)\n"
    )
    var single = _report(ServeOptions(port=FREE_PORT, entry=plain2))
    check(_status_of(single, "reuse-port") == "pass",
          "single worker: reuse_port is moot, no warn")
    _remove_file(bare)
    _remove_file(plain2)
def test_topology_resolves_entry_declarations() raises:
    """Reuse_port/graceful/tls resolve out of the entry text, not defaults."""
    var doc = _report(ServeOptions(port=FREE_PORT, entry=REAL_ENTRY))
    check(
        _bool_field(doc, "topology", "reuse_port") == "true",
        "the demo entry arms reuse_port",
    )
    check(
        String(doc["topology"]["graceful_shutdown_ms"]) != "0",
        "the demo entry declares a graceful window",
    )
    check(
        _bool_field(doc, "topology", "tls") == "false",
        "the demo entry declares no TLS",
    )


def test_tls_detection_comes_from_entry_text() raises:
    """TLS is resolved by finding ssl_certfile in the entry text."""
    var body = "\"\"\"TLS demo entry.\"\"\"\n"
        + "from nova.app import Nova\n"
        + "var app = Nova()\n"
        + "app.run(host=\"127.0.0.1\", port=8443, ssl_certfile=\"a.pem\",\n"
        + "        ssl_keyfile=\"b.key\")\n"
    var path = _tmp_entry(body)
    var doc = _report(ServeOptions(port=FREE_PORT, entry=path))
    _remove_file(path)
    check(
        _bool_field(doc, "topology", "tls") == "true",
        "an entry with ssl_certfile reports tls",
    )


def main() raises:
    test_tls_detection_comes_from_entry_text()
    test_topology_resolves_entry_declarations()
    test_report_shape()
    test_every_check_carries_detail_and_fix()
    test_healthy_startup_exits_zero()
    test_missing_entry_fails()
    test_busy_port_fails()
    test_doctor_never_binds()
    test_doctor_never_imports_the_app()
    test_advice_branches_track_the_options()
    test_counter_path_scan_and_edge_ports()
    test_json_escaping_and_value_literals()
    print("test_serve_doctor: 8 passed")
