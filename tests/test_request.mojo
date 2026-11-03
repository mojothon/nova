"""``NovaRequest.header()`` 的大小写回退（性能改动的护栏）。

内核把常用头按**规范大小写**存进 ``req.headers``（``Origin`` / ``Accept-Encoding`` …），
``traceparent`` / ``tracestate`` 则刻意存小写。``header()`` 的做法是：先按原样查，
查不到再把 **key** 折成小写查一次。

这条回退现在用 ``_ascii_lower``（只折 ``A-Z``，29 字符约 377 ns）代替
``String.lower()``（Unicode 感知，同长度约 2,897 ns，实测）。纯性能改动，语义必须一字不变。

为什么需要这个文件：把 ``_ascii_lower`` 改坏（例如不再折叠）时，全量套件**不会红** ——
压缩用例只断言「不该压缩时原样返回」，查找失败同样满足；静态资源用例查的是
``Response.header()``（``HeaderMap``，另一套实现）。这条回退原先没有任何守卫。

已知缺口（不属本文件范围，另行处理）：折叠只作用于查询词，因此
「存规范大小写 + 用小写查」（``headers["Content-Type"]`` 后查 ``header("content-type")``）
查不到。断言只覆盖当前实现真正成立的方向，不把缺口写成预期。
"""

from std.collections import Dict, List
from nova.core.request import NovaRequest
from nova.http import Request
from nova.testing.check import check


# ── Helpers ─────────────────────────────────────────────────────────────────


def _req() raises -> NovaRequest:
    """A bare GET request whose header dict starts empty (nothing grabbed)."""
    return NovaRequest(Request(method="GET", url="/"), Dict[String, String]())


# ── Tests ───────────────────────────────────────────────────────────────────


def test_exact_spelling_answers() raises:
    """The direct hit — no folding involved, and the value comes back as-is."""
    var req = _req()
    req.headers["Accept-Encoding"] = "gzip"
    check(req.header("Accept-Encoding") == "gzip", "exact spelling answers")


def test_folding_reaches_lowercase_stored_headers() raises:
    """A canonically-spelled query reaches a lowercase-stored header.

    This is the direction the fold can serve: ``traceparent`` / ``tracestate``
    are stored lowercase precisely so that either spelling works.
    """
    var req = _req()
    req.headers["traceparent"] = "00-abc-def-01"
    check(req.header("traceparent") == "00-abc-def-01", "lowercase query answers")
    check(req.header("TRACEPARENT") == "00-abc-def-01", "uppercase query folds down")

    req.headers["accept-encoding"] = "gzip"
    check(req.header("Accept-Encoding") == "gzip", "title-case query folds down")


def test_hyphens_and_digits_survive_folding() raises:
    """``_ascii_lower`` must leave ``-`` and ``0-9`` alone — only ``A-Z`` folds."""
    var req = _req()
    req.headers["x-request-id-2"] = "abc"
    check(req.header("X-Request-ID-2") == "abc", "uppercase query reaches it")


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
    """A stored empty string still exists — ``find`` answers, folding is skipped."""
    var req = _req()
    req.headers["X-Blank"] = ""
    check(
        req.header("X-Blank", "fallback") == "",
        "present-but-empty wins over the default",
    )


def main() raises:
    test_exact_spelling_answers()
    test_folding_reaches_lowercase_stored_headers()
    test_hyphens_and_digits_survive_folding()
    test_absent_header_returns_default()
    test_empty_value_is_not_a_miss()
    print("\n=== ALL REQUEST TESTS PASSED (5 tests) ===")
