"""ProblemDetailsMiddleware — rewrite error responses as RFC 9457.

What this is for changed in 2.0 (V2-01). Since then the framework's own
errors are problem documents with nothing installed: the dispatcher,
the recovery middleware, validation, CSRF and the rate limiter all
render them themselves.

What is left for this middleware is the part a *default* cannot do —
rewriting error bodies the **application** wrote by hand, and taking
``instance`` back out of documents it did not write. Install it and the
shape of your own ``{"error": ...}`` bodies changes; do not, and nothing
the framework produced differs either way.

Going the other way entirely is
:class:`nova.middlewares.legacy_errors.LegacyErrorBodiesMiddleware`
(through :meth:`nova.app.Nova.use_legacy_error_bodies`), which is what
an application installs when its clients are not ready.

Usage::

    var problems = ProblemDetailsMiddleware()
    app.add_middleware(problems.install()^)

Install it **before** ``RecoveryMiddleware``: the middleware chain is an
onion, and only something outside recovery can see the 500 it produces.

What it does, per response:

* status < 400 → untouched.
* already ``application/problem+json`` → untouched (idempotent, so
  nesting two of them is harmless).
* otherwise → rebuilt as a problem document, with ``detail`` recovered
  from the old body when that body was JSON.
* ``Retry-After`` / ``WWW-Authenticate`` / ``Allow`` / ``Vary`` are
  carried across: they carry semantics a problem document cannot
  express, and dropping them would turn a 429 into a useless one.
"""

from std.collections import List

from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.problem import (
    PROBLEM_CONTENT_TYPE,
    problem_from_body,
    strip_instance,
)
from nova.middlewares.configs import ProblemConfig, middleware_config_problem


comptime _CARRIED = "Retry-After|WWW-Authenticate|Allow|Vary"
"""Response headers preserved across the rewrite (pipe-separated)."""


struct ProblemDetailsMiddleware(Movable, Copyable):
    """Rewrite 4xx/5xx responses as ``application/problem+json``.

    Fields:
        include_instance: Put the request path in the ``instance``
            member. Turn this off if paths are sensitive (they can
            carry ids and tokens).
    """

    var include_instance: Bool

    def __init__(out self):
        self.include_instance = True

    def __init__(out self, include_instance: Bool):
        self.include_instance = include_instance

    def install(mut self) raises -> MiddlewareHandler:
        """Return a ``MiddlewareHandler`` carrying this instance's config."""
        var config = ProblemConfig(self.include_instance)
        return MiddlewareHandler(
            _problem_fn,
            middleware_config_problem(config^),
            python_free=True,
        )


def _problem_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Rewrite error responses into problem documents."""
    var config = pipeline.cfg().value()[].problem.copy()
    var include_instance = config.include_instance
    var url = req.url

    var resp = pipeline.next(req^)
    if resp.status < 400:
        return resp^

    var content_type = String(resp.headers.get("Content-Type"))
    if content_type.find(PROBLEM_CONTENT_TYPE) >= 0:
        if include_instance:
            return resp^  # already a problem document — idempotent
        # Already a problem document, but the producing side put the
        # request path in it: honour include_instance=False by taking the
        # member back out.
        var stripped = strip_instance(_safe_body_text(resp.body))
        var out = _problem_json_response(resp.status, stripped)
        _carry_headers(resp, out)
        return out^

    var body = _safe_body_text(resp.body)
    var instance = url if include_instance else String("")
    var out = problem_from_body(resp.status, body, instance).to_response()
    _carry_headers(resp, out)
    return out^


def _problem_json_response(status: Int, doc: String) raises -> Response:
    """Wrap an already-rendered problem document in a response.

    Separate from :meth:`ProblemDetail.to_response` because the caller
    here holds text, not a problem object.
    """
    var body = List[UInt8]()
    for b in doc.as_bytes():
        body.append(b)
    var resp = Response(status=status, body=body^)
    resp.headers.set("Content-Type", PROBLEM_CONTENT_TYPE)
    resp.headers.set("Content-Length", String(doc.byte_length()))
    return resp^


def _carry_headers(mut src: Response, mut dst: Response) raises:
    """Copy the headers a problem document cannot express."""
    var names = _CARRIED.split("|")
    for i in range(len(names)):
        var name = String(names[i])
        var value = String(src.headers.get(name))
        if value.byte_length() > 0:
            dst.headers.set(name, value)


def _safe_body_text(mut body: List[UInt8]) -> String:
    """Response bytes as text, or ``""`` if they are not text at all.

    Error bodies are almost always UTF-8, but "almost" is not "always"
    (a compressed or binary 4xx is possible), and a rewrite that throws
    would turn a readable error into a 500.
    """
    try:
        return _body_text(body)
    except:
        return String("")


def _body_text(mut body: List[UInt8]) raises -> String:
    """Response bytes as text (error bodies are small; copy is fine)."""
    var copy = List[UInt8]()
    for i in range(len(body)):
        copy.append(body[i])
    return String(unsafe_from_utf8=Span[UInt8, _](copy))
