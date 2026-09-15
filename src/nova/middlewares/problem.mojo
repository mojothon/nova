"""ProblemDetailsMiddleware — rewrite error responses as RFC 9457.

Opt-in on purpose. Nova is past 1.0.0, which means the *shape* of an
error response is part of the behaviour users depend on; silently
turning every ``{"error": "..."}`` into a problem document would be a
breaking change delivered as a patch. Install this middleware to opt
in, and it applies to every error on the way out — including bodies
that handlers still write by hand.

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
from std.python import Python, PythonObject

from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.problem import PROBLEM_CONTENT_TYPE, problem_from_body
from nova.middlewares._config import (
    _next_id,
    _mw_config_store,
    _mw_config_get,
    _py_bool_val,
    _py_bool_from_obj,
)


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
        """Store config and return a ``MiddlewareHandler``."""
        var config = Python.dict()
        var _set = Python.evaluate("lambda d,k,v: d.__setitem__(k, v)")
        _ = _set(
            config,
            PythonObject("include_instance"),
            _py_bool_val(self.include_instance),
        )

        var key = "problem_" + String(_next_id())
        _mw_config_store(key, config)

        var sys_mod = Python.import_module("sys")
        sys_mod._nova_mw_problem_key = PythonObject(key)

        return MiddlewareHandler(_problem_fn)


def _problem_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Rewrite error responses into problem documents."""
    var config = _mw_config_get(
        String(Python.import_module("sys")._nova_mw_problem_key)
    )
    var include_instance = _py_bool_from_obj(config["include_instance"])
    var url = req.url

    var resp = pipeline.next(req^)
    if resp.status < 400:
        return resp^

    var content_type = String(resp.headers.get("Content-Type"))
    if content_type.find(PROBLEM_CONTENT_TYPE) >= 0:
        return resp^  # already a problem document — idempotent

    var body = _safe_body_text(resp.body)
    var instance = url if include_instance else String("")
    var out = problem_from_body(resp.status, body, instance).to_response()
    _carry_headers(resp, out)
    return out^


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
