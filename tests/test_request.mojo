"""``NovaRequest.header()`` 的大小写语义.

``docs/requests.md`` 承诺「大小写不敏感的查找」，但内核把常用头按**规范大小写**存进
``req.headers``（``Origin`` / ``Accept-Encoding`` …），而 ``traceparent`` / ``tracestate``
刻意存小写 —— 没有哪一种拼写是通用的。``header()`` 因此要走三步：

1. 原样查（常见路径，一次 dict 探测）；
2. 查询词折成小写再查（覆盖「存小写」的头，以及本来就全小写的查询）；
3. 把**存储键**折成小写逐条比对（唯一能从小写查询够到规范大小写的路）。

三步都不带 Unicode 折叠：HTTP 字段名按 RFC 9110 §5.1 是 ASCII token，所以第 2、3 步都用
``_ascii_lower`` / ``_ascii_lower_eq``（只折 ``A-Z``）而不是 ``String.lower()``（Unicode 感知，
29 字符约 2,897 ns vs 377 ns，实测）。第 3 步是 O(n) 但零分配，且只在 miss 时才跑。

这个文件补的是原先的空白：把折叠改坏时，全量套件**不会红** —— 压缩用例只断言「不该压缩时
原样返回」，查找失败同样满足；静态资源用例查的是 ``Response.header()``（``HeaderMap``，
另一套实现）。
"""

from std.collections import Dict, List
from nova.core.request import NovaRequest
from nova.http import Request, HeaderMap
from nova.testing.check import check


# ── Helpers ─────────────────────────────────────────────────────────────────


def _present(v: Optional[String]) -> Bool:
    """Whether an ``Optional[String]`` holds a value (``if v`` in helper form)."""
    if v:
        return True
    return False


def _req() raises -> NovaRequest:
    """A bare GET request whose header dict starts empty (nothing grabbed)."""
    return NovaRequest(Request(method="GET", url="/"), Dict[String, String]())


# ── Tests ───────────────────────────────────────────────────────────────────


def test_exact_spelling_answers() raises:
    """Step 1 — the direct hit, no folding involved."""
    var req = _req()
    req.headers["Accept-Encoding"] = "gzip"
    check(req.header("Accept-Encoding") == "gzip", "exact spelling answers")


def test_canonically_stored_header_is_reachable_from_lowercase() raises:
    """Step 3 — the documented promise, and the case that used to return "".

    ``headers["Content-Type"]`` is how the kernel stores it; a handler asking
    for ``"content-type"`` must still find it.
    """
    var req = _req()
    req.headers["Content-Type"] = "application/json"
    check(req.header("content-type") == "application/json", "lowercase query")
    check(req.header("CONTENT-TYPE") == "application/json", "uppercase query")
    check(req.header("Content-Type") == "application/json", "canonical query")


def test_lowercase_stored_header_is_reachable_from_any_case() raises:
    """Step 2 — ``traceparent`` / ``tracestate`` are stored lowercase on purpose."""
    var req = _req()
    req.headers["traceparent"] = "00-abc-def-01"
    check(req.header("traceparent") == "00-abc-def-01", "lowercase query answers")
    check(req.header("TRACEPARENT") == "00-abc-def-01", "uppercase query folds down")

    req.headers["accept-encoding"] = "gzip"
    check(req.header("Accept-Encoding") == "gzip", "title-case query folds down")


def test_hyphens_and_digits_survive_folding() raises:
    """Folding must touch ``A-Z`` only — ``-`` and digits are part of the name."""
    var req = _req()
    req.headers["X-Request-ID-2"] = "abc"
    check(req.header("x-request-id-2") == "abc", "lowercase query reaches it")
    check(req.header("X-REQUEST-ID-2") == "abc", "uppercase query reaches it")


def test_absent_header_returns_default() raises:
    """The per-request hot case: CORS reads two preflight headers that an
    ordinary GET never sends, so this branch runs on every normal request."""
    var req = _req()
    check(req.header("Access-Control-Request-Method") == "", "absent is empty")
    check(
        req.header("Access-Control-Request-Headers", "none") == "none",
        "absent falls back to the default",
    )


def test_empty_value_is_not_a_miss() raises:
    """A stored empty string still exists — ``find`` answers, nothing folds."""
    var req = _req()
    req.headers["X-Blank"] = ""
    check(
        req.header("X-Blank", "fallback") == "",
        "present-but-empty wins over the default",
    )


def test_scan_does_not_confuse_prefixes() raises:
    """A folded comparison must match whole names, not prefixes."""
    var req = _req()
    req.headers["Content-Type-Extra"] = "wrong"
    check(req.header("content-type", "none") == "none", "shorter key does not match")
    check(req.header("content-type-extra") == "wrong", "the whole name does match")


def test_query_parsing_and_param_lookup() raises:
    """Bare keys exist-but-empty, values split at the first ``=`` only.

    The query parser runs on every request, yet none of its shape rules
    had a witness: a bare key (``?debug``) is *present with an empty
    value* — ``query_opt`` must distinguish it from an absent key, since
    handlers branch on presence.  Empty pairs (``&&``) are skipped —
    dropping the guard fabricates a phantom ``""`` key.  A value splits
    at the *first* ``=`` only (``x=1=2`` is ``"1=2"``, not ``"1"``).
    And ``param`` reads path params, empty when absent.
    """
    var req = NovaRequest(
        Request(method="GET", url="/p?a=1&b=two&debug&empty=&x=1=2&&"),
        Dict[String, String](),
    )
    check(req.query("a") == "1", "normal pairs parse")
    check(req.query("b") == "two", "string values parse")
    check(req.query("x") == "1=2", "the value splits at the first = only")
    check(req.query("empty") == "", "an empty value reads as empty")
    check(_present(req.query_opt("empty")), "but it is present, not absent")
    check(req.query("debug") == "", "a bare key reads as empty")
    check(_present(req.query_opt("debug")), "a bare key is present, not absent")
    check(not _present(req.query_opt("absent")), "a missing key is absent")
    check(not _present(req.query_opt("")), "no phantom empty key from empty pairs")

    var plain = NovaRequest(
        Request(method="GET", url="/nolocation"),
        Dict[String, String](),
    )
    check(
        plain.query("a") == "" and not _present(plain.query_opt("a")),
        "a URL without a query parses nothing",
    )

    var path_params = Dict[String, String]()
    path_params["id"] = "123"
    var routed = NovaRequest(
        Request(method="GET", url="/users/123"),
        path_params^,
    )
    check(routed.param("id") == "123", "path params round-trip")
    check(routed.param("absent") == "", "an absent path param reads empty")
    check(_req().param("id") == "", "an unrouted request has no params")


def test_flask_proxied_headers_are_grabbed() raises:
    """Authorization/Content-Type/Cookie are copied at construction."""
    var hm = HeaderMap()
    _ = hm.set("Authorization", "Bearer tok")
    _ = hm.set("Content-Type", "application/json")
    _ = hm.set("Cookie", "session=1")
    var inner = Request(method="GET", url="/h")
    inner.headers = hm^
    var req = NovaRequest(inner, Dict[String, String]())
    check(req.header("Authorization") == "Bearer tok",
          "Authorization survives construction")
    check(req.header("Content-Type") == "application/json",
          "Content-Type survives construction")
    check(req.header("Cookie") == "session=1",
          "Cookie survives construction")


def test_content_type_accessor_and_missing_ct_multipart() raises:
    """The content_type() accessor answers; bare multipart raises."""
    var req = _req()
    req.headers["Content-Type"] = "application/json"
    check(req.content_type() == "application/json",
          "the accessor answers the stored content type")

    var bare = _req()
    var caught = False
    try:
        _ = bare.multipart()
    except e:
        caught = True
        check(
            String(e).startswith("multipart: missing Content-Type"),
            "the error names the missing header: " + String(e),
        )
    check(caught, "multipart without a Content-Type header raises")


def main() raises:
    test_content_type_accessor_and_missing_ct_multipart()
    test_flask_proxied_headers_are_grabbed()
    test_exact_spelling_answers()
    test_canonically_stored_header_is_reachable_from_lowercase()
    test_lowercase_stored_header_is_reachable_from_any_case()
    test_hyphens_and_digits_survive_folding()
    test_absent_header_returns_default()
    test_empty_value_is_not_a_miss()
    test_scan_does_not_confuse_prefixes()
    test_query_parsing_and_param_lookup()
    print("\n=== ALL REQUEST TESTS PASSED (8 tests) ===")
