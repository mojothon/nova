"""LegacyErrorBodiesMiddleware — the way back out of RFC 9457.

Since 2.0 every error Nova produces on its own is an
``application/problem+json`` document (V2-01), and no middleware has to
be installed for that to be true.  This is the exit: install it and
error responses go back to the 1.x shape::

    from nova.middlewares.legacy_errors import LegacyErrorBodiesMiddleware

    app.add_middleware(LegacyErrorBodiesMiddleware().install()^)

What it does, per response:

* status < 400 → untouched.
* not ``application/problem+json`` → untouched (a body Nova did not
  write is not ours to rewrite).
* otherwise → ``{"status": N, "detail": ...}``, with ``detail`` carried
  across **as JSON**, so a value that was an array or a quoted string
  keeps being one.

The honest limit: **1.x never had a single error shape.**  Recovery sent
``{"error": "..."}``, validation sent ``{"detail": [...]}``, and a route
miss sent no body at all — which is precisely why one middleware cannot
reproduce "the old behaviour" byte for byte.  What it reproduces is the
shape the built-in exception handler used, since that is the one most
clients parsed; validation errors come back as ``{"detail": [...]}``
because that is what they were.  A client that depends on the exact
bytes of one particular path still needs its own
``add_exception_handler`` for that status.
"""

from std.collections import List

from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.problem import PROBLEM_CONTENT_TYPE, legacy_body
from nova.middlewares.configs import middleware_config_none


struct LegacyErrorBodiesMiddleware(Movable, Copyable):
    """Rewrite problem documents back into 1.x error bodies."""

    def __init__(out self):
        """Nothing to configure: installing it is the whole decision."""
        pass

    def install(mut self) raises -> MiddlewareHandler:
        """Return a ``MiddlewareHandler`` (this middleware has no config)."""
        return MiddlewareHandler(
            _legacy_fn, middleware_config_none(), python_free=True
        )


def _legacy_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Send errors out in the shape 1.x clients parsed."""
    var resp = pipeline.next(req^)
    if resp.status < 400:
        return resp^
    var content_type = String(resp.headers.get("Content-Type"))
    if content_type.find(PROBLEM_CONTENT_TYPE) < 0:
        return resp^

    var doc = _body_text(resp.body)
    var out = legacy_body(resp.status, doc)
    var body = List[UInt8]()
    for b in out.as_bytes():
        body.append(b)
    resp.body = body^
    resp.headers.set("Content-Type", "application/json; charset=utf-8")
    resp.headers.set("Content-Length", String(out.byte_length()))
    return resp^


def _body_text(mut body: List[UInt8]) raises -> String:
    """Response bytes as text (error bodies are small; a copy is fine)."""
    var copy = List[UInt8]()
    for i in range(len(body)):
        copy.append(body[i])
    return String(unsafe_from_utf8=Span[UInt8, _](copy))
