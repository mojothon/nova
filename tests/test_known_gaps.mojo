"""Known-gap pinning tests (PLAN.md § known gaps — section 103).

One behaviour that the audit flagged as a *probable* defect. The point of
this file is to turn it from "suspected" into "acknowledged": every
assertion here records **what the code does today**, not what it should
do. Each gap carries a control assertion that proves the surrounding
machinery works, so a failure here means "the gap changed", never "the
test is confused".

**If a gap gets fixed, the matching assertion goes red — that is the
signal to delete it and move the fact into the docs, not to weaken it.**

Gap 1 lived here until 2026-09-24: ``TaskBroker.consume`` was
   ``BRPOP``, so a worker crash lost the message for good (roadmap
   V2-17). 4.0.0 flipped the default onto the reserve/ack path, so the
   gap is closed and the fact moved to
   :mod:`tests.test_broker_reliable_switch`, which asserts the behaviour
   instead of pinning its absence.

Three gaps used to live here and left on 2026-09-23, when V2-15 flipped
the four security defaults: ``production()`` now ships a CSP, the session
cookie carries ``Secure``, CSRF compares tokens in constant time and
``jwt_verify`` enforces ``nbf``. Their facts moved into the tests of the
modules that own them — :mod:`tests.test_security`,
:mod:`tests.test_session`, :mod:`tests.test_jwt` — which assert the
behaviour instead of pinning its absence. The switches stayed behind as
opt-outs; see :func:`_flipped_defaults_have_opt_outs`.

Redis is no longer needed for what remains here — it left with gap 1.
"""

from std.python import Python

from nova.middlewares.configs import CsrfConfig, SecurityHeadersConfig
from nova.security.csrf import _token_matches
from nova.security.jwt import jwt_verify
from nova.session.middleware import SessionMiddleware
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
    _flipped_defaults_have_opt_outs()
    print(
        "test_known_gaps: all pins hold — each default V2-15 flipped has "
        "a switch that takes it back off"
    )
