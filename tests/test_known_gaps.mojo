"""Known-gap pinning tests (PLAN.md § known gaps — section 103).

Four behaviours that the audit flagged as *probable* defects. The point
of this file is to turn each one from "suspected" into "acknowledged":
every assertion here records **what the code does today**, not what it
should do. Each gap carries a control assertion that proves the
surrounding machinery works, so a failure here means "the gap changed",
never "the test is confused".

**If a gap gets fixed, the matching assertion goes red — that is the
signal to delete it and move the fact into the docs, not to weaken it.**
Gap 1 (the static date axis) went that way on 2026-09-20: V2-16 added
``If-Modified-Since`` to the request grab list, the pin went red and was
replaced by ``_test_date_axis_survives_the_onion`` in
:mod:`tests.test_static`, which asserts the behaviour instead of pinning
its absence.

1. ``SecurityHeadersConfig.production()`` still ships no CSP.
2. ``SessionMiddleware`` defaults ``secure=False``.
3. ``jwt_verify`` ignores ``nbf`` (but does honour ``exp``).
4. ``TaskBroker.consume`` is ``BRPOP``: the message leaves the queue
   before the handler runs, so a worker crash loses it for good.

Requires ``redis-server`` for gap 4 (same throwaway instance on 6399
that section 66 starts; override with ``NOVA_REDIS_PORT``).
"""

from std.python import Python

from nova.middlewares.configs import CsrfConfig, SecurityHeadersConfig
from nova.security.csrf import _token_matches
from nova.security.jwt import jwt_verify
from nova.session.middleware import SameSite, SessionMiddleware
from nova.tasks.broker import TaskBroker
from nova.tasks.redis_client import RedisClient
from nova.testing.check import check
from nova.testing.client import TestClient


comptime JWT_SECRET = "gap-probe-secret-key-0123456789!!"

comptime JWT_HELPER = "import hmac, hashlib, base64, json, time\ndef b64(b):\n    return base64.urlsafe_b64encode(b).rstrip(b'=').decode()\ndef make(secret, exp_delta, nbf_delta):\n    now = int(time.time())\n    h = b64(json.dumps({'alg': 'HS256', 'typ': 'JWT'}, separators=(',', ':')).encode())\n    p = b64(json.dumps({'sub': '1', 'role': 'user', 'email': 'a@b.c', 'iat': now, 'exp': now + exp_delta, 'nbf': now + nbf_delta}, separators=(',', ':')).encode())\n    s = b64(hmac.new(secret.encode(), (h + '.' + p).encode(), hashlib.sha256).digest())\n    return h + '.' + p + '.' + s\n"


# ── helpers ───────────────────────────────────────────────────────────────


def _mk_token(secret: String, exp_delta: Int, nbf_delta: Int) raises -> String:
    """A real HS256 token built in Python — nova must not care who signed."""
    var mk = Python.evaluate(
        "lambda src, sec, e, n: (lambda g: (exec(src, g), g['make'](sec, e, n))[1])({})"
    )
    return String(mk(JWT_HELPER, secret, exp_delta, nbf_delta))


def _verify_ok(secret: String, token: String, verify_nbf: Bool = False) -> Bool:
    """True when ``jwt_verify`` accepts the token."""
    try:
        var claims = jwt_verify(secret, token, verify_nbf)
        _ = claims
        return True
    except:
        return False


def _redis_port() raises -> Int:
    var getenv = Python.evaluate(
        "lambda k, d: __import__('os').environ.get(k, d)"
    )
    return Int(py=getenv("NOVA_REDIS_PORT", "6399"))


# ── 1. CSP in production() ────────────────────────────────────────────────


def _gap_csp_absent_in_production() raises:
    """``production()`` tightens HSTS but still ships an empty CSP.

    An empty default is a defensible opt-in (the constructor comment says
    so). A preset literally named ``production`` that hardens HSTS and
    leaves CSP blank is not — CSP is the one header that blunts XSS.
    """
    var d = SecurityHeadersConfig()
    check(
        d.content_security_policy == "",
        "control: the default CSP is empty by design (opt-in)",
    )
    check(
        d.x_frame_options == "DENY",
        "control: the default does harden other headers (X-Frame-Options)",
    )

    var p = SecurityHeadersConfig.production()
    check(
        p.hsts_max_age != 0,
        "control: production() does tighten HSTS — so the preset is "
        "supposed to raise the bar",
    )
    check(
        p.content_security_policy == "",
        "KNOWN GAP: SecurityHeadersConfig.production() still ships an "
        "empty Content-Security-Policy. Red here means production() now "
        "sets a CSP; delete this pin.",
    )


# ── 2. session cookie Secure ──────────────────────────────────────────────


def _gap_session_secure_off() raises:
    """The session cookie defaults to ``secure=False``.

    HttpOnly and SameSite=Lax are both on by default, so this is not "the
    cookie is wide open" — it is one attribute left off, the one that keeps
    the session id off a plaintext connection.
    """
    var mw = SessionMiddleware()
    check(
        mw.secure == False,
        "KNOWN GAP: SessionMiddleware defaults secure=False, so the "
        "session cookie is offered over plaintext HTTP too. Red here means "
        "the default flipped; delete this pin.",
    )
    check(
        mw.http_only == True,
        "control: HttpOnly is on by default — the defaults are not simply "
        "all-permissive",
    )
    check(
        mw.same_site == SameSite.LAX,
        "control: SameSite defaults to Lax — secure=False is the outlier",
    )


# ── 3. JWT nbf ────────────────────────────────────────────────────────────


def _gap_jwt_nbf_unchecked() raises:
    """``nbf`` is never looked at; ``exp`` is.

    A token that is not yet valid verifies cleanly. Paired with an expired
    token that is rejected, which proves the module does read time claims —
    it just does not read this one.
    """
    var not_yet = _mk_token(JWT_SECRET, 3600, 7200)
    check(
        _verify_ok(JWT_SECRET, not_yet),
        "KNOWN GAP: a token whose nbf is 2h in the future is accepted — "
        "jwt_verify never reads nbf. Red here means nbf is now enforced; "
        "delete this pin.",
    )

    var expired = _mk_token(JWT_SECRET, -3600, -7200)
    check(
        not _verify_ok(JWT_SECRET, expired),
        "control: an expired token is rejected — time claims are honoured, "
        "only nbf is skipped",
    )


# ── 4. BRPOP loses the message ────────────────────────────────────────────


def _gap_brpop_loses_message() raises:
    """``consume`` is ``BRPOP``: the message is gone before the handler runs.

    Nothing moves it to a processing list, so there is no ack, no
    visibility timeout, nothing to reclaim. A worker that dies mid-handler
    loses the task outright — and the queue, the DLQ and every later
    ``consume`` all insist it never existed.
    """
    var host = "127.0.0.1"
    var port = _redis_port()
    var queue = "gap:jobs"

    var broker = TaskBroker.connect(host, port)
    check(broker.ping(), "redis reachable on 127.0.0.1:" + String(port))
    broker.flush(queue)

    var payload = Python.evaluate("lambda: {'n': 1}")()
    var task_id = broker.enqueue(queue, payload, max_attempts=3)
    check(task_id.byte_length() > 0, "control: enqueue returns an id")
    check(
        broker.pending(queue) == 1,
        "control: pending() == 1 after enqueue (got "
        + String(broker.pending(queue))
        + ")",
    )

    var consumed = broker.consume(queue, timeout_sec=2)
    check(consumed is not None, "control: consume() hands back the message")

    # The handler has NOT run — we simply drop it, as a crashed worker would.
    check(
        broker.pending(queue) == 0,
        "KNOWN GAP: the message is already out of the queue before the "
        "handler ran (BRPOP, no processing list) — pending() == "
        + String(broker.pending(queue)),
    )
    check(
        broker.dlq_size(queue) == 0,
        "KNOWN GAP: it is not in the DLQ either — there is no backup "
        "location at all",
    )

    # Control: a second consumer finds nothing. If reclaim ever lands, this
    # turns red and the pin should go.
    var again = broker.consume(queue, timeout_sec=1)
    check(
        again is None,
        "KNOWN GAP: after a 'crashed' worker the message never comes back "
        "— a later consume() sees an empty queue. Red here means "
        "visibility timeout / reclaim now exists; delete this pin.",
    )
    broker.close()


# ── 5. the opt-in switches (V2-15) ──────────────────────────────────────


def _gaps_have_opt_in_switches() raises:
    """Every gap above is reachable today, through a switch.

    The four defaults are frozen until MAJOR (roadmap V2-15), but none of
    them is a dead end: each has an opt-in a caller can turn on right
    now. These pins are what make "just add a switch" an answer instead
    of a promise — if a switch stops working these go red while the gap
    pins above stay green, which is exactly the split we want.
    """
    # CSP — production() takes one now.
    var policy = "default-src 'self'; object-src 'none'"
    var hardened = SecurityHeadersConfig.production(csp=policy)
    check(
        hardened.content_security_policy == policy,
        "opt-in: SecurityHeadersConfig.production(csp=…) ships that CSP — "
        "the gap is closable without patching nova",
    )
    check(
        SecurityHeadersConfig.production().content_security_policy == "",
        "control: passing nothing still ships no CSP — the switch did not "
        "quietly turn itself on",
    )

    # Session cookie — secure=True is honoured.
    check(
        SessionMiddleware(secure=True).secure == True,
        "opt-in: SessionMiddleware(secure=True) marks the cookie Secure — "
        "the gap is closable without patching nova",
    )
    check(
        SessionMiddleware().secure == False,
        "control: the default is still False — the switch did not quietly "
        "turn itself on",
    )

    # CSRF — constant-time comparison.
    check(
        CsrfConfig().constant_time == False,
        "control: CsrfConfig.constant_time defaults off (today's `==`)",
    )
    check(
        _token_matches("abc123", "abc123", True),
        "opt-in: equal tokens still match under constant_time",
    )
    check(
        not _token_matches("abc123", "abc124", True),
        "opt-in: a differing token is rejected by the constant-time compare",
    )
    check(
        not _token_matches("abc123", "abc1234", True),
        "opt-in: a longer token is rejected — the length gate still holds "
        "in constant-time mode",
    )
    check(
        _token_matches("abc123", "abc123", False),
        "control: with the flag off this is `==` — constant_time did not "
        "become unconditional",
    )

    # JWT nbf — verify_nbf enforces it.
    var not_yet = _mk_token(JWT_SECRET, 3600, 7200)
    check(
        not _verify_ok(JWT_SECRET, not_yet, True),
        "opt-in: jwt_verify(..., verify_nbf=True) rejects a token whose nbf "
        "is 2h in the future",
    )
    check(
        _verify_ok(JWT_SECRET, not_yet, False),
        "control: without the flag the same token is still accepted — "
        "verify_nbf did not quietly turn itself on",
    )
    var started = _mk_token(JWT_SECRET, 3600, -7200)
    check(
        _verify_ok(JWT_SECRET, started, True),
        "control: verify_nbf does not reject a token whose nbf has passed",
    )


# ── runner ────────────────────────────────────────────────────────────────


def main() raises:
    _gap_csp_absent_in_production()
    _gap_session_secure_off()
    _gap_jwt_nbf_unchecked()
    _gap_brpop_loses_message()
    _gaps_have_opt_in_switches()
    print(
        "test_known_gaps: all pins hold — the four gaps are still as "
        "documented, and each of the four frozen defaults has a switch "
        "that closes it today"
    )
