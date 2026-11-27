"""Tests for reverse routing — ``url_for``.

The point of a named route is that the path lives in one place. The
point of *these* tests is that the URL you get back is one the router
actually recognises, and that a value can never widen it: a user id of
``../admin`` has to stay inside its own segment.

Validates:
- Named routes, with and without path parameters
- The built URL is one the router matches (round trip)
- Percent-encoding per component, including the traversal case
- Left-over values become a sorted query string
- Group routes keep their name through ``include_router``
- Missing value / unknown name / duplicate name all raise, and name
  what is wrong
"""

from std.collections import Dict

from nova import Nova
from nova.http.responses import (
    allow_header,
    method_not_allowed,
    text,
)
from nova.core.request import NovaRequest
from nova.http import Response
from nova.routing.url_for import build_path
from nova.testing.check import check
from nova.testing.client import TestClient, body_text


# ── Helpers ────────────────────────────────────────────────────────


def _p(name: String, value: String) -> Dict[String, String]:
    """A one-entry parameter map."""
    var d = Dict[String, String]()
    d[name] = value
    return d^


def _add(var d: Dict[String, String], name: String, value: String) -> Dict[String, String]:
    """Add one entry to a parameter map and hand it back."""
    d[name] = value
    return d^


def _show_user(req: NovaRequest) raises -> Response:
    return text("user " + req.param("id"))


def _show_post(req: NovaRequest) raises -> Response:
    return text("post")


def _about(req: NovaRequest) raises -> Response:
    return text("about")


def _assert_url(desc: String, got: String, expected: String) raises:
    check(
        got == expected,
        desc + " expected '" + expected + "' got '" + got + "'",
    )
    print("PASS: " + desc)


def _app() raises -> Nova:
    """An app with two named routes."""
    var app = Nova()
    app.get("/about", _about, name="about")
    app.get("/users/{id}", _show_user, name="user")
    app.get("/users/{id}/posts/{slug}", _show_post, name="post")
    return app^


# ── Building ───────────────────────────────────────────────────────


def _test_no_params() raises:
    """A route with no parameters builds its own path."""
    var app = _app()
    _assert_url("url_for: a route with no parameters", app.url_for("about"), "/about")


def _test_one_param() raises:
    """One placeholder, one value."""
    var app = _app()
    _assert_url(
        "url_for: one parameter",
        app.url_for("user", _p("id", "42")),
        "/users/42",
    )


def _test_two_params() raises:
    """Two placeholders, filled in template order."""
    var app = _app()
    var p = _p("id", "42")
    var both = _add(p^, "slug", "hello")
    _assert_url(
        "url_for: two parameters",
        app.url_for("post", both),
        "/users/42/posts/hello",
    )


def _test_built_url_is_one_the_router_matches() raises:
    """The whole point: what we build must be what the router accepts.

    A reverse router that disagrees with the forward router by one
    slash still produces plausible-looking URLs — they just 404.
    """
    var app = _app()
    # Built before the client takes the router out of the app: ``from_app``
    # consumes it, so a url_for afterwards would have nothing to look in.
    var user_url = app.url_for("user", _p("id", "42"))
    var post_url = app.url_for("post", _add(_p("id", "7"), "slug", "hi"))
    var client = TestClient.from_app(app)
    var resp = client.get(user_url)
    check(resp.status == 200, "round trip: status, got " + String(resp.status))
    _assert_url(
        "round trip: the handler saw the id",
        body_text(resp),
        "user 42",
    )
    var nested = client.get(post_url)
    check(
        nested.status == 200,
        "round trip: nested status, got " + String(nested.status),
    )


def _test_value_cannot_widen_the_path() raises:
    """A value is escaped, so it cannot leave its own segment.

    ``../admin`` as an id is the case that matters: unescaped, the
    built URL would be ``/users/../admin`` — a path that resolves to
    somewhere else entirely.
    """
    var app = _app()
    _assert_url(
        "url_for: '/' in a value stays inside the segment",
        app.url_for("user", _p("id", "../admin")),
        "/users/..%2Fadmin",
    )
    _assert_url(
        "url_for: '?', '#' and '%' cannot start a query or a fragment",
        app.url_for("user", _p("id", "a?b#c%20d")),
        "/users/a%3Fb%23c%2520d",
    )
    _assert_url(
        "url_for: a space is encoded, not left to the client",
        app.url_for("user", _p("id", "a b")),
        "/users/a%20b",
    )
    _assert_url(
        "url_for: unreserved characters are left alone",
        app.url_for("user", _p("id", "a-b.c_d~e9")),
        "/users/a-b.c_d~e9",
    )


def _test_leftovers_become_a_sorted_query() raises:
    """Values that are not path parameters become the query string.

    Sorted, so the same call always yields the same URL — these strings
    end up in caches and `ETag`-shaped places where two spellings of one
    URL are two entries.
    """
    var app = _app()
    var p = _p("id", "42")
    var with_tab = _add(p^, "tab", "posts")
    _assert_url(
        "url_for: one leftover value",
        app.url_for("user", with_tab),
        "/users/42?tab=posts",
    )
    var two = _p("id", "42")
    var q = _add(two^, "b", "2")
    var q2 = _add(q^, "a", "1")
    _assert_url(
        "url_for: two leftovers, sorted by key",
        app.url_for("user", q2),
        "/users/42?a=1&b=2",
    )


def _test_group_keeps_its_name() raises:
    """A name registered on a group survives ``include_router``.

    The prefix belongs to the group, so the URL it builds must carry it
    — otherwise every link into a grouped route is missing its prefix.
    """
    var app = Nova()
    var api = app.group("/api")
    api.get("/users/{id}", _show_user, name="api_user")
    app.include_router(api)
    _assert_url(
        "url_for: a grouped route keeps its prefix",
        app.url_for("api_user", _p("id", "7")),
        "/api/users/7",
    )


def _echo_method(req: NovaRequest) raises -> Response:
    """Answer with the method that reached the handler."""
    return text(req.method)


def _test_group_verbs_reach_the_router() raises:
    """Every group helper registers its own verb and nothing else.

    The method string on each ``RouteRecord`` is the whole contract of
    ``group.put``/``patch``/``options``/``delete``/``any``: a typo makes
    the route silently answer a different verb, with no error anywhere.
    """
    var app = Nova()
    var api = app.group("/api")
    api.get("/g", _echo_method)
    api.post("/g", _echo_method)
    api.put("/g", _echo_method)
    api.delete("/g", _echo_method)
    api.patch("/g", _echo_method)
    api.options("/g", _echo_method)
    api.any("/catch", _echo_method)
    api.get("/onlyget", _echo_method)
    app.include_router(api)
    var client = TestClient.from_app(app)

    check(
        body_text(client.get("/api/g")) == "GET",
        "group.get answers GET: " + body_text(client.get("/api/g")),
    )
    check(
        body_text(client.post("/api/g")) == "POST",
        "group.post answers POST",
    )
    check(
        body_text(client.put("/api/g")) == "PUT",
        "group.put answers PUT",
    )
    check(
        body_text(client.delete("/api/g")) == "DELETE",
        "group.delete answers DELETE",
    )
    check(
        body_text(client.patch("/api/g")) == "PATCH",
        "group.patch answers PATCH",
    )
    check(
        body_text(client.options("/api/g")) == "OPTIONS",
        "group.options answers OPTIONS",
    )

    # The path exists, the method does not: a 405 that says which one
    # would have been right.
    var wrong = client.post("/api/onlyget")
    check(
        Int(wrong.status) == 405,
        "a verb the group never registered is a 405, got "
        + String(wrong.status),
    )
    check(
        String(wrong.headers.get("Allow")).find("GET") >= 0,
        "the 405 names GET: " + String(wrong.headers.get("Allow")),
    )

    # any() is every method, GET included: it is not a GET-only alias.
    check(
        body_text(client.get("/api/catch")) == "GET",
        "group.any serves GET",
    )
    check(
        body_text(client.delete("/api/catch")) == "DELETE",
        "group.any serves DELETE too",
    )


# ── Refusals ───────────────────────────────────────────────────────


def _test_missing_value_raises() raises:
    """A half-built URL is an error, not ``/users//posts``."""
    var app = _app()
    var raised = False
    try:
        _ = app.url_for("post", _p("id", "42"))
    except e:
        raised = True
        var msg = String(e)
        check(
            msg.find("slug") >= 0,
            "missing value: the error names the parameter, got " + msg,
        )
    check(raised, "missing value: url_for must raise, not build a hole")
    print("PASS: url_for: a missing value is an error")


def _test_unknown_name_raises() raises:
    """A typo in the name is not silently an empty path."""
    var app = _app()
    var raised = False
    try:
        _ = app.url_for("usr")
    except e:
        raised = True
        var msg = String(e)
        check(
            msg.find("usr") >= 0,
            "unknown name: the error names the route, got " + msg,
        )
    check(raised, "unknown name: url_for must raise")
    print("PASS: url_for: an unknown name is an error")


def _test_duplicate_name_raises() raises:
    """Registering one name twice is refused, not overwritten.

    Silently overwriting would leave the first route unreachable by
    name, with nothing anywhere pointing that out.
    """
    var app = Nova()
    app.get("/a", _about, name="dup")
    var raised = False
    try:
        app.get("/b", _about, name="dup")
    except e:
        raised = True
        var msg = String(e)
        check(
            msg.find("/a") >= 0,
            "duplicate name: the error names the route that owns it, got "
            + msg,
        )
    check(raised, "duplicate name: registration must raise")
    print("PASS: url_for: a duplicate name is an error")


# ── Main ───────────────────────────────────────────────────────────


def _test_405_semantics() raises:
    """allow_header joins, method_not_allowed carries the mandatory Allow.

    Both helpers had zero test references: they are the routing 405
    path (RFC 9110 §15.5.6), and Mojo does not check zero-reference
    method bodies.
    """
    var methods = List[String]()
    methods.append("GET")
    methods.append("POST")
    check(
        allow_header(methods) == "GET, POST",
        "allow_header should join with comma-space",
    )
    var single = List[String]()
    single.append("GET")
    check(
        allow_header(single) == "GET",
        "single-method Allow should not gain a separator",
    )

    var resp = method_not_allowed("GET, POST", "use the API instead")
    check(
        Int(resp.status) == 405,
        "method_not_allowed must answer 405, got " + String(resp.status),
    )
    check(
        resp.headers.get("Allow") == "GET, POST",
        "405 must carry Allow, got: " + resp.headers.get("Allow"),
    )
    var body = body_text(resp)
    check(
        body.find("Method Not Allowed: use the API instead") == 0,
        "detail should follow the reason line: " + body,
    )

    var bare = method_not_allowed("GET")
    check(
        body_text(bare) == "Method Not Allowed",
        "no detail means a bare reason line, got: " + body_text(bare),
    )
def _test_encoding_and_template_edges() raises:
    """Non-ASCII escapes byte by byte (UTF-8), an unclosed ``{`` is a
    named error, and a URL whose every parameter went into the path
    has no query at all."""
    var app = _app()
    _assert_url(
        "url_for: non-ASCII escapes per UTF-8 byte",
        app.url_for("user", _p("id", "\u4e16\u754c")),
        "/users/%E4%B8%96%E7%95%8C",
    )
    _assert_url(
        "url_for: an empty value yields an empty segment",
        app.url_for("user", _p("id", "")),
        "/users/",
    )

    # A template the author cannot have meant is a named error, not a
    # silent render.
    var params = Dict[String, String]()
    var used = List[String]()
    var caught = ""
    try:
        _ = build_path("/users/{id", params, used)
    except e:
        caught = String(e)
    check(
        caught.find("unclosed") >= 0,
        "an unclosed '{' names itself: got '" + caught + "'",
    )

    # Every parameter consumed by the path → no "?" at all.
    var all_used = Dict[String, String]()
    all_used["id"] = "7"
    var url = app.url_for("user", all_used)
    check(
        url.find("?") < 0,
        "no leftovers means no query string: got '" + url + "'",
    )


def _test_unknown_name() raises:
    """An unknown route name raises with the url_for prefix."""
    var app = _app()
    var caught = False
    var msg = ""
    try:
        _ = app.url_for("no_such_route")
    except e:
        caught = True
        msg = String(e)
    check(caught, "an unknown route name raises")
    check(
        msg.startswith("url_for: no route named '"),
        "the error names the route lookup: " + msg,
    )

    # the two-parameter overload carries the same named-route error
    var caught2 = False
    var msg2 = ""
    try:
        _ = app.url_for("no_such_route", _p("id", "1"))
    except e:
        caught2 = True
        msg2 = String(e)
    check(caught2, "an unknown route name with params raises")
    check(
        msg2.startswith("url_for: no route named '"),
        "the parameterized error names the route lookup: " + msg2,
    )


def main() raises:
    _test_unknown_name()
    _test_no_params()
    _test_one_param()
    _test_two_params()
    _test_built_url_is_one_the_router_matches()
    _test_value_cannot_widen_the_path()
    _test_leftovers_become_a_sorted_query()
    _test_group_keeps_its_name()
    _test_group_verbs_reach_the_router()
    _test_missing_value_raises()
    _test_unknown_name_raises()
    _test_duplicate_name_raises()
    _test_405_semantics()
    _test_encoding_and_template_edges()
    print("=== All url_for Tests PASSED ===")
