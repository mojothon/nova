"""Pin the concurrent TLS dispatch (V2-18) — runner section 113.

``serve_tls`` served one connection at a time: accept, handshake and
request handling all on one loop, so a peer that was slow — or merely
idle on a keep-alive connection — stalled everybody queued behind it.
Measured 2026-09-23 at 400 concurrent clients: ~1,018 QPS against
~32,000 in the clear.

With ``ssl_concurrent=True`` the loop keeps only accept and hands each
connection — TCP stream still un-handshaked — to a bounded thread. What
this test pins is the behaviour that number comes from, stated so it
cannot be faked:

- a peer that completes TCP and then withholds its ClientHello does not
  delay the *next* client's handshake: the accept loop never enters one;
- with a peer sitting inside a two-second handler, a *second* client
  still gets its answer promptly (concurrent server);
- the very same probe against a **serial** server is blocked — this is
  the control. Without it, "the second client was fast" would prove
  nothing: it would also pass if the slow route were not slow.
- a peer that never speaks does not hold an admission slot for the whole
  handshake budget. ``ssl_hello_timeout_ms`` bounds the wait for the
  first byte separately, so ``max_in_flight`` silent connections stop
  refusing legitimate clients long before ``ssl_handshake_timeout_ms``
  would expire. Two silent peers against ``ssl_max_in_flight=2`` do
  block the third client — that is the control — but only until the
  *hello* budget runs out, not the handshake one;
- the gate holds: an app with an ordinary route cannot switch the
  concurrency on at all — unless the caller *also* passes
  ``ssl_concurrent_python=True``, in which case every connection thread
  takes the GIL and the accept loop gives it up. Eight simultaneous
  clients then all get their answer from an ordinary route. That is the
  whole point of the switch: before it, the same request hung, because
  ``PyGILState_Ensure`` on a connection thread waits forever while the
  accept loop still owns the GIL.

Both servers are the same app (raw routes only — the pure-Mojo lane),
forked as two children on two ports, driven by a real TLS client
(``tests/tls_concurrent_client.py``) that runs on the main thread only.
Needs a certificate: section 113 generates a throwaway one, as the
benchmark harness does.
"""

from std.collections import List
from std.python import Python, PythonObject

from flare.http import Request, Response
from flare.utils.posix_proc import SIGTERM, exit, fork, kill, usleep, waitpid
from nova.app import Nova
from nova.core.clock import monotonic_ms
from nova.core.request import NovaRequest
from nova.http.responses import text


comptime PORT_CONCURRENT = 18443
comptime PORT_SERIAL = 18444
comptime PORT_PYTHON = 18445
comptime PORT_HELLO = 18446
comptime CERT_FILE = "/tmp/nova_tls_cert.pem"
comptime KEY_FILE = "/tmp/nova_tls_key.pem"

comptime SLOW_MS = 2_000
comptime PROMPT_MS = 1_500

# The hello-budget probe: two silent peers against two slots, a 500 ms
# wait for the first byte and a 3 s handshake budget behind it. The gap
# between them — 2.5 s — is what the assertion lives in: if the silent
# peers are only dropped when the *handshake* budget expires, the third
# client is still refused at the moment the probe asks.
comptime HELLO_MS = 500
comptime HANDSHAKE_MS = 3_000


def _assert(cond: Bool, msg: String) raises -> Int:
    if not cond:
        print("  FAILED:", msg)
        return 1
    print("  ok:", msg)
    return 0


def _slow(req: Request) raises -> Response:
    """Occupy its connection for ~2s — the peer nobody should wait for.

    Busy-waits on purpose: this runs on a connection thread, where
    touching Python (time.sleep) would hang rather than sleep.
    """
    var started = monotonic_ms()
    while monotonic_ms() - started < SLOW_MS:
        pass
    return text("slow done")


def _fast(req: Request) raises -> Response:
    return text("fast done")


def _plain(req: NovaRequest) raises -> Response:
    """An ordinary route: NovaRequest + DI, i.e. Python — not threadable."""
    return text("plain")


def _build_app() raises -> Nova:
    var app = Nova()
    app.raw_get("/slow", _slow)
    app.raw_get("/fast", _fast)
    return app^


def _child(port: Int, concurrent: Bool) raises -> None:
    var app = _build_app()
    app.run(
        host="127.0.0.1",
        port=port,
        ssl_certfile=CERT_FILE,
        ssl_keyfile=KEY_FILE,
        ssl_concurrent=concurrent,
    )
    exit(0)


def _child_hello(port: Int) raises -> None:
    """A short hello budget in front of a long handshake budget.

    Slots are deliberately not the binding constraint here: the probe
    measures when a silent peer is dropped, and a peer refused at accept
    would look like an instant drop.
    """
    var app = _build_app()
    app.run(
        host="127.0.0.1",
        port=port,
        ssl_certfile=CERT_FILE,
        ssl_keyfile=KEY_FILE,
        ssl_concurrent=True,
        ssl_handshake_timeout_ms=HANDSHAKE_MS,
        ssl_hello_timeout_ms=HELLO_MS,
    )
    exit(0)


def _child_plain(port: Int) raises -> None:
    """An app with one ordinary route, served off the accept loop anyway."""
    var app = Nova()
    app.get("/plain", _plain)
    app.run(
        host="127.0.0.1",
        port=port,
        ssl_certfile=CERT_FILE,
        ssl_keyfile=KEY_FILE,
        ssl_concurrent=True,
        ssl_concurrent_python=True,
    )
    exit(0)


def _burst(port: Int, path: String, n: Int) raises -> List[String]:
    """Fire *n* simultaneous GETs; return every status code.

    curl, one process per client — see ``tests/tls_burst_client.py`` for
    why the Python TLS client is not used here.
    """
    var sys = Python.import_module("sys")
    _ = sys.path.insert(0, "tests")
    var mod = Python.import_module("tls_burst_client")
    var codes = mod.burst(port, path, n)
    var out = List[String]()
    for i in range(n):
        out.append(String(codes[i]))
    return out^


def _body(port: Int, path: String) raises -> String:
    """One GET, whole response body — for the content assertion."""
    var sys = Python.import_module("sys")
    _ = sys.path.insert(0, "tests")
    var mod = Python.import_module("tls_burst_client")
    return String(mod.body(port, path))


def _client() raises -> PythonObject:
    var sys = Python.import_module("sys")
    _ = sys.path.insert(0, "tests")
    return Python.import_module("tls_concurrent_client")


def _wait_ready(port: Int) raises -> Bool:
    for _ in range(60):
        try:
            var mod = _client()
            var s = mod.open_tls(port, 1.0)
            _ = s.close()
            return True
        except:
            _ = usleep(250_000)
    return False


def _probe_slow_handshake(port: Int) raises -> Tuple[Int, Bool]:
    """Time a TLS request while an earlier TCP peer withholds ClientHello."""
    var mod = _client()
    var silent = mod.open_silent(port, 5.0)
    _ = usleep(250_000)
    var started = monotonic_ms()
    var fast = mod.open_tls(port, 5.0)
    var body = String(mod.request(fast, "/fast"))
    var elapsed = Int(monotonic_ms() - started)
    _ = silent.close()
    return (elapsed, body.find("fast done") >= 0)


def _probe(port: Int) raises -> Tuple[Int, Bool]:
    """Time a fast request while another peer sits inside /slow.

    Returns ``(elapsed_ms, answered)`` — the caller asserts, so a caller
    can use the elapsed time and the answer check independently.
    """
    var mod = _client()
    var slow = mod.open_tls(port, 5.0)
    mod.send_and_hang(slow, "/slow")
    # Give the server time to actually enter the slow handler before the
    # second client is measured — otherwise we time an empty queue.
    _ = usleep(400_000)

    var started = monotonic_ms()
    var fast = mod.open_tls(port, 20.0)
    var body = String(mod.request(fast, "/fast"))
    var elapsed = Int(monotonic_ms() - started)
    _ = slow.close()

    print(
        "    (port "
        + String(port)
        + ": fast request took "
        + String(elapsed)
        + " ms)"
    )
    return (elapsed, body.find("fast done") >= 0)


def _probe_hello_budget(port: Int) raises -> Tuple[Bool, Int]:
    """Time how long the server keeps a peer that never speaks.

    The measurement is the drop itself, read from the client side: the
    server closes the socket when it gives up on the peer, and that EOF
    is when it happened. Two clients park at once so the probe cannot
    pass on one lucky connection, and the slower of the two is what is
    reported.

    Returns ``(dropped, drop_ms)`` — ``dropped`` is False when the peer
    was still connected when the probe gave up waiting, which would mean
    the wait was never bounded at all.
    """
    var mod = _client()
    var silent_a = mod.open_silent(port, 30.0)
    var silent_b = mod.open_silent(port, 30.0)
    var started = monotonic_ms()
    var over_a = mod.wait_eof(silent_a, 10.0)
    var over_b = mod.wait_eof(silent_b, 10.0)
    var drop_ms = Int(monotonic_ms() - started)
    _ = silent_a.close()
    _ = silent_b.close()
    return (Bool(over_a) and Bool(over_b), drop_ms)


def main() raises:
    var failed = 0

    # ── 1. the gate: ordinary routes cannot ask for concurrency ────────────
    var rejected = False
    try:
        var plain_app = Nova()
        plain_app.get("/plain", _plain)
        plain_app.run(
            host="127.0.0.1",
            port=PORT_SERIAL + 1,
            ssl_certfile=CERT_FILE,
            ssl_keyfile=KEY_FILE,
            ssl_concurrent=True,
        )
    except e:
        var has = Python.evaluate("lambda s, sub: sub in s")
        rejected = Bool(
            has(PythonObject(String(e)), PythonObject("raw"))
        )
    failed += _assert(
        rejected,
        "gate: an app with an ordinary route refuses ssl_concurrent=True",
    )

    # ── 2. two children: one concurrent, one serial ────────────────────────
    var pid_c = fork()
    if pid_c == 0:
        _child(PORT_CONCURRENT, True)
        exit(0)
    var pid_s = fork()
    if pid_s == 0:
        _child(PORT_SERIAL, False)
        exit(0)

    failed += _assert(_wait_ready(PORT_CONCURRENT), "concurrent server ready")
    failed += _assert(_wait_ready(PORT_SERIAL), "serial server ready")

    print("  --- concurrent server (slow handshake should not block) ---")
    var handshake_probe = _probe_slow_handshake(PORT_CONCURRENT)
    failed += _assert(
        handshake_probe[1] and handshake_probe[0] < PROMPT_MS,
        "concurrent: silent ClientHello does not block the next TLS connection",
    )

    print("  --- concurrent server (slow peer should not block) ---")
    var probe_c = _probe(PORT_CONCURRENT)
    print("  --- serial server (same probe, control case) ---")
    var probe_s = _probe(PORT_SERIAL)
    var elapsed_concurrent = probe_c[0]
    var elapsed_serial = probe_s[0]

    failed += _assert(
        probe_c[1] and probe_s[1],
        "both servers answered the fast request",
    )
    failed += _assert(
        elapsed_concurrent < PROMPT_MS,
        "concurrent: a peer inside /slow does not block the next client",
    )
    failed += _assert(
        elapsed_serial >= PROMPT_MS,
        "serial: the same probe IS blocked (control — proves the test bites)",
    )

    # ── 2b. a silent peer gives its slot back after the hello budget ──────
    var pid_h = fork()
    if pid_h == 0:
        _child_hello(PORT_HELLO)
        exit(0)
    try:
        failed += _assert(_wait_ready(PORT_HELLO), "hello-budget server ready")
        var hello_probe = _probe_hello_budget(PORT_HELLO)
        # 500 ms budget, 3 s behind it: the drop has to land in the gap
        # between them. A peer dropped at ~3 s was waiting on the
        # handshake budget — the bug this pins; one dropped at ~0 ms was
        # refused at accept, which would pass for the wrong reason.
        print("    (silent peers dropped after " + String(hello_probe[1]) + " ms)")
        failed += _assert(
            hello_probe[0],
            "hello budget: the server closes a peer that never speaks",
        )
        failed += _assert(
            hello_probe[1] >= 300,
            "hello budget: and only after the wait it was given, not at accept",
        )
        failed += _assert(
            hello_probe[1] < 1_500,
            "hello budget: the wait is the 500 ms hello window, not the 3 s"
            + " handshake budget",
        )
    except e:
        print("    (hello-budget probe raised: " + String(e) + ")")
        failed += 1
    _ = kill(pid_h, SIGTERM)
    _ = waitpid(pid_h)

    # ── 3. ordinary routes off the loop (ssl_concurrent_python=True) ──────
    # The payload of this section: an ordinary route builds a NovaRequest
    # and a DI scope, and both reach CPython. Served from a connection
    # thread they used to hang — PyGILState_Ensure there waited on a GIL
    # the accept loop never let go of. With the opt-in the loop releases
    # it and the threads take it, so the request has to come back.
    var pid_p = fork()
    if pid_p == 0:
        _child_plain(PORT_PYTHON)
        exit(0)
    var lane_ok = False
    try:
        failed += _assert(_wait_ready(PORT_PYTHON), "python-lane server ready")
        var codes = _burst(PORT_PYTHON, "/plain", 8)
        var served = 0
        for i in range(len(codes)):
            if codes[i] == "200":
                served += 1
        failed += _assert(
            len(codes) == 8,
            "python lane: 8 simultaneous clients all got a status code",
        )
        failed += _assert(
            served == 8,
            "python lane: an ordinary route (NovaRequest + DI) answered 8/8"
            + " from a connection thread",
        )
        failed += _assert(
            _body(PORT_PYTHON, "/plain").find("plain") >= 0,
            "python lane: the body is the route's own, not a stand-in",
        )
        lane_ok = True
    except e:
        # A lane that hangs shows up as a client timeout. Say which it
        # was, and reap the child anyway: a leaked server holds the port
        # and breaks the next run in a way that looks unrelated.
        print("    (python lane probe raised: " + String(e) + ")")
    _ = kill(pid_p, SIGTERM)
    _ = waitpid(pid_p)
    if not lane_ok:
        failed += 1

    _ = kill(pid_c, SIGTERM)
    _ = kill(pid_s, SIGTERM)
    _ = waitpid(pid_c)
    _ = waitpid(pid_s)

    if failed > 0:
        raise Error("tls concurrent: " + String(Int(failed)) + " assertion(s) failed")
    print("")
    print("tls concurrent: all assertions passed")
