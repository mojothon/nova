"""Pre-flight diagnostics for ``nova serve --doctor``.

The doctor answers one question — *would ``nova serve`` actually come
up?* — without doing any of the things a real serve does:

* **no bind**: the port is probed with an outbound ``connect()`` only,
  so the doctor can never steal the port from a running server (and
  never leaves a listener behind);
* **no fork**: nothing is spawned, not even a shell;
* **no import**: the application is *never* compiled or executed — the
  entry file is read as text.  A doctor that imported the app would
  run module-level side effects twice (once here, once in the real
  serve) and turn a diagnostic into an outage.

Output is a single JSON object on stdout: ``platform``, ``interpreter``,
``app``, ``topology`` and a ``checks[]`` array whose every entry carries
a ``detail`` and a ``fix``.  The exit code mirrors a real startup —
``0`` when every blocking check passes, ``1`` when at least one would
stop the server — so ``nova serve --doctor && nova serve`` is a safe
deployment gate.
"""

from std.collections import List
from std.os import getenv, path

from flare.tcp import TcpStream

from nova.cli.interpreter import (
    py_executable,
    py_prefix,
    py_version,
    py_version_part,
)
from nova.cli.options import ServeOptions
from nova.http import DEFAULT_OFFLOAD_THREADS
from nova.worker import cpu_count

comptime STATUS_PASS: String = "pass"
"""Check status: nothing to do."""
comptime STATUS_WARN: String = "warn"
"""Check status: the server starts, but not the way you want."""
comptime STATUS_FAIL: String = "fail"
"""Check status: a real ``nova serve`` would stop here."""
comptime READY_PROBE_HOST: String = "127.0.0.1"
"""Loopback address used for the connect-only port probe."""

comptime _DIGITS: String = "0123456789"
"""Digit set for the integer scanner (a String literal cannot be used
 as the receiver of ``find`` with a String argument)."""


struct Field(Copyable, Movable):
    """One ``"key": value`` pair in a report section."""

    var key: String
    """Report field name."""
    var value: String
    """Value, already rendered as a JSON literal."""

    def __init__(out self, key: String, value: String):
        self.key = key
        self.value = value


struct DoctorCheck(Copyable, Movable):
    """One diagnostic result: what was checked and how to fix it."""

    var name: String
    """Stable machine-readable name (e.g. ``"port-free"``)."""
    var status: String
    """One of ``pass`` / ``warn`` / ``fail``."""
    var detail: String
    """What was observed — the evidence, not a restatement of the name."""
    var fix: String
    """The command or change that clears the failure."""

    def __init__(
        out self, name: String, status: String, detail: String, fix: String
    ):
        self.name = name
        self.status = status
        self.detail = detail
        self.fix = fix

    def to_json(self) -> String:
        """Render the check as a JSON object."""
        return (
            "{\"name\": " + _json_str(self.name)
            + ", \"status\": " + _json_str(self.status)
            + ", \"detail\": " + _json_str(self.detail)
            + ", \"fix\": " + _json_str(self.fix) + "}"
        )


struct DoctorReport(Movable):
    """The whole ``--doctor`` report, ready to serialise."""

    var platform: List[Field]
    """OS, architecture and CPU count."""
    var interpreter: List[Field]
    """Embedded CPython: version, prefix, shared library."""
    var app: List[Field]
    """What was found in the entry file (statically)."""
    var topology: List[Field]
    """Resolved serve topology: host, port, workers, …."""
    var checks: List[DoctorCheck]
    """Every check, in the order it ran."""

    def __init__(out self):
        self.platform = List[Field]()
        self.interpreter = List[Field]()
        self.app = List[Field]()
        self.topology = List[Field]()
        self.checks = List[DoctorCheck]()

    def add_platform(mut self, key: String, value: String):
        """Record a *platform* field."""
        self.platform.append(Field(key, value))

    def add_interpreter(mut self, key: String, value: String):
        """Record an *interpreter* field."""
        self.interpreter.append(Field(key, value))

    def add_app(mut self, key: String, value: String):
        """Record an *app* field."""
        self.app.append(Field(key, value))

    def add_topology(mut self, key: String, value: String):
        """Record a *topology* field."""
        self.topology.append(Field(key, value))

    def add(mut self, check: DoctorCheck):
        """Append a check result."""
        self.checks.append(check.copy())

    def count(self, status: String) -> Int:
        """How many checks ended in *status*."""
        var n = 0
        for i in range(len(self.checks)):
            if self.checks[i].status == status:
                n += 1
        return n

    def failed(self) -> Bool:
        """``True`` when at least one check would stop the startup."""
        return self.count(STATUS_FAIL) > 0

    def exit_code(self) -> Int:
        """``0`` when the serve would proceed, ``1`` when it would stop."""
        if self.failed():
            return 1
        return 0

    def to_json(self) -> String:
        """Render the whole report as pretty-printed JSON."""
        return (
            "{\n"
            + "  \"ok\": " + _json_bool(not self.failed()) + ",\n"
            + "  \"exit_code\": " + String(self.exit_code()) + ",\n"
            + "  \"platform\": " + _section_json(self.platform) + ",\n"
            + "  \"interpreter\": " + _section_json(self.interpreter) + ",\n"
            + "  \"app\": " + _section_json(self.app) + ",\n"
            + "  \"topology\": " + _section_json(self.topology) + ",\n"
            + "  \"checks\": " + _checks_json(self.checks) + ",\n"
            + "  \"summary\": {\"pass\": " + String(self.count(STATUS_PASS))
            + ", \"warn\": " + String(self.count(STATUS_WARN))
            + ", \"fail\": " + String(self.count(STATUS_FAIL)) + "}\n"
            + "}"
        )


# ── JSON rendering ───────────────────────────────────────────────────


def _json_str(s: String) -> String:
    """Quote *s* as a JSON string literal."""
    var body = s.replace("\\", "\\\\")
    body = body.replace("\"", "\\\"")
    body = body.replace("\n", "\\n")
    body = body.replace("\r", "\\r")
    body = body.replace("\t", "\\t")
    return "\"" + body + "\""


def _json_bool(b: Bool) -> String:
    """Render *b* as a JSON boolean literal."""
    if b:
        return "true"
    return "false"


def _is_json_literal(v: String) -> Bool:
    """``True`` when *v* is already a bare JSON literal (number/bool)."""
    if v == "true" or v == "false" or v == "null":
        return True
    try:
        _ = Int(v)
        return True
    except:
        return False


def _json_value(v: String) -> String:
    """Render a pre-formatted value: bare for literals, quoted otherwise."""
    if _is_json_literal(v):
        return v
    return _json_str(v)


def _section_json(fields: List[Field]) -> String:
    """Render a report section as a JSON object."""
    if len(fields) == 0:
        return "{}"
    var out = "{\n"
    for i in range(len(fields)):
        out += "    " + _json_str(fields[i].key) + ": "
        out += _json_value(fields[i].value)
        if i + 1 < len(fields):
            out += ","
        out += "\n"
    return out + "  }"


def _checks_json(checks: List[DoctorCheck]) -> String:
    """Render the ``checks[]`` array."""
    if len(checks) == 0:
        return "[]"
    var out = "[\n"
    for i in range(len(checks)):
        out += "    " + checks[i].to_json()
        if i + 1 < len(checks):
            out += ","
        out += "\n"
    return out + "  ]"


# ── Static inspection helpers ────────────────────────────────────────


def _read_entry(p: String) -> String:
    """Read *p* as UTF-8 text; empty when it cannot be read."""
    try:
        var text: String
        with open(p, "r") as f:
            text = f.read()
        return text^
    except:
        return ""


def _count_of(haystack: String, needle: String) -> Int:
    """Count non-overlapping occurrences of *needle*."""
    var n = 0
    var pos = haystack.find(needle)
    while pos >= 0:
        n += 1
        pos = haystack.find(needle, pos + 1)
    return n


def _int_after(text: String, marker: String, default: Int) raises -> Int:
    """Read the integer literal following *marker*, else *default*.

    Tolerates Mojo's ``_`` digit separator (``10_000``).
    """
    var pos = text.find(marker)
    if pos < 0:
        return default
    var digits = String("")
    var i = pos + marker.byte_length()
    while i < text.byte_length():
        var ch = String(text[byte=i:i + 1])
        if _DIGITS.find(ch) >= 0:
            digits += ch
        elif ch == "_":
            # Mojo numeric separator (10_000) — skip it, but keep moving.
            i += 1
            continue
        else:
            break
        i += 1
    if digits.byte_length() == 0:
        return default
    try:
        return Int(digits)
    except:
        return default


def _port_accepting(port: Int) -> Bool:
    """``True`` when something already accepts connections on *port*.

    Connect-only by design: the doctor never binds, so it cannot shadow
    a running server and never leaves a listener behind.  A refused
    connection is the *good* answer here.
    """
    try:
        _ = TcpStream.connect(READY_PROBE_HOST, UInt16(port))
        return True
    except:
        return False


def _env_path_has(var_name: String, needle: String) -> Bool:
    """``True`` when the colon-separated env var *var_name* lists *needle*."""
    return getenv(var_name, "").find(needle) >= 0


def _find_on_path(name: String) -> String:
    """Locate *name* on ``PATH``; empty when not installed."""
    var path_env = getenv("PATH", "")
    var start = 0
    while start <= path_env.byte_length():
        var sep = path_env.find(":", start)
        var end = path_env.byte_length()
        if sep >= 0:
            end = sep
        if end > start:
            var candidate = String(path_env[byte=start:end]) + "/" + name
            if path.exists(candidate):
                return candidate
        if sep < 0:
            break
        start = sep + 1
    return ""


# ── Report assembly ──────────────────────────────────────────────────


def build_report(var opts: ServeOptions) raises -> DoctorReport:
    """Inspect what *opts* would start — without starting it.

    Pure observation: files are read, the embedded interpreter is asked
    a few questions, and the port is probed with one outbound
    ``connect()``.  Nothing is bound, nothing is forked, and the
    application is never imported.
    """
    var report = DoctorReport()

    # ── Platform ──────────────────────────────────────────────────
    var cores = cpu_count()
    var os_name = "unknown"
    if path.exists("/proc/version"):
        os_name = "linux"
    elif path.exists("/System/Library"):
        os_name = "macos"
    var mojo_bin = _find_on_path("mojo")
    var cwd = getenv("PWD", "")

    report.add_platform("os", os_name)
    report.add_platform("cpu_cores", String(cores))
    report.add_platform("cwd", cwd)
    report.add_platform("compiler", mojo_bin)

    # ── Interpreter ───────────────────────────────────────────────
    var version = py_version()
    var executable = py_executable()
    var prefix = py_prefix()
    var major = py_version_part(0)
    var minor = py_version_part(1)

    var lib_path = (
        prefix + "/lib/libpython" + String(major) + "." + String(minor)
        + ".so.1.0"
    )
    if not path.exists(lib_path):
        var alt = (
            prefix + "/lib/libpython" + String(major) + "." + String(minor)
            + ".so"
        )
        if path.exists(alt):
            lib_path = alt
    var in_pixi = prefix.find(".pixi") >= 0
    var lib_found = path.exists(lib_path)

    report.add_interpreter("version", version)
    report.add_interpreter("executable", executable)
    report.add_interpreter("prefix", prefix)
    report.add_interpreter("in_pixi_env", _json_bool(in_pixi))
    report.add_interpreter("libpython", lib_path)
    report.add_interpreter("libpython_found", _json_bool(lib_found))

    # ── App (static — never imported) ─────────────────────────────
    var entry_text = _read_entry(opts.entry)
    var entry_found = path.exists(opts.entry)
    var declares_app = entry_text.find("Nova(") >= 0
    var serves_app = entry_text.find("app.run(") >= 0

    var routes = 0
    routes += _count_of(entry_text, "app.get(")
    routes += _count_of(entry_text, "app.post(")
    routes += _count_of(entry_text, "app.put(")
    routes += _count_of(entry_text, "app.delete(")
    routes += _count_of(entry_text, "app.patch(")
    routes += _count_of(entry_text, "app.head(")
    routes += _count_of(entry_text, "app.options(")
    var raw_routes = (
        _count_of(entry_text, "app.raw_get(")
        + _count_of(entry_text, "app.raw_post(")
        + _count_of(entry_text, "app.raw_route(")
    )
    routes += raw_routes
    var offload = raw_routes > 0

    report.add_app("entry", opts.entry)
    report.add_app("found", _json_bool(entry_found))
    report.add_app("declares_app", _json_bool(declares_app))
    report.add_app("serves_app", _json_bool(serves_app))
    report.add_app("routes", String(routes))
    report.add_app("raw_routes", String(raw_routes))
    report.add_app("offload", _json_bool(offload))
    # The whole point: the app is read, not run.  Importing it here
    # would fire module-level side effects a second time in the real
    # serve, which is how a diagnostic becomes an outage.
    report.add_app("imported", "false")
    report.add_app("inspected", "static")

    # ── Resolved topology ─────────────────────────────────────────
    var reuse_port = entry_text.find("reuse_port=True") >= 0
    var graceful = _int_after(entry_text, "graceful_shutdown_ms=", 0)
    var tls = entry_text.find("ssl_certfile") >= 0
    var offload_threads = _int_after(
        entry_text, "set_offload(threads=", DEFAULT_OFFLOAD_THREADS
    )

    report.add_topology("host", opts.host)
    report.add_topology("port", String(opts.port))
    report.add_topology("workers", String(opts.workers))
    report.add_topology("mode", opts.mode())
    report.add_topology("reuse_port", _json_bool(reuse_port))
    report.add_topology("graceful_shutdown_ms", String(graceful))
    report.add_topology("tls", _json_bool(tls))
    report.add_topology("offload", _json_bool(offload))
    report.add_topology("offload_threads", String(offload_threads))

    # ── Checks ────────────────────────────────────────────────────
    # 1. Entry file.
    if entry_found:
        report.add(
            DoctorCheck(
                "entry-file", STATUS_PASS,
                opts.entry + " found ("
                + String(entry_text.byte_length()) + " bytes read)",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "entry-file", STATUS_FAIL,
                opts.entry + " not found (cwd: " + cwd + ")",
                "run from the project root or pass --entry <file>",
            )
        )

    # 2. The entry actually builds a Nova app.
    if declares_app:
        report.add(
            DoctorCheck(
                "app-declared", STATUS_PASS,
                "found a Nova() construction in " + opts.entry,
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "app-declared", STATUS_FAIL,
                "no Nova() construction found in " + opts.entry,
                "declare the app (var app = Nova()) in the entry file",
            )
        )

    # 3. …and actually serves it.
    if serves_app:
        report.add(
            DoctorCheck(
                "app-served", STATUS_PASS,
                "entry calls app.run(...)",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "app-served", STATUS_WARN,
                "no app.run(...) call found — the process may build the"
                " app and exit without serving",
                "call app.run(host=..., port=...) in the entry file",
            )
        )

    # 4. Something to serve.
    if routes > 0:
        report.add(
            DoctorCheck(
                "routes-registered", STATUS_PASS,
                String(routes) + " route registration(s) detected ("
                + String(raw_routes) + " raw)",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "routes-registered", STATUS_WARN,
                "no route registrations detected — every path would 404",
                "register at least one route, e.g. app.get(\"/\", handler)",
            )
        )

    # 5. Embedded CPython is reachable.
    if version.byte_length() > 0:
        report.add(
            DoctorCheck(
                "interpreter", STATUS_PASS,
                "embedded CPython reachable: " + version,
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "interpreter", STATUS_FAIL,
                "the embedded CPython interpreter is unreachable",
                "run inside the project env (pixi run ...) or reinstall it",
            )
        )

    # 6. …and is a version Nova supports.
    if major == 3 and minor >= 10 and minor <= 14:
        report.add(
            DoctorCheck(
                "interpreter-version", STATUS_PASS,
                "Python " + String(major) + "." + String(minor)
                + " is within the supported range (3.10–3.14)",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "interpreter-version", STATUS_FAIL,
                "Python " + String(major) + "." + String(minor)
                + " is outside the supported range (pixi.toml pins"
                " >=3.10,<=3.14)",
                "use the interpreter from .pixi/envs/default",
            )
        )

    # 7. libpython is where the linker will look for it.
    if lib_found:
        report.add(
            DoctorCheck(
                "libpython", STATUS_PASS,
                "found " + lib_path,
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "libpython", STATUS_FAIL,
                "no libpython at " + lib_path + " — mojo build will fail"
                " to link the server binary",
                "build with -Xlinker -L$PWD/.pixi/envs/default/lib"
                " -Xlinker -lpython" + String(major) + "." + String(minor),
            )
        )

    # 8. Linker search path: having libpython is not the same as being
    #    able to link it.
    if _env_path_has("LIBRARY_PATH", prefix + "/lib") or _env_path_has(
        "LD_LIBRARY_PATH", prefix + "/lib"
    ):
        report.add(
            DoctorCheck(
                "link-path", STATUS_PASS,
                prefix + "/lib is on the linker search path",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "link-path", STATUS_WARN,
                prefix + "/lib is not on LIBRARY_PATH — linking the"
                " server binary needs the interpreter's lib dir passed"
                " explicitly",
                "-Xlinker -L" + prefix + "/lib -Xlinker -lpython"
                + String(major) + "." + String(minor),
            )
        )

    # 9. Running under the project env, not a stray system Python.
    if in_pixi:
        report.add(
            DoctorCheck(
                "pixi-env", STATUS_PASS,
                "sys.prefix is the project env (" + prefix + ")",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "pixi-env", STATUS_WARN,
                "sys.prefix is not a pixi env (" + prefix + ") — a foreign"
                " interpreter usually means mismatched libpython/flare",
                "run the CLI through pixi (pixi run nova serve --doctor)",
            )
        )

    # 9. The compiler the CLI would shell out to.
    if mojo_bin.byte_length() > 0:
        report.add(
            DoctorCheck(
                "compiler", STATUS_PASS,
                "mojo found at " + mojo_bin,
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "compiler", STATUS_FAIL,
                "mojo is not on PATH — the build step would fail",
                "activate the env (pixi shell) so mojo is on PATH",
            )
        )

    # 10. Port is a real port.
    if opts.port >= 1 and opts.port <= 65535:
        report.add(
            DoctorCheck(
                "port-range", STATUS_PASS,
                String(opts.port) + " is a valid TCP port",
                "",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "port-range", STATUS_FAIL,
                String(opts.port) + " is outside 1–65535",
                "pass --port with a value between 1 and 65535",
            )
        )

    # 11. …and nobody else already owns it (connect-only, never bind).
    if not (opts.port >= 1 and opts.port <= 65535):
        report.add(
            DoctorCheck(
                "port-free", STATUS_FAIL,
                "skipped: port " + String(opts.port) + " is not valid",
                "pass --port with a value between 1 and 65535",
            )
        )
    elif _port_accepting(opts.port):
        report.add(
            DoctorCheck(
                "port-free", STATUS_FAIL,
                "something is already accepting connections on "
                + READY_PROBE_HOST + ":" + String(opts.port)
                + " — the bind would fail",
                "stop the stale process or start on another port"
                " (--port <n>)",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "port-free", STATUS_PASS,
                READY_PROBE_HOST + ":" + String(opts.port)
                + " refused a probe connection (probed with connect(),"
                " never bound)",
                "",
            )
        )

    # 12. Wildcard bind is a deployment decision, not a default.
    if opts.host == "0.0.0.0":
        report.add(
            DoctorCheck(
                "host-exposure", STATUS_WARN,
                "binding 0.0.0.0 exposes the app on every interface",
                "use --host 127.0.0.1 unless a reverse proxy needs"
                " external access",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "host-exposure", STATUS_PASS,
                "binding " + opts.host + " (not a wildcard address)",
                "",
            )
        )

    # 13. Worker count.
    if opts.workers < 1:
        report.add(
            DoctorCheck(
                "workers", STATUS_FAIL,
                String(opts.workers) + " workers requested",
                "pass --workers with a value of at least 1",
            )
        )
    elif opts.workers > cores:
        report.add(
            DoctorCheck(
                "workers", STATUS_WARN,
                String(opts.workers) + " workers on " + String(cores)
                + " cores — workers above the core count oversubscribe"
                " the CPU",
                "use --workers " + String(cores) + " (one per core)",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "workers", STATUS_PASS,
                String(opts.workers) + " worker(s) on " + String(cores)
                + " cores",
                "",
            )
        )

    # 14. Multi-worker needs SO_REUSEPORT, or the workers fight.
    if opts.workers > 1 and not reuse_port:
        report.add(
            DoctorCheck(
                "reuse-port", STATUS_WARN,
                "no reuse_port=True in " + opts.entry
                + " — with " + String(opts.workers)
                + " workers only one would win the bind",
                "pass reuse_port=True to app.run(...)",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "reuse-port", STATUS_PASS,
                "reuse_port is on (or single worker)",
                "",
            )
        )

    # 15. Restarts without a grace period drop in-flight requests.
    if opts.workers > 1 and graceful <= 0:
        report.add(
            DoctorCheck(
                "graceful-shutdown", STATUS_WARN,
                "graceful_shutdown_ms is 0 — a restart with "
                + String(opts.workers)
                + " workers kills in-flight requests",
                "pass graceful_shutdown_ms=10000 to app.run(...)",
            )
        )
    else:
        report.add(
            DoctorCheck(
                "graceful-shutdown", STATUS_PASS,
                "graceful_shutdown_ms=" + String(graceful),
                "",
            )
        )

    # 16. Offload pool sizing (raw routes only).
    if offload:
        if offload_threads < 1:
            report.add(
                DoctorCheck(
                    "offload-pool", STATUS_WARN,
                    "raw offload routes registered but the pool has "
                    + String(offload_threads) + " threads",
                    "call app.set_offload(threads=N) with N >= 1",
                )
            )
        else:
            report.add(
                DoctorCheck(
                    "offload-pool", STATUS_PASS,
                    String(offload_threads) + " worker pthread(s) for raw"
                    " offload routes (each worker process has its own"
                    " pool: " + String(offload_threads * opts.workers)
                    + " threads total)",
                    "",
                )
            )
    else:
        report.add(
            DoctorCheck(
                "offload-pool", STATUS_PASS,
                "no raw offload routes registered — the reactor serves"
                " everything inline",
                "",
            )
        )

    return report^


def run_doctor(var opts: ServeOptions) raises -> Int:
    """Print the JSON report and return the code a real serve would give.

    Returns:
        ``0`` when every blocking check passed, ``1`` otherwise — the
        same distinction ``nova serve`` uses when it stops.
    """
    var report = build_report(opts^)
    print(report.to_json())
    return report.exit_code()
