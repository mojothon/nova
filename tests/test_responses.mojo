"""``http/responses`` — the response builders, previously compile-only
(``json_response`` auto-serialization has its own suite).

The builders are contracts with the wire: every JSON answer carries
``X-Content-Type-Options: nosniff`` (the anti-MIME-sniffing default),
405 always carries the mandatory ``Allow``, and ``Accept`` negotiation
resolves ties by first-listed, with ``q=0`` meaning "never".
"""

from nova.http.responses import (
    allow_header,
    html,
    json,
    json_response_list,
    method_not_allowed,
    negotiate,
    negotiate_response,
    redirect,
    text,
)
from nova.testing.check import check
from nova.testing.client import body_text


def case_builders_set_their_content_types() raises:
    var r = json("{}")
    check(r.status == 200, "json defaults to 200")
    check(
        r.headers.get("Content-Type") == "application/json; charset=utf-8",
        "json content type",
    )
    check(
        r.headers.get("X-Content-Type-Options") == "nosniff",
        "json carries nosniff",
    )

    var h = html("<p>hi</p>")
    check(
        h.headers.get("Content-Type") == "text/html; charset=utf-8",
        "html content type",
    )
    var t = text("plain")
    check(
        t.headers.get("Content-Type") == "text/plain; charset=utf-8",
        "text content type",
    )

    var r4 = json("[]", status=201)
    check(r4.status == 201, "the status argument reaches the response")
    check(
        r4.headers.get("X-Content-Type-Options") == "nosniff",
        "custom statuses keep nosniff too",
    )
    check(body_text(r4) == "[]", "the body survives the builder")


def case_redirect_sets_location() raises:
    var r = redirect("/next")
    check(r.status == 302, "the default redirect is 302 Found")
    check(r.headers.get("Location") == "/next", "the target is in Location")
    var r301 = redirect("/gone", status=301)
    check(r301.status == 301, "a permanent redirect can ask for 301")
    check(r301.headers.get("Location") == "/gone", "301 keeps the Location too")


def case_allow_and_405() raises:
    var one = List[String]()
    one.append("GET")
    check(allow_header(one) == "GET", "a single method has no separator")
    one.append("POST")
    one.append("DELETE")
    check(
        allow_header(one) == "GET, POST, DELETE",
        "methods join with comma-space",
    )
    var none = List[String]()
    check(allow_header(none) == "", "an empty method list joins to nothing")

    var r = method_not_allowed("GET, POST")
    check(r.status == 405, "the response is 405")
    check(r.headers.get("Allow") == "GET, POST", "405 always carries Allow")
    check(
        body_text(r) == "Method Not Allowed",
        "the default body names the problem",
    )
    var rd = method_not_allowed("GET, POST", detail="only reads here")
    check(
        body_text(rd) == "Method Not Allowed: only reads here",
        "the detail is appended after the colon",
    )
    check(
        rd.headers.get("Content-Length") == String(body_text(rd).byte_length()),
        "content-length matches the body",
    )


def case_negotiate_prefers_ties_and_zero() raises:
    check(
        negotiate("") == "application/json", "an empty Accept defaults to json"
    )
    check(negotiate("*/*") == "application/json", "any-type defaults to json")

    check(
        negotiate("text/html, application/json;q=0.9") == "text/html",
        "implicit q=1 beats q=0.9",
    )
    check(
        negotiate("application/json;q=0.9, text/html;q=1.0") == "text/html",
        "explicit q=1 wins over 0.9",
    )
    check(
        negotiate("text/plain, application/json") == "text/plain",
        "a tie goes to whichever builtin was listed first",
    )
    check(
        negotiate("application/json, text/plain") == "application/json",
        "the tie is symmetric",
    )
    check(
        negotiate("application/json;q=0, text/html") == "text/html",
        "q=0 means never, even listed first",
    )
    check(
        negotiate("text/plain;q=0, application/json;q=0") == "application/json",
        "everything refused falls back to json, not to the first-listed type",
    )
    check(
        negotiate("image/png; q=1.0, video/mp4") == "application/json",
        "nothing servable falls back to json",
    )
    check(
        negotiate("text/*") == "text/plain", "the text wildcard maps to plain"
    )


def case_negotiate_response_wraps_the_right_body() raises:
    var rh = negotiate_response(
        "text/html",
        json_data='{"a":1}',
        html_data="<h1>a</h1>",
        text_data="a",
    )
    check(
        rh.headers.get("Content-Type") == "text/html; charset=utf-8",
        "html wins with the html body",
    )
    check(body_text(rh) == "<h1>a</h1>", "the html body is used")

    var rp = negotiate_response(
        "text/plain", json_data='{"a":1}', text_data="plain body"
    )
    check(
        rp.headers.get("Content-Type") == "text/plain; charset=utf-8",
        "plain wins with the text body",
    )
    check(body_text(rp) == "plain body", "the text body is used")

    var rj = negotiate_response(
        "*/*", json_data='{"a":1}', html_data="<h1>a</h1>"
    )
    check(
        rj.headers.get("Content-Type") == "application/json; charset=utf-8",
        "the default is json",
    )
    check(body_text(rj) == '{"a":1}', "the json body is used")

    var rf = negotiate_response("text/html", json_data='{"a":1}')
    check(
        rf.headers.get("Content-Type") == "application/json; charset=utf-8",
        "a missing html body falls back to json",
    )


struct _Item(Movable):
    """Minimal serializable element for the array-builder probe."""

    var sku: String

    def __init__(out self, sku: String):
        self.sku = sku


def case_array_builder_comma_placement() raises:
    """Json_response_list puts commas BETWEEN elements only.

    The i > 0 guard prepends a separator before every element but
    the first; flipping it to >= 0 renders "[,..." — invalid JSON
    that no substring assert above can see.
    """
    var items = List[_Item]()
    items.append(_Item("alpha"))
    items.append(_Item("beta"))
    var resp = json_response_list(items)
    var raw = body_text(resp)
    check(
        raw.startswith("[{"),
        "no leading comma before the first element: " + raw,
    )
    check(
        raw.find("},{") > 0,
        "elements are joined with a single comma: " + raw,
    )


def main() raises:
    case_builders_set_their_content_types()
    case_redirect_sets_location()
    case_allow_and_405()
    case_negotiate_prefers_ties_and_zero()
    case_negotiate_response_wraps_the_right_body()
    case_array_builder_comma_placement()
    print("all response-builder cases passed")
