"""RFC 9457 problem details — document shape and opt-in adoption.

Two things get tested here. The first is the document itself: every
body this module emits has to survive a **real parser** (``loads``),
because a hand-built JSON object that merely *looks* right in a
substring assertion is exactly the bug class this replaces.

The second is where the shape comes from. In 1.x it was opt-in: without
``ProblemDetailsMiddleware`` installed, the old bodies stayed exactly as
they were. Since 2.0 (V2-01) the *producing* side is the default — the
framework's own errors are problem documents with no middleware
installed, and the result no longer depends on where a middleware sits
in the chain. What is still true: a body a **handler** wrote by hand is
the handler's, and comes out untouched.

The third is the way out. ``LegacyErrorBodiesMiddleware`` turns problem
documents back into the 1.x shape for an application that cannot move
its clients yet.
"""

from std.collections import List

from json import loads

from nova.app import Nova
from nova.http.exception import http_exception
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http import Response, StaticFiles
from nova.http.problem import (
    PROBLEM_CONTENT_TYPE,
    ProblemDetail,
    _truncate,
    legacy_body,
    problem,
    problem_from_body,
    strip_instance,
    title_for_status,
    validation_problem,
)
from nova.http.responses import text
from nova.middlewares.problem import ProblemDetailsMiddleware
from nova.middlewares.recovery import RecoveryMiddleware
from nova.security.csrf import CsrfMiddleware
from nova.testing import TestClient, body_text
from nova.testing.check import check
from nova.validation import Field, Schema


# ── Document shape ───────────────────────────────────────────────


def case_document_parses_and_carries_every_member() raises:
    """The five standard members, verified by a real parser."""
    var p = problem(404, "no such thing", "/nope")
    var doc = p.to_json()
    var parsed = loads(doc)
    check(parsed.is_object(), "a problem is a JSON object")
    check(
        parsed["type"].string_value() == "about:blank",
        "type defaults to about:blank",
    )
    check(
        parsed["title"].string_value() == "Not Found",
        "title comes from the status",
    )
    check(parsed["status"].int_value() == 404, "status is present")
    check(
        parsed["detail"].string_value() == "no such thing", "detail is present"
    )
    check(parsed["instance"].string_value() == "/nope", "instance is present")


def case_optional_members_are_omitted_when_empty() raises:
    """A problem must not carry empty strings — clients render them."""
    var doc = problem(500).to_json()
    check(doc.find("detail") < 0, "no detail member when there is no detail")
    check(
        doc.find("instance") < 0, "no instance member when there is no instance"
    )
    check(loads(doc).is_object(), "the shorter document still parses")


def case_response_carries_the_media_type() raises:
    """Content type and status come along for free."""
    var resp = problem(503, "try later", "/queue").to_response()
    check(resp.status == 503, "status is preserved")
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "content type is application/problem+json",
    )
    check(
        String(resp.headers.get("Content-Length")).find("0") != 0,
        "Content-Length is not zero",
    )
    check(loads(body_text(resp)).is_object(), "the response body parses")


def case_titles_come_from_the_status() raises:
    """The title table covers the statuses Nova actually returns."""
    check(title_for_status(400) == "Bad Request", "400")
    check(title_for_status(401) == "Unauthorized", "401")
    check(title_for_status(403) == "Forbidden", "403")
    check(title_for_status(404) == "Not Found", "404")
    check(title_for_status(405) == "Method Not Allowed", "405")
    check(title_for_status(422) == "Unprocessable Content", "422")
    check(title_for_status(429) == "Too Many Requests", "429")
    check(title_for_status(406) == "Not Acceptable", "406")
    check(title_for_status(408) == "Request Timeout", "408")
    check(title_for_status(409) == "Conflict", "409")
    check(title_for_status(413) == "Content Too Large", "413")
    check(title_for_status(415) == "Unsupported Media Type", "415")
    check(title_for_status(501) == "Not Implemented", "501")
    check(title_for_status(502) == "Bad Gateway", "502")
    check(title_for_status(504) == "Gateway Timeout", "504")
    check(title_for_status(599) == "Error", "the fallback names plain Error")
    check(title_for_status(500) == "Internal Server Error", "500")
    check(title_for_status(503) == "Service Unavailable", "503")
    check(
        title_for_status(599) == "Error", "an unknown status still gets a title"
    )


def case_extension_members_stay_typed() raises:
    """Arrays stay arrays — not flattened into a string."""
    var errors = List[String]()
    errors.append("email is required")
    errors.append("age must be > 0")
    var doc = validation_problem(errors, "/signup").to_json()
    var parsed = loads(doc)
    check(parsed["errors"].is_array(), "errors is a JSON array, not a string")
    check(parsed["status"].int_value() == 422, "validation is 422")
    check(
        parsed["title"].string_value() == "Unprocessable Content",
        "title is 422's",
    )

    # A SINGLE error is also promoted to the detail member — the
    # len(errors) == 1 guard.  Flipping it (== -> !=) promotes every
    # multi-error problem's first message instead, and leaves the
    # single-error detail empty.
    var single = List[String]()
    single.append("email is required")
    var one = loads(validation_problem(single, "/signup").to_json())
    check(
        one["detail"].string_value() == "email is required",
        "a single error is promoted to detail",
    )


# ── Converting the bodies Nova already writes ────────────────────


def case_legacy_shapes_are_recognised() raises:
    """``detail``, then ``error``, then ``message``."""
    var p = problem_from_body(404, '{"status":404,"detail":"no route"}')
    check(
        loads(p.to_json())["detail"].string_value() == "no route",
        "detail is picked up",
    )
    var e = problem_from_body(500, '{"error":"boom"}')
    check(
        loads(e.to_json())["detail"].string_value() == "boom",
        "error is picked up",
    )
    var m = problem_from_body(400, '{"message":"bad input"}')
    check(
        loads(m.to_json())["detail"].string_value() == "bad input",
        "message is picked up",
    )


def case_existing_escapes_are_not_escaped_again() raises:
    """A value carried across from JSON is copied as JSON.

    Re-escaping it is the classic double-escape: ``\\"`` in the source
    becomes ``\\\\\\"`` in the output, and the client sees a backslash
    the server never sent.
    """
    var p = problem_from_body(404, '{"detail":"no \\"such\\" user"}')
    var parsed = loads(p.to_json())
    check(
        parsed["detail"].string_value() == 'no "such" user',
        "the value arrives exactly as written",
    )


def case_legacy_key_precedence_is_detail_first() raises:
    """All three legacy keys together: ``detail`` then ``error``.

    Each key was only ever fed ALONE, so a mutant reordering the
    fallback chain (error before detail, say) passed every test —
    the precedence contract in the docstring needs a body carrying
    all three at once.
    """
    var p = problem_from_body(
        404,
        '{"status":404,"detail":"from-detail","error":"from-error","message":"from-message"}',
    )
    check(
        loads(p.to_json())["detail"].string_value() == "from-detail",
        "detail beats error and message",
    )
    var p2 = problem_from_body(
        500,
        '{"error":"from-error","message":"from-message"}',
    )
    check(
        loads(p2.to_json())["detail"].string_value() == "from-error",
        "error beats message",
    )


def case_validation_arrays_become_extension_members() raises:
    """``{"detail": [...]}`` keeps the array instead of summarising it."""
    var p = problem_from_body(
        422, '{"detail":["email is required","age must be > 0"]}'
    )
    var parsed = loads(p.to_json())
    check(
        parsed["errors"].is_array(), "the array survives as an extension member"
    )


def case_non_json_bodies_become_plain_detail() raises:
    """An HTML or plain-text error still becomes a useful problem."""
    var p = problem_from_body(404, "Not Found", "/x")
    var parsed = loads(p.to_json())
    check(
        parsed["detail"].string_value() == "Not Found",
        "plain text becomes detail",
    )
    check(
        parsed["title"].string_value() == "Not Found",
        "title still comes from status",
    )


def case_oversized_bodies_are_trimmed() raises:
    """A huge body must not be copied into the response verbatim."""
    var big = String("x")
    for _ in range(12):
        big = String(big) + String(big)
    var p = problem_from_body(500, big)
    var parsed = loads(p.to_json())
    check(
        parsed["detail"].string_value().byte_length() <= 210,
        "detail is trimmed",
    )


# ── Opt-in middleware ────────────────────────────────────────────


def _ok(req: NovaRequest) raises -> Response:
    return text("ok")


def _boom(req: NovaRequest) raises -> Response:
    raise Error("kaboom")


def _legacy_400(req: NovaRequest) raises -> Response:
    """A handler that still builds its error body by hand."""
    var body = List[UInt8]()
    for b in String('{"error":"bad input"}').as_bytes():
        body.append(b)
    var resp = Response(status=400, body=body^)
    resp.headers.set("Content-Type", "application/json")
    return resp^


def _retry_after(req: NovaRequest) raises -> Response:
    var body = List[UInt8]()
    for b in String("too fast").as_bytes():
        body.append(b)
    var resp = Response(status=429, body=body^)
    resp.headers.set("Content-Type", "text/plain")
    resp.headers.set("Retry-After", "30")
    return resp^


def _already_problem(req: NovaRequest) raises -> Response:
    return problem(409, "already exists", "/dup").to_response()


def _app_with_problems(include_instance: Bool = True) raises -> Nova:
    var app = Nova()
    app.get("/ok", _ok)
    app.get("/boom", _boom)
    app.get("/legacy", _legacy_400)
    app.get("/retry", _retry_after)
    app.get("/dup", _already_problem)
    app.get("/allowed", _method_not_allowed)
    var problems = ProblemDetailsMiddleware(include_instance)
    app.add_middleware(problems.install())
    var recovery = RecoveryMiddleware()
    app.add_middleware(recovery.install())
    return app^


def case_middleware_rewrites_the_404() raises:
    """An unmatched route comes back as a problem document."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/nope")
    check(resp.status == 404, "status is preserved")
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "content type is problem+json",
    )
    var parsed = loads(body_text(resp))
    check(parsed["title"].string_value() == "Not Found", "title is Not Found")
    check(parsed["instance"].string_value() == "/nope", "instance is the path")


def case_middleware_leaves_success_alone() raises:
    """Only errors are rewritten — 200 keeps its own content type."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/ok")
    check(resp.status == 200, "status is 200")
    check(body_text(resp) == "ok", "body is unchanged")
    check(
        String(resp.headers.get("Content-Type")).find("problem") < 0,
        "content type is not problem+json",
    )


def case_middleware_rewrites_a_recovery_500() raises:
    """Installed outside recovery, it catches the 500 recovery makes."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/boom")
    check(resp.status == 500, "status is 500")
    var parsed = loads(body_text(resp))
    check(
        parsed["title"].string_value() == "Internal Server Error",
        "title is Internal Server Error",
    )
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "content type is problem+json",
    )


def case_middleware_rewrites_hand_written_bodies() raises:
    """Handlers that never heard of RFC 9457 still get normalised."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/legacy")
    check(resp.status == 400, "status is preserved")
    var parsed = loads(body_text(resp))
    check(
        parsed["title"].string_value() == "Bad Request",
        "title comes from the status",
    )
    check(
        parsed["detail"].string_value() == "bad input",
        "the hand-written message survives",
    )


def case_middleware_is_idempotent() raises:
    """A response that is already a problem document is left alone."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/dup")
    check(resp.status == 409, "status is preserved")
    var parsed = loads(body_text(resp))
    check(
        parsed["detail"].string_value() == "already exists",
        "detail is untouched",
    )


def case_useful_headers_survive() raises:
    """``Retry-After`` carries meaning a problem document cannot.

    Dropping it would turn a polite 429 into one the client cannot act
    on.
    """
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/retry")
    check(resp.status == 429, "status is preserved")
    check(
        String(resp.headers.get("Retry-After")) == "30", "Retry-After survives"
    )
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "but the body is still a problem document",
    )


def case_instance_can_be_switched_off() raises:
    """Paths can carry ids and tokens; make that opt-out-able."""
    var app = _app_with_problems(False)
    var client = TestClient.from_app(app)
    var resp = client.get("/nope")
    check(
        body_text(resp).find("instance") < 0,
        "no instance member when include_instance is off",
    )
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "still a problem document",
    )


def _fail_validation(req: NovaRequest) raises -> Response:
    """A handler that validates its body the documented way -> 422."""
    var s = Schema()
    var name = Field.required()
    s.field("name", name)
    var result = s.validate(req.json())
    if not result.is_ok():
        return result.error_response()
    return text("ok")


def _json_body(raw: String) -> List[UInt8]:
    var body = List[UInt8]()
    for b in raw.as_bytes():
        body.append(b)
    return body^


def _app_with_validation() raises -> Nova:
    var app = Nova()
    app.get("/ok", _ok)
    app.post("/signup", _fail_validation)
    var problems = ProblemDetailsMiddleware()
    app.add_middleware(problems.install())
    var recovery = RecoveryMiddleware()
    app.add_middleware(recovery.install())
    return app^


def _app_with_rejection(problem_first: Bool) raises -> Nova:
    """CSRF is the middleware Nova ships that rejects a request with 403.

    Because the chain runs in registration order, whichever is added first
    sits outside the other — and only the outside one sees what rushes back
    in.
    """
    var app = Nova()
    app.post("/form", _ok)
    var problems = ProblemDetailsMiddleware()
    var csrf = CsrfMiddleware()
    if problem_first:
        app.add_middleware(problems.install())
        app.add_middleware(csrf.install())
    else:
        app.add_middleware(csrf.install())
        app.add_middleware(problems.install())
    return app^


def case_middleware_rewrites_the_422() raises:
    """Validation failures are the fourth class V2-01 names."""
    var app = _app_with_validation()
    var client = TestClient.from_app(app)
    var resp = client.post("/signup", _json_body(String("{}")))
    check(resp.status == 422, "status is preserved")
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "content type is problem+json",
    )
    var parsed = loads(body_text(resp))
    check(
        parsed["title"].string_value() == "Unprocessable Content",
        "title comes from the status",
    )
    check(
        parsed["errors"].is_array(),
        "the validation array survives as an extension member",
    )


def case_rejections_are_rewritten_when_problem_is_outside() raises:
    """Installed first, the rewriter sees what a rejecting middleware returns.
    """
    var app = _app_with_rejection(True)
    var client = TestClient.from_app(app)
    var resp = client.post("/form")
    check(resp.status == 403, "CSRF still rejects the request")
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "the rejection comes back as problem+json",
    )
    var parsed = loads(body_text(resp))
    check(
        parsed["detail"].string_value() == "CSRF token missing or invalid",
        "the middleware's own message is carried into detail",
    )


def _app_with_bypassing_mount() raises -> Nova:
    """Two mounts of the same directory, differing only by the chain opt-out.

    ``docs/`` is used as ``base_dir`` because it exists in a checkout and
    never contains the filename asked for below — the fixture asks for a
    miss on purpose, so no temp directory has to be created.
    """
    var app = Nova()
    app.mount_static("/static", StaticFiles("docs"))
    app.mount_static("/hot", StaticFiles("docs"), False)
    var problems = ProblemDetailsMiddleware()
    app.add_middleware(problems.install())
    return app^


def case_bypassing_mount_keeps_the_default_body() raises:
    """A mount that opts out of the chain no longer opts out of the shape.

    Same missing file through both mounts, so the contrast is live rather
    than documented. In 1.x the opted-out mount came back with an empty
    404 body and this was V2-01's strongest argument against solving the
    shape in the pipeline: the pipeline can be dodged, the source cannot.
    It is the source that answers now — the mount skips the *middleware*,
    which is all it ever asked to skip.
    """
    var app = _app_with_bypassing_mount()
    var client = TestClient.from_app(app)

    var through = client.get("/static/no-such-asset-here.txt")
    check(through.status == 404, "the file is still missing")
    check(
        String(through.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "a default mount travels back out through the chain",
    )

    var bypass = client.get("/hot/no-such-asset-here.txt")
    check(bypass.status == 404, "the opted-out mount answers identically")
    check(
        String(bypass.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "and with the same default body — the opt-out skips middleware",
    )


def case_a_handlers_own_body_is_left_alone() raises:
    """What is unchanged without the middleware: the handler's own body.

    The framework moved to problem documents for errors *it* produces
    (V2-01, a major release). What it still does not do is reach into a
    response a handler built by hand and re-type it. This is the case
    that would fail if someone made rewriting the default.
    """
    var app = Nova()
    app.get("/ok", _ok)
    app.get("/legacy", _legacy_400)
    var client = TestClient.from_app(app)
    var resp = client.get("/legacy")
    check(resp.status == 400, "status is unchanged")
    check(
        String(resp.headers.get("Content-Type")).find("problem") < 0,
        "an unadopted app keeps its own content type",
    )
    check(body_text(resp) == '{"error":"bad input"}', "and its own body")


def _raise_400(req: NovaRequest) raises -> Response:
    var err = http_exception(400, "bad\rinput\twith control")
    raise err


def case_control_characters_stay_valid_json() raises:
    """A detail with a control byte used to produce non-JSON.

    The built-in formatter escaped only ``"``, backslash, newline and
    ``\t``; a carriage return went out raw, and raw control bytes
    below 0x20 are not legal inside a JSON string.
    """
    var app = Nova()
    app.get("/bad", _raise_400)
    var client = TestClient.from_app(app)
    var resp = client.get("/bad")
    check(resp.status == 400, "status is 400")
    var parsed = loads(body_text(resp))
    check(
        parsed["detail"].string_value() == "bad\rinput\twith control",
        "the detail survives a real parser",
    )


# ── The producing side is the default (V2-01) ────────────────────


def _bare_app() raises -> Nova:
    """An application with no middleware installed at all."""
    var app = Nova()
    app.get("/ok", _ok)
    app.get("/boom", _boom)
    app.get("/legacy", _legacy_400)
    app.post("/signup", _fail_validation)
    return app^


def case_a_bare_app_answers_every_error_as_a_problem() raises:
    """No middleware installed — and still exactly one shape.

    This is the V2-01 completion criterion. Every class it names is
    here: a route miss (404), an exception out of a handler (500), a body
    that fails validation (422). None of them travels through a
    rewriter, so none of them can depend on where one was installed.
    """
    var app = _bare_app()
    var client = TestClient.from_app(app)

    var miss = client.get("/nope")
    check(miss.status == 404, "a route miss is still a 404")
    check(
        String(miss.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "404 is a problem document without any middleware",
    )
    var miss_doc = loads(body_text(miss))
    check(miss_doc["title"].string_value() == "Not Found", "404 title")
    check(
        miss_doc["instance"].string_value() == "/nope", "instance is the path"
    )

    var crash = client.get("/boom")
    check(crash.status == 500, "an uncaught exception is still a 500")
    check(
        String(crash.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "500 is a problem document too",
    )
    check(
        loads(body_text(crash))["title"].string_value()
        == "Internal Server Error",
        "500 title",
    )

    var invalid = client.post("/signup", _json_body(String("{}")))
    check(invalid.status == 422, "a failed validation is still a 422")
    var invalid_doc = loads(body_text(invalid))
    check(
        invalid_doc["title"].string_value() == "Unprocessable Content",
        "422 title",
    )
    check(invalid_doc["errors"].is_array(), "field errors stay an array")


def case_a_rejecting_middleware_owns_its_own_shape() raises:
    """Install order no longer decides the shape of a rejection.

    In 1.x it did: a rewriter sitting *inside* the rejecting middleware
    never saw its 403, so the body stayed ``{"error": ...}``.  CSRF
    produces the document itself now, which is why the two orderings
    below come out byte-identical.
    """
    var inner_app = _app_with_rejection(False)
    var inner_client = TestClient.from_app(inner_app)
    var inner = inner_client.post("/form")
    var outer_app = _app_with_rejection(True)
    var outer_client = TestClient.from_app(outer_app)
    var outer = outer_client.post("/form")

    check(inner.status == 403, "CSRF rejects either way")
    check(
        String(inner.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "the rejection is a problem document even with nothing outside it",
    )
    check(
        loads(body_text(inner))["detail"].string_value()
        == "CSRF token missing or invalid",
        "and it carries the middleware's own message",
    )
    check(outer.status == 403, "and still rejects when a rewriter sits outside")
    check(
        body_text(outer) == body_text(inner),
        "both orderings produce the same body — order is not part of the shape",
    )


# ── The way back out ─────────────────────────────────────────────


def case_legacy_middleware_restores_the_1x_body() raises:
    """Install it and framework errors stop being problem documents.

    Honest scope: 1.x never had *one* shape, so what comes back is the
    one the built-in exception handler used — ``{"status": N, "detail":
    "..."}`` — except validation, whose old body *was* the array.  A
    handler's own body is not ours either way.

    The 404 below is the interesting one to pin: it is filled in *after*
    the outermost middleware has returned, which is why
    :meth:`nova.app.Nova.use_legacy_error_bodies` has to reach past the
    chain it installs and flag the handler too.
    """
    var app = _bare_app()
    app.use_legacy_error_bodies()
    var client = TestClient.from_app(app)

    var miss = client.get("/nope")
    check(miss.status == 404, "the status is untouched")
    check(
        String(miss.headers.get("Content-Type")).find("problem") < 0,
        "it is no longer served as problem+json",
    )
    var miss_doc = loads(body_text(miss))
    check(
        miss_doc["status"].int_value() == 404, "the 1.x status member is back"
    )
    check(
        miss_doc["detail"].string_value().find("No route matches") == 0,
        "detail carries what the problem document said",
    )
    check(body_text(miss).find("instance") < 0, "and no path is echoed back")

    var invalid = client.post("/signup", _json_body(String("{}")))
    check(
        loads(body_text(invalid))["detail"].is_array(),
        "validation goes back to being the bare array",
    )

    var written = client.get("/legacy")
    check(
        body_text(written) == '{"error":"bad input"}',
        "a body the handler wrote by hand was never ours to touch",
    )


def _empty_400(req: NovaRequest) raises -> Response:
    """A 400 with no body and no Content-Type at all."""
    return Response(status=400)


def case_legacy_renders_the_exact_400_boundary() raises:
    """The legacy renderer's status bound is ``< 400`` — 400 itself
    MUST be rendered.

    Every legacy witness goes through a 404 (or a hand-written body),
    so the ``resp.status < 400`` guard was only ever walked on its
    "skip" side. At exactly 400 with an empty body and no
    Content-Type, all four guards must pass through to the renderer;
    a ``<=`` there silently returns the empty response and the 1.x
    client gets no body at all.
    """
    var app = Nova()
    app.get("/ok", _ok)
    app.get("/empty400", _empty_400)
    app.use_legacy_error_bodies()
    var client = TestClient.from_app(app)

    var resp = client.get("/empty400")
    check(resp.status == 400, "the status is untouched")
    var doc = loads(body_text(resp))
    check(doc["status"].int_value() == 400, "the 1.x status member is present")
    check(
        doc["detail"].string_value().find("No route matches") >= 0,
        "the detail is rendered at exactly 400",
    )


def case_strip_instance_removes_the_member_cleanly() raises:
    """``strip_instance`` deletes the member and the comma that goes
    with it — whichever side the comma is on, no ``{,}`` survives."""
    var mid = (
        '{"status":404,"title":"Not'
        ' Found","instance":"/users/9","detail":"gone"}'
    )
    var stripped = strip_instance(mid)
    check(stripped.find("instance") < 0, "the member is gone")
    check(stripped.find(",") >= 0, "the other members stay")
    check(stripped.find(",,") < 0, "no doubled comma")
    check(
        stripped.find("{,") < 0 and stripped.find(",}") < 0,
        "no comma hugging a brace",
    )

    var tail = '{"status":404,"title":"Not Found","instance":"/users/9"}'
    check(
        strip_instance(tail) == '{"status":404,"title":"Not Found"}',
        "an instance at the end takes its leading comma",
    )
    var head = '{"instance":"/users/9","status":404}'
    check(
        strip_instance(head) == '{"status":404}',
        "an instance at the front takes its trailing comma",
    )
    var none = '{"status":404,"title":"Not Found"}'
    check(
        strip_instance(none) == none,
        "a document without instance is returned as-is",
    )

    # the degenerate doc: the document IS the member — the needle sits
    # at byte 0, so an at <= 0 bound check would call it absent
    check(
        strip_instance('"instance":"/u"') == "",
        "a bare instance member strips to an empty document",
    )

    # the bare body case: _json_value_of finds the key needle at byte 0,
    # so an at <= 0 bound check would treat it as absent
    var bare = problem_from_body(404, '"error":"boom"')
    check(
        bare.to_json().find('"detail":"boom"') >= 0,
        "a bare quoted body still yields its detail",
    )


def case_legacy_body_is_the_exact_reverse() raises:
    """``legacy_body`` renders back into the 1.x shape, copying JSON
    values verbatim — arrays stay arrays, quotes stay single."""
    var plain = legacy_body(
        404,
        '{"status":404,"title":"Not Found","detail":"no such user"}',
    )
    check(
        plain == '{"status":404,"detail":"no such user"}',
        "detail is copied as JSON",
    )

    var quoted = legacy_body(404, '{"detail":"no \\"such\\" user"}')
    check(
        quoted == '{"status":404,"detail":"no \\"such\\" user"}',
        "quotes stay single",
    )

    var arr = legacy_body(422, '{"detail":[],"errors":["a","b"]}')
    check(arr == '{"detail":["a","b"]}', "errors become the 1.x detail array")

    var empty = legacy_body(
        500, '{"status":500,"title":"Internal Server Error"}'
    )
    check(empty == '{"status":500}', "no detail means a status-only body")


def case_truncate_cuts_exact_and_marks() raises:
    """The byte budget is exact, cuts are marked with the ellipsis, and
    a string within budget is returned untouched."""
    check(_truncate("abcdef", 10) == "abcdef", "within budget: unchanged")
    check(_truncate("abcdef", 3) == "abc…", "cut to three bytes plus the mark")
    var cut = _truncate("abcdef", 3)
    check(cut.byte_length() == 3 + 3, "the ellipsis costs three bytes")
    check(_truncate("", 5) == "", "an empty string never gains a mark")
    var at_limit = _truncate("abcdef", 6)
    check(at_limit == "abcdef", "exactly at budget: unchanged, no mark")

    # Regression: a cut landing inside a multi-byte character must back
    # off to the codepoint start — slicing mid-codepoint is an assertion
    # failure, reachable through problem_from_body on real bodies.
    var multi = _truncate("\u4e16\u754c\u4e16\u754c", 4)
    check(
        multi.byte_length() == 3 + 3,
        "the cut keeps one whole char plus the mark",
    )
    check(multi.find("\u4e16") == 0, "the surviving char is intact")
    var body = "<html>"
    for _ in range(50):
        body += "\u4e16\u754c"
    var p2 = problem_from_body(404, body)
    check(p2.status == 404, "the plain body still becomes a 404 problem")
    check(
        p2.detail.byte_length() <= 201,
        "cut point stays inside the budget (the mark costs 3)",
    )


def case_instance_stripped_from_foreign_problem_documents() raises:
    """The include_instance=False branch also reaches into documents the app
    already produced as problems — the member comes back out."""
    var app = _app_with_problems(False)
    var client = TestClient.from_app(app)
    var resp = client.get("/dup")
    var body = body_text(resp)
    check(resp.status == 409, "status is preserved")
    check(body.find("instance") < 0, "the instance member is stripped: " + body)
    check(
        body.find("already exists") >= 0,
        "the rest of the document is untouched: " + body,
    )


def case_other_carried_headers_survive() raises:
    """Retry-After is the documented example; Allow and Vary ride the
    same list and must survive the rewrite too."""
    var app = _app_with_problems()
    var client = TestClient.from_app(app)
    var resp = client.get("/allowed")
    check(resp.status == 405, "the status is preserved")
    check(
        String(resp.headers.get("Allow")) == "GET, POST",
        "Allow survives: " + String(resp.headers.get("Allow")),
    )
    check(
        String(resp.headers.get("Vary")) == "Accept-Encoding",
        "Vary survives: " + String(resp.headers.get("Vary")),
    )
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "and the body is a problem document",
    )


def _method_not_allowed(req: NovaRequest) raises -> Response:
    var body = _json_body("method not supported here")
    var resp = Response(status=405, body=body^)
    resp.headers.set("Content-Type", "text/plain")
    resp.headers.set("Allow", "GET, POST")
    resp.headers.set("Vary", "Accept-Encoding")
    return resp^


def _passthrough(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    return pipeline.next(req^)


def case_miss_terminal_405_detail() raises:
    """With a plain onion, the 405 miss flows through the terminal fill."""
    var app = Nova()
    app.add_middleware(MiddlewareHandler(_passthrough))
    app.get("/allowed", _method_not_allowed)
    var client = TestClient.from_app(app)
    var resp = client.post("/allowed")
    check(resp.status == 405, "wrong verb is a 405")
    var body = body_text(resp)
    check(
        body.find("allowed: GET") != -1,
        "the detail names the allowed method: " + body,
    )
    check(
        String(resp.headers.get("Content-Type")) == PROBLEM_CONTENT_TYPE,
        "the terminal fill stamps the problem content type",
    )


def main() raises:
    """Run every problem-details case."""
    case_miss_terminal_405_detail()
    print("[nova.http] problem details (RFC 9457)")
    case_strip_instance_removes_the_member_cleanly()
    case_legacy_body_is_the_exact_reverse()
    case_legacy_renders_the_exact_400_boundary()
    case_truncate_cuts_exact_and_marks()
    case_legacy_key_precedence_is_detail_first()
    case_document_parses_and_carries_every_member()
    case_optional_members_are_omitted_when_empty()
    case_response_carries_the_media_type()
    case_titles_come_from_the_status()
    case_extension_members_stay_typed()
    case_legacy_shapes_are_recognised()
    case_existing_escapes_are_not_escaped_again()
    case_validation_arrays_become_extension_members()
    case_non_json_bodies_become_plain_detail()
    case_oversized_bodies_are_trimmed()
    case_middleware_rewrites_the_404()
    case_middleware_leaves_success_alone()
    case_middleware_rewrites_a_recovery_500()
    case_middleware_rewrites_hand_written_bodies()
    case_middleware_is_idempotent()
    case_useful_headers_survive()
    case_instance_can_be_switched_off()
    case_instance_stripped_from_foreign_problem_documents()
    case_other_carried_headers_survive()
    case_middleware_rewrites_the_422()
    case_rejections_are_rewritten_when_problem_is_outside()
    case_bypassing_mount_keeps_the_default_body()
    case_a_handlers_own_body_is_left_alone()
    case_control_characters_stay_valid_json()
    case_a_bare_app_answers_every_error_as_a_problem()
    case_a_rejecting_middleware_owns_its_own_shape()
    case_legacy_middleware_restores_the_1x_body()
    print("PASS: problem details")
