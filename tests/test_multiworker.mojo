"""Several worker processes share one port — runner section 114.

``nova serve --workers N`` spawns N plain ``./app`` processes, and it is
the app itself that binds the port. Nothing told those processes the
port was shared, so unless they set ``SO_REUSEPORT`` the first one owned
it and the rest died with ``AddressInUse`` — every app had to pass
``reuse_port=True`` by hand, and none of them had any reason to know
that. Since 4.1.2 ``Nova.run`` asks ``is_worker_mode()`` and turns the
option on by itself.

Two cases, and each needs the other:

- **positive** — with the worker mark set (the mark an orchestrator
  leaves in the workers' environment), two forked copies of one app both
  serve requests on one port. ``/who`` answers with the PID that served
  it, so "both served" means **two different PIDs came back**, which is
  what kernel-side distribution over one shared socket looks like.
- **control** — with the mark absent, a second copy cannot even bind.
  Without it the positive case would also pass for an app that happens
  to request the reuse port itself: that is exactly what
  ``src/main.mojo`` does, which is why this hole stayed hidden.

Mutation check: drop ``or is_worker_mode()`` from ``Nova.run`` and the
positive case never comes up — the second child dies on bind.

The client is Python's ``http.client`` rather than a flare socket on
purpose: this suite compiles each case through ``Nova.run``, and adding
the raw TCP surface to that closure trips a Mojo symbol clash with the
HTTPS loop's own poll handling. Driving real requests over HTTP from
Python keeps the observation the same while staying out of that path.
"""

from std.python import Python, PythonObject

from flare.utils.posix_proc import SIGTERM, exit, fork, kill, usleep, waitpid

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.testing.check import check
from nova.worker import is_worker_mode


comptime PORT = 18551
"""Well clear of the port ranges the other socket suites use."""
comptime PORT_CONTROL = 18552
"""The control gets its own port so the two cases cannot see each other."""
comptime PROBES = 24
"""Enough requests that the kernel surely spreads them over both children."""
comptime READY_TRIES = 80
"""~250 ms per try."""
comptime CONTROL_FILE = "/tmp/nova_multiworker_control.txt"
"""Where the control child reports whether its bind succeeded."""


def _os() raises -> PythonObject:
    """``os`` — source of the PID each worker answers with."""
    return Python.import_module("os")


def _set_worker_mark() raises:
    """Mark this process as a worker, the way an orchestrator does.

    Python's ``os.environ`` assignment goes through ``putenv``, so the
    value lands in the C-level environment — the one Mojo's ``getenv``
    reads and the one every fork inherits. A forked child cannot be
    marked any other way: it shares this argv and this environment.
    """
    _os().environ["NOVA_WORKER"] = PythonObject("1")


def _clear_worker_mark() raises:
    """Remove the mark again — the control must look like a plain app."""
    var drop = Python.evaluate("lambda e: e.pop('NOVA_WORKER', None)")
    _ = drop(_os().environ)


def _rm_marker() raises:
    """Delete the control child's report before it is forked."""
    var rm = Python.evaluate(
        "lambda p: __import__('os').remove(p) if"
        " __import__('os').path.exists(p) else None"
    )
    _ = rm(CONTROL_FILE)


def _read_marker() raises -> String:
    """Read what the control child reported ("" when it wrote nothing)."""
    var read_it = Python.evaluate(
        "lambda p: __import__('os').path.exists(p) and open(p).read() or ''"
    )
    return String(read_it(CONTROL_FILE))


def _who(req: NovaRequest) raises -> Response:
    """Answer with the PID that served the request."""
    var pid = Int(py=Python.int(_os().getpid()))
    return text(String(pid))


def _app() raises -> Nova:
    """The app under test: no ``reuse_port``, like every app before 4.1.2."""
    var app = Nova()
    app.get("/who", _who)
    return app^


def _spawn_server(port: Int) raises -> Int:
    """Fork a child that serves *port* until it is killed."""
    var pid = fork()
    if pid == 0:
        var app = _app()
        app.run(host="127.0.0.1", port=port)
        exit(0)
    return pid


def _spawn_control(port: Int) raises -> Int:
    """Fork a child that reports whether it managed to bind *port*.

    It writes ``BOUND`` or ``REFUSED`` and exits, which is how the
    outcome becomes observable without guessing at wait-status
    encodings.
    """
    var pid = fork()
    if pid == 0:
        # 两条分支都会赋值,初始化值不会被读。
        var outcome: String
        try:
            var app = _app()
            app.run(host="127.0.0.1", port=port)
            outcome = "BOUND"
        except:
            outcome = "REFUSED"
        var write_it = Python.evaluate("lambda p, v: open(p, 'w').write(v)")
        _ = write_it(CONTROL_FILE, outcome)
        exit(0)
    return pid


def _stop(pid: Int) raises:
    """Terminate a child and reap it.

    ``kill`` / ``waitpid`` 都不抛异常(失败只体现在返回值里,进程已退出时同样如此),
    所以这里没有 except 可写 —— 包一层 try 得到的只是编译器「try body doesn't raise」
    告警和一条永远走不到的分支。
    """
    _ = kill(pid, SIGTERM)
    _ = waitpid(pid)


def _get(port: Int, path: String) raises -> String:
    """One GET over a fresh connection; returns the body (a bare PID)."""
    var http = Python.import_module("http.client")
    var conn = http.HTTPConnection("127.0.0.1", port, 3)
    conn.request("GET", path)
    var resp = conn.getresponse()
    var body = resp.read()
    _ = conn.close()
    return String(body.decode("utf-8"))


def _try_get(port: Int) raises -> String:
    """``_get`` that answers "" instead of raising while a child boots."""
    try:
        return _get(port, "/who")
    except:
        return String("")


def _wait_ready(port: Int) raises -> Bool:
    """Wait until *port* answers with a PID."""
    for _ in range(READY_TRIES):
        var body = _try_get(port)
        if body.byte_length() > 0:
            return True
        _ = usleep(250_000)
    return False


def main() raises:
    """Run both cases; see the module docstring for what they pin."""
    test_workers_share_one_port()
    test_without_the_mark_a_second_process_cannot_bind()
    print("test_multiworker: 2 passed")


def test_workers_share_one_port() raises:
    """Two marked copies of one app both answer on one port."""
    check(not is_worker_mode(), "the parent starts unmarked")
    _set_worker_mark()

    var first = _spawn_server(PORT)
    try:
        check(_wait_ready(PORT), "the first worker answers on the shared port")
        var second = _spawn_server(PORT)
        try:
            # Give the second child time to reach accept before counting
            # who answers: before it binds, every reply comes from one PID.
            _ = usleep(1_000_000)

            var hits_first = 0
            var hits_second = 0
            for _ in range(PROBES):
                var body = _try_get(PORT)
                if body == String(first):
                    hits_first += 1
                elif body == String(second):
                    hits_second += 1

            check(
                hits_first > 0 and hits_second > 0,
                "both workers answered requests on one port ("
                + String(hits_first) + " / " + String(hits_second)
                + " of " + String(PROBES) + ")",
            )
        finally:
            _stop(second)
    finally:
        _stop(first)
        _clear_worker_mark()


def test_without_the_mark_a_second_process_cannot_bind() raises:
    """Unmarked, a second copy cannot join the port — this is the control."""
    _clear_worker_mark()
    _rm_marker()

    var first = _spawn_server(PORT_CONTROL)
    try:
        check(
            _wait_ready(PORT_CONTROL),
            "the unmarked first process comes up alone",
        )
        var second = _spawn_control(PORT_CONTROL)
        try:
            for _ in range(READY_TRIES):
                if _read_marker().byte_length() > 0:
                    break
                _ = usleep(250_000)
            check(
                _read_marker() == "REFUSED",
                "an unmarked second process cannot bind the port the"
                " first one owns",
            )
        finally:
            _stop(second)
    finally:
        _stop(first)
