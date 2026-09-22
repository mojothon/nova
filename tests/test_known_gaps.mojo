"""Known-gap pinning tests (PLAN.md § known gaps — section 103).

One behaviour that the audit flagged as a *probable* defect. The point of
this file is to turn it from "suspected" into "acknowledged": every
assertion here records **what the code does today**, not what it should
do. Each gap carries a control assertion that proves the surrounding
machinery works, so a failure here means "the gap changed", never "the
test is confused".

**If a gap gets fixed, the matching assertion goes red — that is the
signal to delete it and move the fact into the docs, not to weaken it.**

1. ``TaskBroker.consume`` is ``BRPOP``: the message leaves the queue
   before the handler runs, so a worker crash loses it for good.
   (Roadmap V2-17 — deferred past 2.0: the fix changes ``consume``'s
   semantics, so it rides the next MAJOR.)

Three gaps used to live here and left on 2026-09-23, when V2-15 flipped
the four security defaults: ``production()`` now ships a CSP, the session
cookie carries ``Secure``, CSRF compares tokens in constant time and
``jwt_verify`` enforces ``nbf``. Their facts moved into the tests of the
modules that own them — :mod:`tests.test_security`,
:mod:`tests.test_session`, :mod:`tests.test_jwt` — which assert the
behaviour instead of pinning its absence. The switches stayed behind as
opt-outs; see :func:`_flipped_defaults_have_opt_outs`.

Requires ``redis-server`` for gap 1 (same throwaway instance on 6399
that section 66 starts; override with ``NOVA_REDIS_PORT``).
"""

from std.python import Python

from nova.middlewares.configs import CsrfConfig, SecurityHeadersConfig
from nova.security.csrf import _token_matches
from nova.security.jwt import jwt_verify
from nova.session.middleware import SessionMiddleware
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


# ── 1. BRPOP loses the message ────────────────────────────────────────────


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


# ── 2. the opt-out switches (V2-15) ──────────────────────────────────────


def _flipped_defaults_have_opt_outs() raises:
    """Every flipped default can be taken back off.

    The four defaults flipped together at MAJOR (roadmap V2-15), and each
    switch that used to be an opt-in is now an opt-out. These pins are
    what keep "flip the default" from being a one-way door: if an opt-out
    stops working these go red while the default itself stays put, which
    is exactly the split we want.
    """
    # CSP — production() ships one now; csp="" is the way back to none.
    var policy = "default-src \'self\'; object-src \'none\'"
    check(
        SecurityHeadersConfig.production().content_security_policy != "",
        "default: production() ships a CSP",
    )
    check(
        SecurityHeadersConfig.production(csp="").content_security_policy == "",
        "opt-out: production(csp=\"\") sends none",
    )
    check(
        SecurityHeadersConfig.production(csp=policy).content_security_policy
        == policy,
        "opt-out: a passed policy still replaces the default",
    )

    # Session cookie — Secure by default, and removable.
    check(
        SessionMiddleware().secure == True,
        "default: the session cookie is Secure",
    )
    check(
        SessionMiddleware(secure=False).secure == False,
        "opt-out: SessionMiddleware(secure=False) takes it back off",
    )

    # CSRF — constant-time by default, and switchable.
    check(
        CsrfConfig().constant_time == True,
        "default: tokens are compared in constant time",
    )
    check(
        _token_matches("abc123", "abc123", True),
        "control: equal tokens still match under constant_time",
    )
    check(
        not _token_matches("abc123", "abc124", True),
        "control: a differing token is rejected by the constant-time compare",
    )
    check(
        not _token_matches("abc123", "abc1234", True),
        "control: a longer token is rejected — the length gate still holds",
    )
    check(
        _token_matches("abc123", "abc123", False),
        "opt-out: with the flag off this is `==` — constant_time did not "
        "become unconditional",
    )

    # JWT nbf — enforced by default, and skippable.
    var not_yet = _mk_token(JWT_SECRET, 3600, 7200)
    check(
        not _verify_ok(JWT_SECRET, not_yet, True),
        "default: a token whose nbf is 2h in the future is rejected",
    )
    check(
        _verify_ok(JWT_SECRET, not_yet, False),
        "opt-out: jwt_verify(..., verify_nbf=False) accepts the same token",
    )
    var started = _mk_token(JWT_SECRET, 3600, -7200)
    check(
        _verify_ok(JWT_SECRET, started, True),
        "control: a token whose nbf has passed still verifies",
    )


# ── runner ────────────────────────────────────────────────────────────────


def main() raises:
    _gap_brpop_loses_message()
    _flipped_defaults_have_opt_outs()
    print(
        "test_known_gaps: all pins hold — the BRPOP gap is still as "
        "documented, and each default V2-15 flipped has a switch that "
        "takes it back off"
    )
