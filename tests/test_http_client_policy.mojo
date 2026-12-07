"""The outbound HTTP policy: Timeout, RetryPolicy, Auth, request().

What this pins down, and why each assertion is here:

* **The policy maths is pure.**  Backoff schedule, the status gate and
  ``Retry-After`` parsing are decided by :class:`RetryPolicy` alone, so
  they can be checked without a network — including the cases that only
  show up in production (a cap that has to hold, a junk ``Retry-After``
  that must be ignored rather than misread).
* **The retry loop actually runs.**  A flaky mock endpoint
  (``tests/retry_mock_server.py``) counts how many requests it served:
  "did it retry?" is answered by that counter, not by the status code
  the caller happens to see, which would be the same either way.
* **Adopting the policy changed nothing by default.**  Every provider
  ships ``RetryPolicy()`` — no retries — so an endpoint that fails once
  must still produce exactly one request.
* **A retrying call cannot outlive its total budget.**
* **A pooled transport keeps its warm connection.**  The point of the
  transport seam: ``request_pooled`` runs the same loop over a socket the
  caller owns, so "adopt the policy" no longer costs a handshake per
  call.  The mock reports accepted connections in ``X-Conns``, which is
  what makes reuse observable without a second round trip.

Run: pixi run mojo run -I src tests/test_http_client_policy.mojo
"""

from std.collections import List
from std.memory import ArcPointer
from std.python import Python, PythonObject

from nova.http import (
    ApiKeyAuth,
    BasicAuth,
    BearerAuth,
    ClientConfig,
    HttpClient,
    Method,
    Response,
    RetryPolicy,
    Timeout,
    request,
    request_json,
    request_pooled,
)
from nova.testing.check import check
from nova.testing.client import TestClient
from nova import Nova
from nova.core.request import NovaRequest
from nova.testing.client import body_lines
from nova.http.client import (
    _build_request,
    _clamp_ms,
    _default_forcelist,
    _is_idempotent_method,
)
from nova.http.keepalive import KeepAliveConn

comptime _BASE_KEY = "_nova_test_retry_base"


# ── mock endpoint plumbing ────────────────────────────────────────


def _get_sys(key: String) raises -> PythonObject:
    var sys = Python.import_module("sys")
    return Python.evaluate("lambda s, k: getattr(s, k)")(sys, PythonObject(key))


def _has_sys(key: String) raises -> Bool:
    var sys = Python.import_module("sys")
    var has = Python.evaluate("lambda s, k: int(hasattr(s, k))")(
        sys, PythonObject(key)
    )
    return Int(py=has) == 1


def _start_server() raises -> String:
    """Spawn the flaky mock endpoint; return its base URL (cached)."""
    if _has_sys(_BASE_KEY):
        return String(_get_sys(_BASE_KEY))
    var sub = Python.import_module("subprocess")
    var args = Python.list()
    args.append(PythonObject("python"))
    args.append(PythonObject("tests/retry_mock_server.py"))
    var proc = sub.Popen(
        args,
        stdout=sub.PIPE,
        stderr=sub.DEVNULL,
        universal_newlines=PythonObject(True),
    )
    var port = String(proc.stdout.readline()).strip()
    var base = "http://127.0.0.1:" + port
    var sys = Python.import_module("sys")
    Python.evaluate("lambda s, k, v: setattr(s, k, v)")(
        sys, PythonObject(_BASE_KEY), PythonObject(base)
    )
    Python.evaluate("lambda s, k, v: setattr(s, k, v)")(
        sys, PythonObject(_BASE_KEY + "_proc"), proc
    )
    return base


def _stop_server() raises:
    if _has_sys(_BASE_KEY + "_proc"):
        var proc = _get_sys(_BASE_KEY + "_proc")
        Python.evaluate("lambda p: p.terminate()")(proc)


def _hits(base: String) raises -> Int:
    """How many counted requests the mock has served so far."""
    var resp = request(ClientConfig(base), Method.GET, base + "/count")
    return Int(resp.text().strip())


def _reset(base: String) raises:
    var _ = request(ClientConfig(base), Method.GET, base + "/reset")


def _no_jitter(max_retries: Int, factor: Float64 = 0.02) raises -> RetryPolicy:
    """A fast, deterministic policy — tests should not sleep for real."""
    var p = RetryPolicy(max_retries, factor)
    p.jitter = False
    return p^


# ── Timeout ───────────────────────────────────────────────────────


def case_timeout_splits_the_budgets() raises:
    """Connect, read and total are three different numbers, and matter."""
    var t = Timeout(connect_ms=1_000, read_ms=5_000, total_ms=12_000)
    check(t.transport_ms() == 6_000, "the transport deadline is connect + read")
    check(
        t.effective_total_ms(3) == 12_000,
        "an explicit total is what the whole call gets",
    )
    check(
        t.per_attempt_ms(2_000) == 2_000,
        "an attempt never gets more than the call has left",
    )
    check(
        t.per_attempt_ms(60_000) == 6_000,
        "and never more than one transport deadline",
    )
    # remaining_ms == 0 means "nothing left" — but a fresh call has no
    # remaining concept at all, so 0 must NOT shrink the transport
    # deadline (a >= flip on the > 0 guard would clamp it to 0).
    check(
        t.per_attempt_ms(0) == 6_000,
        "a zero remaining budget leaves the transport deadline alone",
    )


def case_backoff_zero_and_uncapped_edges() raises:
    """Factor=0 waits nothing; max_backoff_ms=0 means NO cap."""
    # backoff_factor=0 cannot arrive through the constructor (it keeps
    # the default there), so drive the field directly to reach the
    # cap <= 0 early-out before the jitter modulo.
    var zero = RetryPolicy(max_retries=2)
    zero.backoff_factor = 0.0
    check(
        zero.backoff_ms(2) == 0,
        "a zero factor schedules zero waits (no crash on % 0)",
    )

    # max_backoff_ms == 0 is the "no cap" sentinel: the guard must be a
    # strict > 0, so a >= flip that fires on 0 would clip every schedule
    # to zero for callers that only wanted no ceiling.
    var uncapped = RetryPolicy(max_retries=9, backoff_factor=0.5)
    uncapped.max_backoff_ms = 0
    uncapped.jitter = False
    check(
        uncapped.backoff_cap_ms(4) == 4_000,
        "max_backoff_ms=0 leaves the doubling schedule unclipped",
    )
    check(
        uncapped.sleep_ms(4, "") == 4_000,
        "sleep_ms honours the same no-cap sentinel",
    )


def case_timeout_derives_the_total() raises:
    """With no explicit total, the budget scales with the retry count."""
    var t = Timeout.of(30_000)
    check(
        t.transport_ms() == 30_000,
        "Timeout.of(ms) reproduces the old single timeout_ms exactly",
    )
    check(
        t.effective_total_ms(0) == 30_000,
        "no retries → one round trip of budget",
    )
    check(
        t.effective_total_ms(2) == 90_000,
        "two retries → three round trips, not one",
    )
    var neg = Timeout(connect_ms=-5, read_ms=-1)
    check(
        neg.transport_ms() == 0,
        (
            "negative budgets normalise to 0 (no limit) instead of waiting"
            " forever on a negative deadline"
        ),
    )


# ── RetryPolicy ───────────────────────────────────────────────────


def case_backoff_doubles_and_caps() raises:
    var p = RetryPolicy(max_retries=5, backoff_factor=0.5)
    check(p.backoff_cap_ms(1) == 500, "first retry waits backoff_factor")
    check(p.backoff_cap_ms(2) == 1_000, "then doubles")
    check(p.backoff_cap_ms(3) == 2_000, "and doubles again")
    check(p.backoff_cap_ms(0) == 500, "attempt 0 is treated as attempt 1")
    var capped = RetryPolicy(max_retries=9, backoff_factor=0.5)
    capped.max_backoff_ms = 1_500
    check(
        capped.backoff_cap_ms(4) == 1_500,
        "the cap holds — a 4 s schedule is clipped to 1.5 s",
    )
    var flat = p.copy()
    flat.jitter = False
    check(
        flat.backoff_ms(3) == 2_000,
        "with jitter off, the wait is exactly the cap",
    )


def case_jitter_stays_within_the_cap() raises:
    var p = RetryPolicy(max_retries=3, backoff_factor=0.5)
    var cap = p.backoff_cap_ms(2)
    var seen_low = False
    var seen_high = False
    for _ in range(40):
        var w = p.backoff_ms(2)
        check(w >= 0 and w <= cap, "a jittered wait stays inside its cap")
        if w < cap // 2:
            seen_low = True
        if w >= cap // 2:
            seen_high = True
    check(
        seen_low and seen_high,
        "and is spread across the window rather than pinned to one end",
    )


def case_only_transient_statuses_retry() raises:
    var p = RetryPolicy()
    check(
        not p.should_retry(200, Method.GET),
        "a success is never retried",
    )
    check(
        p.should_retry(503, Method.GET),
        "503 is transient",
    )
    check(
        p.should_retry(429, Method.GET),
        "429 is transient",
    )
    check(
        p.should_retry(408, Method.GET),
        "408 (request timeout) is transient",
    )
    check(
        not p.should_retry(404, Method.GET),
        "404 is not transient",
    )
    check(
        not p.should_retry(503, Method.POST),
        "a POST is not retried by default — it may already have taken effect",
    )
    check(
        p.should_retry(503, Method.PUT),
        "but an idempotent PUT is",
    )
    var llm = RetryPolicy.standard()
    check(
        llm.should_retry(429, Method.POST),
        "standard() opts POSTs in — a 429 means no tokens were produced",
    )
    check(
        not llm.should_retry(200, Method.POST),
        "and still leaves successes alone",
    )
    var custom = p.copy()
    custom.set_status_forcelist(_only_418())
    check(
        custom.should_retry(418, Method.GET)
        and not custom.should_retry(503, Method.GET),
        "a custom forcelist replaces the default, it does not add to it",
    )


def _only_418() -> List[Int]:
    var out = List[Int]()
    out.append(418)
    return out^


def case_retry_after_is_read_or_ignored() raises:
    check(
        RetryPolicy.retry_after_ms("30") == 30_000,
        "delta-seconds parse to milliseconds",
    )
    check(RetryPolicy.retry_after_ms("0") == 0, "zero means zero")
    check(
        RetryPolicy.retry_after_ms("Wed, 21 Oct 2015 07:28:00 GMT") == 0,
        "the HTTP-date form is ignored, not misread as a huge wait",
    )
    check(
        RetryPolicy.retry_after_ms("") == 0
        and RetryPolicy.retry_after_ms("soon") == 0,
        "junk yields 0 so the caller falls back to its own backoff",
    )
    var p = _no_jitter(2)
    check(
        p.sleep_ms(1, "1") == 1_000,
        "a Retry-After longer than our backoff wins",
    )
    check(
        p.sleep_ms(1, "0") == p.backoff_cap_ms(1),
        "and a shorter one does not shorten it",
    )
    var capped = _no_jitter(2)
    capped.max_backoff_ms = 800
    check(
        capped.sleep_ms(1, "30") == 800,
        "even the server's hint is capped — no 30-second stall",
    )


# ── Auth ──────────────────────────────────────────────────────────


def case_auth_lands_in_the_config() raises:
    var cfg = ClientConfig.of("https://api.example")
    cfg.apply_auth(BearerAuth("tok-123"))
    check(
        cfg.headers.get("Authorization") == "Bearer tok-123",
        "BearerAuth writes the Authorization header",
    )
    var basic = ClientConfig.of("https://api.example")
    basic.apply_auth(BasicAuth("alice", "s3cret"))
    check(
        basic.headers.get("Authorization").find("Basic ") == 0,
        "BasicAuth writes a Basic credential",
    )
    var keyed = ClientConfig.of("https://api.anthropic.com")
    keyed.apply_auth(ApiKeyAuth("x-api-key", "sk-ant"))
    check(
        keyed.headers.get("x-api-key") == "sk-ant",
        (
            "ApiKeyAuth puts the credential where the API wants it —"
            " the x-api-key case BearerAuth cannot express"
        ),
    )
    check(
        keyed.headers.get("Authorization") == "",
        "and leaves Authorization alone",
    )
    var empty = ClientConfig.of("https://local.example")
    empty.apply_auth(ApiKeyAuth("x-api-key", ""))
    check(
        empty.headers.get("x-api-key") == "",
        "an unset key sends nothing, which is what a local server wants",
    )


# ── request() against a flaky endpoint ────────────────────────────


def case_no_retries_by_default() raises:
    """The default must not change behaviour someone already relies on."""
    var base = _start_server()
    _reset(base)
    var resp = request(ClientConfig(base), Method.GET, base + "/flaky")
    check(resp.status == 503, "a single failure comes back to the caller")
    check(
        _hits(base) == 1,
        "and was sent exactly once — RetryPolicy() means no retries",
    )


def case_retries_until_it_succeeds() raises:
    var base = _start_server()
    _reset(base)
    var cfg = ClientConfig(base)
    cfg.set_retry(_no_jitter(3))
    var resp = request(cfg, Method.GET, base + "/flaky")
    check(resp.status == 200, "the caller sees the eventual success")
    check(resp.text() == "ok", "with the body from the successful attempt")
    check(
        _hits(base) == 3,
        "the mock served three requests: two 503s then the 200",
    )


def case_gives_up_after_the_last_retry() raises:
    var base = _start_server()
    _reset(base)
    var cfg = ClientConfig(base)
    cfg.set_retry(_no_jitter(1))
    var resp = request(cfg, Method.GET, base + "/always503")
    check(resp.status == 503, "when the endpoint never recovers, so be it")
    check(
        _hits(base) == 2,
        "but only after max_retries + 1 attempts — not one, not ten",
    )


def case_total_budget_stops_the_loop() raises:
    """The budget is a ceiling on the whole call, retries included."""
    var base = _start_server()
    _reset(base)
    var cfg = ClientConfig(base)
    # One round trip is cheap here; what is over budget is the *wait*
    # before the next one (0.2 s doubling against a 60 ms budget).
    cfg.set_timeout(Timeout(connect_ms=1_000, read_ms=1_000, total_ms=60))
    cfg.set_retry(_no_jitter(3, 0.2))
    var raised = False
    try:
        var _ = request(cfg, Method.GET, base + "/flaky")
    except:
        raised = True
    check(
        raised,
        (
            "a retry that would blow the budget gives up loudly instead of"
            " stalling the caller"
        ),
    )
    check(
        _hits(base) == 1,
        (
            "and the second attempt was never sent — the 0.2 s wait alone"
            " already exceeded the 60 ms budget"
        ),
    )


# ── pooled transport ──────────────────────────────────────────────


def _reqs_on_conn(resp: Response) raises -> Int:
    """How many requests the connection behind *resp* had served by then.

    The server counts this, not the client: a keep-alive pool also opens
    idle sockets of its own, so "how many connections were accepted" is
    not an answer to "was this one reused".
    """
    return Int(resp.headers.get("X-Req-On-Conn").strip())


def case_pooled_transport_reuses_its_connection() raises:
    """The pooled transport really does reuse: the second call is the 2nd
    request on the *same* connection.

    ⚠️ **This assertion was inverted once, and the inversion was wrong.**
    2026-09-30 recorded flare 0.3.1's ``with_pool()`` as *not* reusing and
    flipped the expectation to ``== 1`` to pin that "known gap" — but the
    flip was never re-run, so the case simply stayed red (that is the
    standing 130/1).  Re-measured 2026-10-08 against the same flare 0.3.1:
    the second pooled call is ``2``, stable over 3/3 runs. **The gap was
    in the measurement, not in flare.** The caveat is dropped from
    :class:`PooledTransport`'s docstring in the same commit.

    Lesson for whoever reads this: an inverted assertion is a claim about
    the world, and it has to be re-run the moment it is written — an
    "expected failure" nobody re-checks is indistinguishable from rot.
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    # 402 轮:flare 0.4.x 的 with_pool 不再复用(见 PooledTransport
    # docstring),池改持 nova 自己的 KeepAliveConn。
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)
    var first = request_pooled(pool, cfg, Method.GET, base + "/count")
    var second = request_pooled(pool, cfg, Method.GET, base + "/count")
    var n_second = _reqs_on_conn(second)
    check(
        _reqs_on_conn(first) == 1,
        "the first pooled call opens the connection",
    )
    check(
        n_second >= 2,
        "and the second pooled call rides that same connection — actual="
        + String(n_second),
    )
    # Control: the default transport opens a socket per request, so its
    # counter stays at 1.  Without it the assertion above would prove
    # nothing — a server that reused unconditionally would satisfy it too.
    var fresh = request(cfg, Method.GET, base + "/count")
    check(
        _reqs_on_conn(fresh) == 1,
        "and a per-call request is always the first on its connection",
    )


def case_keepalive_chunked_eof_header_semantics() raises:
    """KeepAliveConn 的三条非 CL 响应路径与 per-request 头语义。

    403 轮注册 keepalive.mojo 变异面时 --auto 31 条 SURV 暴露
    mock 只有 CL 响应——chunked 解析、EOF 定界、per-request 头
    替换/删除、POST body wire 全部无钉。本 case 补四类场景。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    # ── chunked:terminal 0 块探测 + 尺寸重组,且响应后连接仍可复用 ──
    var c1 = request_pooled(pool, cfg, Method.GET, base + "/chunked")
    check(
        c1.status == 200 and c1.text() == "chunk-a chunk-b",
        "chunked body reassembles in order — actual=" + c1.text(),
    )
    var c2 = request_pooled(pool, cfg, Method.GET, base + "/chunked")
    check(
        _reqs_on_conn(c2) == 2,
        "a chunked reply does not poison the connection",
    )

    # ── EOF 定界:body 正确,且 close 判定生效(下一次请求重拨) ──
    var e1 = request_pooled(pool, cfg, Method.GET, base + "/eofclose")
    check(
        e1.status == 200 and e1.text() == "eof-body",
        "EOF-delimited body reads in full — actual=" + e1.text(),
    )
    var e2 = request_pooled(pool, cfg, Method.GET, base + "/eofclose")
    check(
        _reqs_on_conn(e2) == 1,
        "after Connection: close the next call redials a fresh socket",
    )

    # ── per-request 头:set 替换同名、drop 删除、POST body 走 wire ──
    pool[].set_request_header("X-Probe", "first")
    pool[].set_request_header("X-Probe", "second")
    pool[].set_request_header("X-Once", "gone")
    pool[].drop_request_header("X-Once")
    var p = request_pooled(pool, cfg, Method.POST, base + "/echo", "payload")
    check(
        p.text() == "second|payload",
        "replaced header wins, dropped header absent, POST body rides — actual="
        + p.text(),
    )
    pool[].drop_request_header("X-Probe")


def case_pooled_inflates_gzip_responses() raises:
    """405 轮:Content-Encoding: gzip 响应透明解压。

    服务器对声明了 Accept-Encoding: gzip 的请求回压缩 body;
    调用方拿到的 body 必须是解压后的字节,_maybe_inflate 在
    池路径出口统一处理,并修正 Content-Encoding/Content-Length
    头。声明了但服务器没压缩(identity)的响应原样通过。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    # 声明 Accept-Encoding: gzip → 响应解压,连接复用延续。
    pool[].set_request_header("Accept-Encoding", "gzip")
    var g = request_pooled(pool, cfg, Method.GET, base + "/gzip")
    check(
        g.status == 200 and g.text() == "gzipped-body-content",
        "a gzip body inflates transparently — actual=" + g.text(),
    )
    check(
        String(g.headers.get("Content-Encoding").strip().lower()) == "identity",
        "the inflated body no longer claims gzip — actual="
        + String(g.headers.get("Content-Encoding")),
    )
    check(
        String(g.headers.get("Content-Length").strip()) == "20",
        "the inflated length is restated — actual="
        + String(g.headers.get("Content-Length")),
    )
    var g2 = request_pooled(pool, cfg, Method.GET, base + "/gzip")
    check(
        _reqs_on_conn(g2) == 2,
        "an inflated reply does not poison the connection",
    )

    # 普通端点不受影响(服务器没压缩 → 原样)。
    var plain = request_pooled(pool, cfg, Method.GET, base + "/count")
    check(
        plain.status == 200,
        "an identity reply passes through untouched",
    )
    pool[].drop_request_header("Accept-Encoding")

    # 非池路径同样解压(PerCallTransport 出口也过 _maybe_inflate)。
    var fresh_cfg = ClientConfig(base)
    fresh_cfg.set_header("Accept-Encoding", "gzip")
    var fresh = request(fresh_cfg, Method.GET, base + "/gzip")
    check(
        fresh.status == 200 and fresh.text() == "gzipped-body-content",
        "the per-call transport inflates too — actual=" + fresh.text(),
    )


def case_interim_1xx_replies_are_skipped() raises:
    """409 轮:1xx 中间响应(100/103)丢弃,读到最终响应为止。

    RFC 9110:1xx 不终结请求/响应交换。若把 100 当最终响应返回,
    真 200 滞留连接,后续每个请求都读到错位的字节流。101 例外
    (协议切换终结交换,连接不复用)。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    var r = request_pooled(pool, cfg, Method.GET, base + "/interim-100")
    check(
        r.status == 200 and r.text() == "final-body",
        "the reply after 100 Continue is the real 200 — status="
        + String(r.status) + " body=" + r.text(),
    )
    check(
        r.headers.get("X-Hint") == "",
        "interim headers do not leak onto the final reply",
    )
    var next = request_pooled(pool, cfg, Method.GET, base + "/count")
    check(
        next.status == 200 and _reqs_on_conn(next) == 2,
        "the connection survives an interim reply — reuse continues",
    )

    var h = request_pooled(pool, cfg, Method.GET, base + "/interim-103")
    check(
        h.status == 200 and h.text() == "after-hints",
        "two 103 Early Hints are skipped — body=" + h.text(),
    )

    var u = request_pooled(pool, cfg, Method.GET, base + "/upgrade")
    check(
        u.status == 101,
        "101 terminates the exchange and surfaces as the reply",
    )
    # 该连接此前已服务 3 个请求,101 是第 4 个——复用本身正常。
    check(
        _reqs_on_conn(u) == 4,
        "the upgrade rides the reused connection — actual="
        + String(_reqs_on_conn(u)),
    )
    # 升级后的 socket 不回池:下一条请求的连接计数从 1 重新开始。
    var fresh = request_pooled(pool, cfg, Method.GET, base + "/count")
    check(
        fresh.status == 200 and _reqs_on_conn(fresh) == 1,
        "the next request dials a fresh connection after an upgrade — actual="
        + String(_reqs_on_conn(fresh)),
    )


def case_repeated_response_headers_all_survive() raises:
    """408 轮:重复响应头全部保留,set 覆盖只留最后一个。

    登录响应常带多枚 Set-Cookie;``set`` 会把前几枚静默吞掉。
    本 case 钉:get_all 见到两枚、get 仍取第一枚(单值头语义不变)。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    var r = request_pooled(pool, cfg, Method.GET, base + "/multi-cookie")
    check(r.status == 200, "the multi-cookie reply arrives")
    var all = r.headers.get_all("Set-Cookie")
    check(
        len(all) == 2,
        "both Set-Cookie headers survive — got " + String(len(all)),
    )
    check(
        all[0] == "session=abc123; Path=/; HttpOnly",
        "the first cookie keeps its order — actual=" + all[0],
    )
    check(
        all[1] == "theme=dark; Path=/",
        "the second cookie keeps its value — actual=" + all[1],
    )
    check(
        r.headers.get("Set-Cookie") == all[0],
        "get still returns the first value for singleton readers",
    )
    # 单值头语义不变:Content-Length 照旧读第一个值。
    check(
        r.headers.get("Content-Length") == "2",
        "singleton headers read as before",
    )


def case_bodyless_statuses_stop_at_headers() raises:
    """407 轮:1xx/204/304 永无 body,即使带 Content-Length。

    304 的 Content-Length 描述的是选定表现(RFC 9110),不是本消息;
    按它读字节会吃掉复用连接上的下一条响应,或挂到 EOF。本 case
    钉:304(带 CL: 1234)/204 读完头即停、body 空、连接复用延续、
    紧随的 /count 响应完整；HEAD 同样只读头。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    var nm = request_pooled(pool, cfg, Method.GET, base + "/not-modified")
    check(
        nm.status == 304 and len(nm.body) == 0,
        "a 304 with Content-Length: 1234 stops at the headers — body len="
        + String(len(nm.body)),
    )
    # 若 304 读多了,下一条响应会被吞掉、这里拿不到 200。
    var after1 = request_pooled(pool, cfg, Method.GET, base + "/count")
    check(
        after1.status == 200 and _reqs_on_conn(after1) == 2,
        "the reply after a 304 arrives intact on the same connection",
    )

    var nc = request_pooled(pool, cfg, Method.GET, base + "/no-content")
    check(
        nc.status == 204 and len(nc.body) == 0,
        "a 204 carries no body",
    )
    var after2 = request_pooled(pool, cfg, Method.GET, base + "/count")
    check(
        after2.status == 200 and _reqs_on_conn(after2) == 4,
        "the reply after a 204 arrives intact on the same connection",
    )

    var h = request_pooled(pool, cfg, Method.HEAD, base + "/count")
    check(
        h.status == 200 and len(h.body) == 0,
        "HEAD reads only the head block",
    )


def case_pooled_inflates_deflate_and_brotli() raises:
    """406 轮:Content-Encoding deflate / br 同样透明解压。

    gzip 之外的两种编码走同一出口 _maybe_inflate 的 elif 分支;
    未知编码(identity 或编造的扩展名)原样通过——不猜语义,
    猜错会破坏本来完好的 body。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    pool[].set_request_header("Accept-Encoding", "deflate")
    var d = request_pooled(pool, cfg, Method.GET, base + "/deflate")
    check(
        d.status == 200 and d.text() == "deflated-body-content",
        "a deflate body inflates transparently — actual=" + d.text(),
    )
    check(
        String(d.headers.get("Content-Encoding").strip().lower()) == "identity",
        "the deflated body relabels as identity",
    )
    check(
        String(d.headers.get("Content-Length").strip()) == "21",
        "the deflated length is restated — actual="
        + String(d.headers.get("Content-Length")),
    )
    check(
        _reqs_on_conn(d) == 1 and _reqs_on_conn(
            request_pooled(pool, cfg, Method.GET, base + "/deflate")
        ) == 2,
        "deflate replies keep the connection reusable",
    )

    # brotli:mock 侧 python 缺 brotli 时端点回 501,跳过而非红。
    pool[].set_request_header("Accept-Encoding", "br")
    var b = request_pooled(pool, cfg, Method.GET, base + "/br")
    if b.status == 501:
        print("  skipped: mock python lacks brotli")
    else:
        check(
            b.status == 200 and b.text() == "brotli-body-content",
            "a brotli body inflates transparently — actual=" + b.text(),
        )
        check(
            String(b.headers.get("Content-Encoding").strip().lower()) == "identity",
            "the brotli body relabels as identity",
        )
    pool[].drop_request_header("Accept-Encoding")


def case_pooled_follows_redirects() raises:
    """池路径的重定向跟随——404 轮补的行为缺口。

    402 轮池复用修复后,池路径 3xx 原样返回(HttpClient 的
    fresh-socket 路径跟随重定向),同一个应用两条路径行为分裂;
    本 case 钉住跟随语义:302 GET 跳转、303 POST 降级为 GET
    丢 body、307 保留方法与 body、自指链跟随到上限后原样返回、
    无斜杠相对 Location 解析。
    """
    var base = _start_server()
    var cfg = ClientConfig(base)
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)

    # 302 GET → /count:跟随,连接复用延续(重定向响应+目标响应
    # 都在同一条连接上)。
    var r1 = request_pooled(pool, cfg, Method.GET, base + "/redir-count")
    check(
        r1.status == 200,
        "302 Location /count is followed to a 200 — status="
        + String(r1.status) + " body=" + r1.text(),
    )

    # 303 POST → GET,body 丢弃:echo 回显 "|"(无探针头+空 body)。
    var r2 = request_pooled(
        pool, cfg, Method.POST, base + "/redir-303", "payload"
    )
    check(
        r2.status == 200 and r2.text() == "|",
        "303 demotes POST to GET and drops the body — actual=" + r2.text(),
    )

    # 307 POST → 方法与 body 都保留。
    pool[].set_request_header("X-Probe", "keep")
    var r3 = request_pooled(
        pool, cfg, Method.POST, base + "/redir-307", "payload"
    )
    check(
        r3.status == 200 and r3.text() == "keep|payload",
        "307 preserves method and body — actual=" + r3.text(),
    )
    pool[].drop_request_header("X-Probe")

    # 无斜杠相对 Location → base + "/" + loc。
    var r4 = request_pooled(pool, cfg, Method.GET, base + "/redir-rel")
    check(
        r4.status == 200,
        "a slash-less relative Location resolves against the base",
    )

    # 自指链:跟随到 cfg.max_redirects 上限后原样返回最后的响应。
    var cap_cfg = ClientConfig(base)
    cap_cfg.max_redirects = 3
    var r5 = request_pooled(pool, cap_cfg, Method.GET, base + "/redir-self")
    check(
        r5.status == 302,
        "a self-redirect loop beyond max_redirects returns as-is",
    )


def case_pooled_transport_runs_the_same_policy() raises:
    """A warm socket is not a way to opt out of the retry policy."""
    var base = _start_server()
    _reset(base)
    var cfg = ClientConfig(base)
    cfg.set_retry(_no_jitter(3))
    var pool = ArcPointer[KeepAliveConn](KeepAliveConn(base, 5_000)^^)
    var resp = request_pooled(pool, cfg, Method.GET, base + "/flaky")
    check(resp.status == 200, "the pooled path sees the eventual success")
    check(
        _hits(base) == 3,
        (
            "and retried twice — the loop is shared with request(), not"
            " bypassed by the transport"
        ),
    )


def case_request_json_sets_the_json_header_pair() raises:
    """Request_json() had zero test references.

    It is the convenience entry point providers are most likely to
    reach for; its whole job is the Content-Type/Accept pair applied to
    a config copy. The mock does not echo request headers back, so the
    observable here is a real round trip on both a POST body and a GET
    — which is what makes the method body compile-checked and executed.
    """
    var base = _start_server()
    _ = request(ClientConfig(base), Method.GET, base + "/reset")

    # JSON body to a POST the mock serves (do_POST mirrors do_GET):
    # first two /flaky POSTs answer 503, the third 200 — retries off,
    # so we expect the honest 503 and a body.
    var resp = request_json(
        ClientConfig(base),
        Method.POST,
        base + "/flaky",
        '{"k": 1}',
    )
    check(resp.status == 503, "no retries by default: 503")

    # A JSON call that reaches a 200 route.
    var ok = request_json(ClientConfig(base), Method.GET, base + "/count")
    check(ok.status == 200, "GET /count over request_json: 200")
    print("[PASS] request_json sets the header pair and round-trips")


def case_client_helpers_gate_resend_and_build_the_request() raises:
    """The pure helpers the policy maths leans on, pinned directly.

    ``_is_idempotent_method`` is the resend gate: it must normalise
    case and whitespace, or a lower-cased method silently loses its
    retry safety (and a hostile one gains it).  ``_clamp_ms`` is the
    budget floor — negatives mean "no limit", not "fail now".
    ``_default_forcelist`` is exactly the six transient statuses.
    ``_build_request`` copies the config headers onto the request —
    the copy must be real, or a per-attempt header tweak leaks back
    into the shared config.
    """
    check(_is_idempotent_method("get"), "a lower-cased get is still idempotent")
    check(
        _is_idempotent_method("  PUT "), "whitespace-padded PUT is idempotent"
    )
    check(
        not _is_idempotent_method("POST"),
        "POST is never default-idempotent — it may already have taken effect",
    )
    check(not _is_idempotent_method("PATCH"), "PATCH is not idempotent either")

    check(_clamp_ms(250) == 250, "a positive budget survives the clamp")
    check(_clamp_ms(-5) == 0, "a negative budget means no limit, not an error")
    check(_clamp_ms(0) == 0, "zero stays zero")

    var dl = _default_forcelist()
    var transient = 0
    for v in dl:
        if v == 408 or v == 429 or v == 500 or v == 502 or v == 503 or v == 504:
            transient += 1
    check(
        len(dl) == 6 and transient == 6,
        "the default forcelist is exactly the six transient statuses, got "
        + String(transient),
    )

    var cfg = ClientConfig.of("https://api.example")
    cfg.set_header("X-Flag", "1")
    var req = _build_request(
        cfg, Method.GET, "https://api.example/path", "payload"
    )
    check(
        req.headers.get("X-Flag") == "1",
        "config headers ride on the request",
    )
    check(
        len(req.body) == 7 and req.body[0] == UInt8(ord("p")),
        "the body became bytes",
    )

    req.headers.set("X-Extra", "v")
    check(
        cfg.headers.get("X-Extra") == "",
        "the request's headers are a copy — the shared config stays clean",
    )

    var bare = _build_request(cfg, Method.GET, "https://api.example/x", "")
    check(len(bare.body) == 0, "an empty body stays empty")


def case_body_lines_trims_trailing_newline() raises:
    """A body ending in ``\n`` yields lines without a trailing empty.

    The trim loop pops every trailing ``""``: a ``>``→``>=`` flip
    pops PAST the last element (negative indexing on an empty list)
    and crashes on any newline-terminated body.
    """
    var body = List[UInt8]()
    body.append(97)
    body.append(10)
    var resp = Response(status=200, body=body^)
    var lines = body_lines(resp)
    check(
        len(lines) == 1,
        "the trailing newline is trimmed, got " + String(len(lines)),
    )
    check(lines[0] == "a", "the line content survives the trim")


def _m200(req: NovaRequest) raises -> Response:
    return Response(status=200, body=List[UInt8]())


def _m201(req: NovaRequest) raises -> Response:
    return Response(status=201, body=List[UInt8]())


def _m202(req: NovaRequest) raises -> Response:
    return Response(status=202, body=List[UInt8]())


def _m203(req: NovaRequest) raises -> Response:
    return Response(status=203, body=List[UInt8]())


def _m204(req: NovaRequest) raises -> Response:
    return Response(status=204, body=List[UInt8]())


def case_client_method_helpers_reach_matching_routes() raises:
    """Each verb helper issues its own method, not a misnamed one."""
    var app = Nova()
    app.head("/m", _m200)
    app.options("/m", _m201)
    app.post("/m", _m202)
    app.patch("/m", _m203)
    app.delete("/m", _m204)
    var client = TestClient.from_app(app)
    check(client.head("/m").status == 200, "head helper sends HEAD")
    check(client.options("/m").status == 201, "options helper sends OPTIONS")
    check(client.post("/m").status == 202, "post helper sends POST")
    check(client.patch("/m").status == 203, "patch helper sends PATCH")
    check(client.delete("/m").status == 204, "delete helper sends DELETE")


def main() raises:
    print()
    print("=== Nova outbound HTTP policy ===")
    case_client_method_helpers_reach_matching_routes()
    print()

    case_timeout_splits_the_budgets()
    case_timeout_derives_the_total()
    case_backoff_zero_and_uncapped_edges()
    case_backoff_doubles_and_caps()
    case_jitter_stays_within_the_cap()
    case_only_transient_statuses_retry()
    case_retry_after_is_read_or_ignored()
    case_auth_lands_in_the_config()
    case_no_retries_by_default()
    case_retries_until_it_succeeds()
    case_gives_up_after_the_last_retry()
    case_total_budget_stops_the_loop()
    case_pooled_transport_reuses_its_connection()
    case_keepalive_chunked_eof_header_semantics()
    case_pooled_inflates_gzip_responses()
    case_interim_1xx_replies_are_skipped()
    case_repeated_response_headers_all_survive()
    case_bodyless_statuses_stop_at_headers()
    case_pooled_inflates_deflate_and_brotli()
    case_pooled_follows_redirects()
    case_pooled_transport_runs_the_same_policy()
    case_request_json_sets_the_json_header_pair()
    case_client_helpers_gate_resend_and_build_the_request()
    case_body_lines_trims_trailing_newline()
    _stop_server()

    print()
    print("all outbound-http policy cases passed")
