"""Tests for Nova i18n (nova.i18n).

Covers Accept-Language parsing / locale negotiation, catalog lookup with
default fallback, ``{name}`` interpolation, mount-time validation, and the
full request flow via TestClient (query param, cookie pin, Accept-Language,
default locale) including the Jinja2-style context injection.
"""
from std.collections import List
from std.python import Python, PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import HeaderMap, Response
from nova.http.responses import text
from nova.i18n import (
    mount_i18n,
    locale,
    t,
    translate,
    i18n_context,
)
from nova.i18n.middleware import _supported_locale
from nova.i18n.core import (
    _q_milli,
    _trim,
    _q_milli,
    parse_accept_language,
    resolve_locale,
    format_message,
)
from nova.testing.client import TestClient, body_text


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("ASSERT FAILED: " + msg)


# ── handlers ───────────────────────────────────────────────────────────────


def _hello_h(req: NovaRequest) raises -> Response:
    return text(t(req, "greeting", params=Python.evaluate(
        "lambda: {'name': 'World'}")()))


def _loc_h(req: NovaRequest) raises -> Response:
    return text(locale(req))


def _ctx_h(req: NovaRequest) raises -> Response:
    var ctx = i18n_context(req)
    var t_fn = ctx["t"]
    var msg = String(Python.evaluate("lambda f: f('greeting', name='World')")(
        t_fn
    ))
    return text(msg)


# ── fixture builders ───────────────────────────────────────────────────────


def _make_catalog() raises -> PythonObject:
    var cat = Python.dict()
    cat["en"] = Python.evaluate(
        "lambda: {'greeting': 'Hello, {name}!', 'only_en': 'only EN'}"
    )()
    cat["zh"] = Python.evaluate(
        "lambda: {'greeting': '你好, {name}!', 'only_zh': '只有中文'}"
    )()
    return cat


def _locales() raises -> List[String]:
    var ls = List[String]()
    ls.append("en")
    ls.append("zh")
    return ls^


def _i18n_app() raises -> TestClient:
    var app = Nova()
    var cat = _make_catalog()
    var locales = _locales()
    _ = mount_i18n(
        app,
        locales,
        "en",
        cat,
        cookie_name="lang",
        query_param="lang",
    )
    app.get("/hello", _hello_h)
    app.get("/loc", _loc_h)
    app.get("/ctx", _ctx_h)
    return TestClient.from_app(app)


def _al(value: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Accept-Language", value)
    return h^


def _cookie(value: String) raises -> HeaderMap:
    var h = HeaderMap()
    h.set("Cookie", "lang=" + value)
    return h^


# ── core unit tests ────────────────────────────────────────────────────────


def _test_parse_accept_language() raises:
    var tags = parse_accept_language("zh-CN,zh;q=0.9,en;q=0.8")
    _assert(len(tags) == 3, "parse: 3 segments")
    _assert(tags[0] == "zh-CN", "parse: highest q first")
    _assert(tags[1] == "zh", "parse: q=0.9 second")
    _assert(tags[2] == "en", "parse: q=0.8 last")

    var single = parse_accept_language("en")
    _assert(len(single) == 1 and single[0] == "en", "parse: single tag")

    var none = parse_accept_language("")
    _assert(len(none) == 0, "parse: empty header")

    var star = parse_accept_language("fr;q=0.1, *;q=0.5")
    _assert(len(star) == 2 and star[0] == "*", "parse: star kept, q sorted")

    var tie = parse_accept_language("en;q=0.8,fr;q=0.8")
    _assert(
        len(tie) == 2 and tie[0] == "en" and tie[1] == "fr",
        "parse: equal q keeps document order (stable sort)",
    )

    var mixed = parse_accept_language("fr;q=0.5, en , de;q=0.9")
    _assert(
        len(mixed) == 3 and mixed[0] == "en" and mixed[1] == "de"
        and mixed[2] == "fr",
        "parse: implicit q=1.0 sorts first, surrounding spaces trimmed",
    )

    var holes = parse_accept_language("en,,fr")
    _assert(
        len(holes) == 2 and holes[0] == "en" and holes[1] == "fr",
        "parse: empty segments dropped",
    )

    # A weight nobody can parse must not fail the request — it counts as
    # q=1.0 rather than raising (the old Python float() version raised).
    var junk_q = parse_accept_language("en;q=abc")
    _assert(
        len(junk_q) == 1 and junk_q[0] == "en",
        "parse: unparsable q degrades to 1.0, not an error",
    )
    print("[PASS] 1. parse_accept_language")


def _test_parse_language_edge_weights() raises:
    """Weights beyond three decimals are truncated, not rounded, and a
    junk ``q=`` still occupies the q=1.0 slot rather than sinking to
    last place."""
    # 0.9999 keeps 999 (truncation). If it rounded to 1000 it would tie
    # with q=1 and the stable sort would leave en first.
    var truncated = parse_accept_language("en;q=0.9999,de;q=1")
    _assert(
        len(truncated) == 2 and truncated[0] == "de" and truncated[1] == "en",
        "edge: a fourth decimal is dropped, so 0.9999 loses to 1.0",
    )

    # Junk weight = 1.0, so it beats a real 0.5 and ties with a bare tag.
    var junk = parse_accept_language("en;q=abc,de;q=0.5,fr")
    _assert(
        len(junk) == 3 and junk[0] == "en" and junk[1] == "fr"
        and junk[2] == "de",
        "edge: junk q sits in the q=1.0 tier (ahead of the bare tag by stability), above a real 0.5",
    )

    # A dot with no digits is likewise unparsable → 1.0.
    var no_digits = parse_accept_language("en;q=.,fr;q=0.5")
    _assert(
        len(no_digits) == 2 and no_digits[0] == "en",
        "edge: q=. with no digits degrades to 1.0",
    )

    # Parameters after the weight are not part of the tag.
    var params = parse_accept_language("zh-CN;q=0.9;extra=1,en")
    _assert(
        len(params) == 2 and params[0] == "en" and params[1] == "zh-CN",
        "edge: only the first ; separates the tag",
    )
    print("[PASS] 1b. parse_accept_language edge weights")


def _test_resolve_locale() raises:
    var locales = _locales()

    var zh = resolve_locale("zh-CN,zh;q=0.9,en;q=0.8", locales, "en")
    _assert(zh == "zh", "resolve: prefix match zh-CN → zh")

    var en = resolve_locale("fr;q=0.5,en;q=0.8", locales, "en")
    _assert(en == "en", "resolve: en wins over fr")

    var fallback = resolve_locale("fr", locales, "en")
    _assert(fallback == "en", "resolve: unsupported → default")

    var exact = resolve_locale("EN", locales, "en")
    _assert(exact == "en", "resolve: case-insensitive exact")
    print("[PASS] 2. resolve_locale")


def _test_format_message() raises:
    var out = format_message(
        "Hello, {name}!", Python.evaluate("lambda: {'name': 'World'}")()
    )
    _assert(out == "Hello, World!", "format: substitution")

    var missing = format_message(
        "Hi {x}", Python.evaluate("lambda: {}")()
    )
    _assert(missing == "Hi {x}", "format: missing key left as-is")

    var two = format_message(
        "{a}-{b}", Python.evaluate("lambda: {'a': '1', 'b': '2'}")()
    )
    _assert(two == "1-2", "format: several placeholders in one message")

    var unterminated = format_message(
        "a {b", Python.evaluate("lambda: {'b': 'B'}")()
    )
    _assert(unterminated == "a {b", "format: unterminated brace left as-is")

    # {{ / }} collapse to a literal brace, as in str.format — so a catalogue
    # entry can say {{name}} without the substitution firing.
    var doubled = format_message(
        "{{ok}}", Python.evaluate("lambda: {'ok': 'x'}")()
    )
    _assert(doubled == "{ok}", "format: doubled braces unescape, not substituted")

    var lone = format_message("a } b", Python.evaluate("lambda: {}")())
    _assert(lone == "a } b", "format: a lone closing brace is text")

    var numeric = format_message(
        "{n}", Python.evaluate("lambda: {'n': '42'}")()
    )
    _assert(numeric == "42", "format: value used verbatim")
    print("[PASS] 3. format_message")


def _test_translate() raises:
    # translate()/t() read the catalog pinned by mount_i18n; install it once
    var app = Nova()
    var locales = _locales()
    var cat = _make_catalog()
    _ = mount_i18n(app, locales, "en", cat)

    var zh = translate("zh", "greeting", params=Python.evaluate(
        "lambda: {'name': '小明'}")())
    _assert(zh == "你好, 小明!", "translate: zh with params")

    var fallback = translate("zh", "only_en")
    _assert(fallback == "only EN", "translate: fallback to default locale")

    var unknown = translate("zh", "nope")
    _assert(unknown == "nope", "translate: unknown key → key itself")

    var raw = translate("zh", "greeting")
    _assert(raw == "你好, {name}!", "translate: no params → placeholder kept")
    print("[PASS] 4. translate")


def _test_mount_validation() raises:
    var app = Nova()
    var cat = _make_catalog()
    var locales = _locales()
    var bad_locales = List[String]()
    bad_locales.append("en")
    bad_locales.append("de")  # no "de" bucket in bad_catalog
    var bad_catalog = Python.dict()
    bad_catalog["en"] = Python.evaluate("lambda: {}")()

    var raised = False
    try:
        _ = mount_i18n(app, locales, "fr", cat)
    except:
        raised = True
    _assert(raised, "mount: default not in locales raises")

    raised = False
    try:
        _ = mount_i18n(app, bad_locales, "en", bad_catalog)
    except:
        raised = True
    _assert(raised, "mount: locale missing bucket raises")
    print("[PASS] 5. mount validation")


# ── request-flow tests ─────────────────────────────────────────────────────


def _test_request_flow() raises:
    var client = _i18n_app()

    # default locale with no headers
    var r0 = client.get("/loc")
    _assert(body_text(r0) == "en", "flow: default locale")

    var r0b = client.get("/hello")
    _assert(body_text(r0b) == "Hello, World!", "flow: default translation")

    # Accept-Language
    var r1 = client.get("/loc", headers=_al("zh-CN,zh;q=0.9"))
    _assert(body_text(r1) == "zh", "flow: Accept-Language → zh")

    var r1b = client.get("/hello", headers=_al("zh-CN,zh;q=0.9"))
    _assert(body_text(r1b) == "你好, World!", "flow: zh translation")

    # unsupported language falls back
    var r2 = client.get("/loc", headers=_al("fr"))
    _assert(body_text(r2) == "en", "flow: unsupported → default")

    # query param override
    var r3 = client.get("/loc?lang=zh")
    _assert(body_text(r3) == "zh", "flow: query param override")

    var r3b = client.get("/loc?lang=en", headers=_al("zh"))
    _assert(body_text(r3b) == "en", "flow: query param beats Accept-Language")

    # unsupported query value falls through to Accept-Language
    var r3c = client.get("/loc?lang=xx", headers=_al("zh"))
    _assert(body_text(r3c) == "zh", "flow: invalid query → next source")

    # cookie pin
    var r4 = client.get("/loc", headers=_cookie("zh"))
    _assert(body_text(r4) == "zh", "flow: cookie pin")

    # query beats cookie
    var r5 = client.get("/loc?lang=en", headers=_cookie("zh"))
    _assert(body_text(r5) == "en", "flow: query beats cookie")

    # cookie beats Accept-Language
    var r6 = client.get("/loc", headers=_cookie("zh"))
    _assert(body_text(r6) == "zh", "flow: cookie pins over header")

    # template context injection
    var r7 = client.get("/ctx", headers=_al("zh-CN"))
    _assert(body_text(r7) == "你好, World!", "flow: i18n_context t() works")
    print("[PASS] 6. request flow (negotiation + translation + context)")


def _test_negotiation_fallthrough_edges() raises:
    """An unsupported value from one source must fall through to the
    next — the chain is query > cookie > header > default, and every
    hop can refuse."""
    # Unsupported cookie + Accept-Language → the header decides.
    var both = HeaderMap()
    both.set("Cookie", "lang=xx")
    both.set("Accept-Language", "zh")
    var c1 = _i18n_app()
    var r_ck_bad = c1.get("/loc", headers=both^)
    _assert(
        body_text(r_ck_bad) == "zh",
        "fallthrough: an unsupported cookie leaves Accept-Language in charge",
    )

    var c2 = _i18n_app()
    var r_ck_bad_only = c2.get("/loc", headers=_cookie("xx"))
    _assert(
        body_text(r_ck_bad_only) == "en",
        "fallthrough: an unsupported cookie alone lands on the default",
    )

    # Unsupported query → the cookie decides, not the default.
    var c3 = _i18n_app()
    var r_q_bad = c3.get("/loc?lang=xx", headers=_cookie("zh"))
    _assert(
        body_text(r_q_bad) == "zh",
        "fallthrough: an unsupported query leaves the cookie in charge",
    )


def _test_supported_locale_lookup() raises:
    """``_supported_locale`` answers case-insensitively with the
    registered spelling, and "" for anything unregistered."""
    var zh = _supported_locale("zh")
    _assert(zh == "zh", "lookup: a registered tag returns itself")
    _assert(_supported_locale("ZH") == "zh", "lookup: case is folded")
    _assert(_supported_locale("zh-CN") == "", "lookup: an unregistered tag is empty")
    _assert(_supported_locale("") == "", "lookup: the empty tag is empty")




def _test_auto_boundary_edges() raises:
    """Exactly-at-the-edge inputs for the i18n core parsers.

    A ``q=`` in the leading slot, a ``0`` inside the fraction, a
    segment starting with ``;``, and exact/subtag hits sitting in
    the first supported slot -- each is the input a one-sided
    bound flip mishandles.
    """
    _assert(_q_milli(";q=0.5") == 500, "edge: q in the leading slot parses")
    _assert(_trim("   ") == "", "edge: an all-space string trims to empty")
    _assert(_q_milli("x;q=1.05") == 1050, "edge: fraction '0' is kept")

    var tags = parse_accept_language(";q=1, fr")
    _assert(
        len(tags) == 2 and tags[0] == "" and tags[1] == "fr",
        "edge: a leading semicolon yields an empty tag",
    )

    var exact = List[String]()
    exact.append("en")
    exact.append("fr")
    _assert(
        resolve_locale("en", exact, "de") == "en",
        "edge: an exact hit in the first slot is returned",
    )

    var only_en = List[String]()
    only_en.append("en")
    _assert(
        resolve_locale("en-US", only_en, "de") == "en",
        "edge: a subtag hit in the first slot is returned",
    )

def main() raises:
    print()
    print("=== Nova i18n Tests ===")
    print()

    _test_parse_accept_language()
    _test_parse_language_edge_weights()
    _test_resolve_locale()
    _test_format_message()
    _test_translate()
    _test_mount_validation()
    _test_request_flow()
    _test_negotiation_fallthrough_edges()
    _test_supported_locale_lookup()
    _test_auto_boundary_edges()

    print()
    print("ALL I18N TESTS PASSED")
