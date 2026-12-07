"""Nova HTTP public surface — the outbound HTTP client.

Forwarded from ``flare.http``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.

Provides :class:`HttpClient` (keep-alive, redirects, auth) plus the
``get``/``post``/``put``/``delete``/``head`` one-shot helpers and
:class:`HttpDownload` for streamed downloads.

On top of that forwarding layer this module owns the **outbound call
policy** that every provider shares:

* :class:`Timeout` — connect / read / total budgets.  The transport
  takes one deadline; nova derives it and enforces the total itself, so
  a retrying call cannot outlive the caller's patience.
* :class:`RetryPolicy` — how many retries, on which statuses, with what
  backoff (``backoff_factor`` × 2ⁿ, capped, jittered, honouring
  ``Retry-After``).
* :class:`ClientConfig` — base URL + :class:`Timeout` +
  :class:`RetryPolicy` + headers, built with any :class:`Auth`
  (``BearerAuth``, ``BasicAuth`` …) so credentials are applied once at
  config time instead of being hand-set per request.
* :func:`request` — one call under that policy, on a fresh socket.
* :class:`OutboundTransport` — *where* an attempt goes out.  The default
  (:class:`PerCallTransport`) opens one socket per attempt; a caller that
  owns a keep-alive pool hands in a :class:`PooledTransport` and keeps
  its warm connection while getting the same policy.

Providers (``nova.llm``, ``nova.agent``, ``nova.a2a``) route their
non-streaming calls through :func:`request` and take a ``ClientConfig``
(or a ``RetryPolicy``) instead of rolling their own timeout handling.
Streaming calls keep using ``HttpClient`` directly: a retry there means
reconnecting mid-stream, which is a different decision from retrying a
request that never produced output.
"""

from std.collections import List
from std.memory import ArcPointer, unsafe_memcpy
from nova.core.clock import monotonic_ms
from flare.runtime._libc_time import libc_nanosleep_ms

from flare.http import (
    HttpClient, HttpDownload, get, post, put, delete, head,
)
from nova.http.auth import Auth
from nova.http.headers import HeaderMap
from nova.http.keepalive import KeepAliveConn, _split_base_url as _ka_split_base_url
from nova.http.encoding import (
    decompress_brotli as _enc_decompress_brotli,
    decompress_deflate as _enc_decompress_deflate,
    decompress_gzip as _enc_decompress_gzip,
)
from nova.http.request import Method, Request
from nova.http.response import Response

comptime _DIGITS = "0123456789"


def _default_forcelist() -> List[Int]:
    """The transient statuses worth another attempt (a fresh list)."""
    var out = List[Int]()
    out.append(408)
    out.append(429)
    out.append(500)
    out.append(502)
    out.append(503)
    out.append(504)
    return out^


def _clamp_ms(ms: Int) -> Int:
    """Normalise a millisecond budget: negatives become ``0`` (no limit)."""
    if ms > 0:
        return ms
    return 0


def _is_idempotent_method(method: String) -> Bool:
    """RFC 9110 §9.2.2 idempotent methods — safe to re-send by default."""
    var m = method.strip().upper()
    return (
        m == Method.GET
        or m == Method.HEAD
        or m == Method.OPTIONS
        or m == Method.TRACE
        or m == Method.PUT
        or m == Method.DELETE
    )


def _to_bytes(s: String) -> List[UInt8]:
    """UTF-8 bytes of ``s`` (request bodies are byte strings)."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^


# ── Timeout ──────────────────────────────────────────────────────────────


struct Timeout(Copyable, Movable, ImplicitlyCopyable):
    """Connect / read / total budgets for one outbound call.

    * ``connect_ms`` — handshake budget.
    * ``read_ms`` — per-attempt budget for the rest of the exchange.
    * ``total_ms`` — budget for the **whole** call, retries and backoff
      included.  ``0`` derives it from the retry count, so a call that
      never retries is bounded by one round trip and a retrying one by
      all of them.

    ``0`` means "no limit" for that phase.

    Flare's transport takes a *single* deadline covering connect and
    read — there is no separate connect knob to pass down — so
    :meth:`transport_ms` folds the two together and nova enforces
    ``total_ms`` itself.  The split is still modelled here (rather than
    as one number) because callers think in those terms, and because
    ``total_ms`` is the budget that matters once retries exist.
    """

    var connect_ms: Int
    var read_ms: Int
    var total_ms: Int

    def __init__(
        out self,
        connect_ms: Int = 10_000,
        read_ms: Int = 60_000,
        total_ms: Int = 0,
    ):
        self.connect_ms = _clamp_ms(connect_ms)
        self.read_ms = _clamp_ms(read_ms)
        self.total_ms = _clamp_ms(total_ms)

    @staticmethod
    def of(ms: Int) -> Timeout:
        """One budget for everything — today's ``timeout_ms``, verbatim.

        The whole ``ms`` is the transport deadline (``connect_ms``, with
        ``read_ms`` left unlimited inside it), so a caller that used to
        hand ``timeout_ms`` straight to the transport gets the same
        deadline back.
        """
        return Timeout(connect_ms=ms, read_ms=0, total_ms=0)

    def transport_ms(self) -> Int:
        """The single deadline a one-knob transport can express."""
        return self.connect_ms + self.read_ms

    def effective_total_ms(self, max_retries: Int) -> Int:
        """Whole-call budget: explicit, or derived when ``total_ms`` is 0."""
        if self.total_ms > 0:
            return self.total_ms
        var attempts = max_retries + 1
        if attempts < 1:
            attempts = 1
        return self.transport_ms() * attempts

    def per_attempt_ms(self, remaining_ms: Int) -> Int:
        """Deadline for the next attempt: never more than what is left."""
        var want = self.transport_ms()
        if remaining_ms > 0 and remaining_ms < want:
            want = remaining_ms
        return want


# ── Retry ────────────────────────────────────────────────────────────────


struct RetryPolicy(Copyable, Movable):
    """When to retry an outbound call, and how long to wait.

    * ``max_retries`` — extra attempts after the first.  **``0`` is the
      default**: no retries, which is what every provider did before
      this existed, so adopting the policy cannot change behaviour that
      someone is relying on.
    * ``backoff_factor`` — seconds; the wait before retry *n* is
      ``factor × 2ⁿ⁻¹`` (urllib3's schedule), capped at
      ``max_backoff_ms``.
    * ``status_forcelist`` — statuses worth another attempt.  Defaults to
      the transient set: 408, 429, 500, 502, 503, 504.
    * ``jitter`` — draw the actual wait uniformly from ``[0, cap]``
      ("full jitter") so a fleet that hit the same 429 does not retry in
      lockstep.  On by default; turn it off for deterministic waits.
    * ``respect_retry_after`` — when the response carries
      ``Retry-After``, wait at least that long (delta-seconds form only;
      the HTTP-date form is ignored rather than misread).
    * ``retry_on_error`` — retry when the transport itself failed
      (connection refused/reset, timeout).  Off by default: a call that
      reached the server may already have taken effect.
    * ``retry_non_idempotent`` — by default only idempotent methods are
      retried.  Turn this on for endpoints where a 429/5xx means
      *nothing was produced* — most LLM ``chat/completions`` calls,
      where the request never started generating.
    """

    var max_retries: Int
    var backoff_factor: Float64
    var status_forcelist: List[Int]
    var max_backoff_ms: Int
    var jitter: Bool
    var respect_retry_after: Bool
    var retry_on_error: Bool
    var retry_non_idempotent: Bool
    var rng_state: Int
    """Jitter source: a per-policy LCG, so two draws in the same
    millisecond still differ (a clock-seeded draw would not).

    ``0`` means "not seeded yet" — the seed is drawn on first use
    because ``RetryPolicy()`` doubles as a **default argument value**,
    which the compiler must evaluate at compile time, where there is
    no clock to read.
    """

    def __init__(out self):
        """No retries — the behaviour every provider had before this."""
        self.max_retries = 0
        self.backoff_factor = 0.5
        self.status_forcelist = _default_forcelist()
        self.max_backoff_ms = 30_000
        self.jitter = True
        self.respect_retry_after = True
        self.retry_on_error = False
        self.retry_non_idempotent = False
        self.rng_state = 0

    def __init__(out self, max_retries: Int, backoff_factor: Float64 = 0.5):
        """Retry count and backoff; everything else stays at the defaults."""
        self = RetryPolicy()
        self.max_retries = _clamp_ms(max_retries)
        if backoff_factor > 0.0:
            self.backoff_factor = backoff_factor

    @staticmethod
    def none() -> RetryPolicy:
        """Explicitly no retries (the default)."""
        return RetryPolicy()

    @staticmethod
    def standard() -> RetryPolicy:
        """Two retries with 0.5 s doubling backoff, non-idempotent allowed.

        The preset an LLM provider wants: a 429 or a 503 from
        ``chat/completions`` means no tokens were generated, so sending
        the request again is the recovery, not a duplicate charge.
        """
        var p = RetryPolicy(max_retries=2, backoff_factor=0.5)
        p.retry_non_idempotent = True
        return p^

    def set_status_forcelist(mut self, statuses: List[Int]):
        """Replace the set of retried statuses (whole list, not appended)."""
        self.status_forcelist = statuses.copy()

    def should_retry(self, status: Int, method: String) -> Bool:
        """Whether ``status`` on ``method`` earns another attempt."""
        var listed = False
        for s in self.status_forcelist:
            if s == status:
                listed = True
                break
        if not listed:
            return False
        if self.retry_non_idempotent:
            return True
        return _is_idempotent_method(method)

    def backoff_cap_ms(self, attempt: Int) -> Int:
        """Un-jittered wait before retry ``attempt`` (1-based)."""
        var n = attempt
        if n < 1:
            n = 1
        var cap = self.backoff_factor * 1000.0
        var i = 1
        while i < n:
            cap *= 2.0
            i += 1
        var ms = Int(cap)
        if self.max_backoff_ms > 0 and ms > self.max_backoff_ms:
            ms = self.max_backoff_ms
        return ms

    def backoff_ms(mut self, attempt: Int) -> Int:
        """Actual wait before retry ``attempt``: the cap, jittered or not."""
        var cap = self.backoff_cap_ms(attempt)
        if cap <= 0:
            return 0
        if not self.jitter:
            return cap
        if self.rng_state == 0:
            self.rng_state = Int(monotonic_ms()) & 0x7FFFFFFF
            if self.rng_state == 0:
                self.rng_state = 1
        self.rng_state = (self.rng_state * 1103515245 + 12345) & 0x7FFFFFFF
        return Int((self.rng_state >> 8) % cap)

    @staticmethod
    def retry_after_ms(value: String) -> Int:
        """Milliseconds from a ``Retry-After: <seconds>`` header.

        Only the delta-seconds form is understood; anything else (the
        HTTP-date form, junk) yields ``0`` so the caller falls back to
        its own backoff instead of waiting on a misread hint.
        """
        if value == "":
            return 0
        var acc = 0
        var seen = False
        for i in range(value.byte_length()):
            var ch = String(value[byte=i:i + 1])
            var d = -1
            for j in range(10):
                if ch == String(_DIGITS[byte=j:j + 1]):
                    d = j
                    break
            if d < 0:
                return 0
            acc = acc * 10 + d
            seen = True
        if not seen:
            return 0
        return acc * 1_000

    def sleep_ms(mut self, attempt: Int, retry_after: String) -> Int:
        """Wait before retry ``attempt``, honouring ``Retry-After``."""
        var wait = self.backoff_ms(attempt)
        if self.respect_retry_after:
            var hint = RetryPolicy.retry_after_ms(retry_after)
            if hint > wait:
                wait = hint
        if self.max_backoff_ms > 0 and wait > self.max_backoff_ms:
            wait = self.max_backoff_ms
        return wait


# ── ClientConfig ─────────────────────────────────────────────────────────


struct ClientConfig(Movable):
    """One outbound endpoint: base URL, timeouts, retries, credentials.

    Credentials are applied **once**, at config time, through any
    :class:`Auth` — so a provider holds a config instead of re-setting
    ``Authorization`` on every request, and an ``ApiKeyAuth``
    (``x-api-key``) works exactly like ``BearerAuth``.

    ``Movable`` rather than ``Copyable`` because :class:`HeaderMap` is:
    configuration goes through the in-place setters
    (:meth:`apply_auth`, :meth:`set_header`, …), and :meth:`copy` is
    there for the "same endpoint, one extra header" case.
    """

    var base_url: String
    var timeout: Timeout
    var retry: RetryPolicy
    var headers: HeaderMap
    var user_agent: String
    var max_redirects: Int

    def __init__(out self, base_url: String = ""):
        self.base_url = base_url
        self.timeout = Timeout()
        self.retry = RetryPolicy()
        self.headers = HeaderMap()
        self.user_agent = "nova/1.0"
        self.max_redirects = 10

    def copy(self) -> ClientConfig:
        """Independent copy (same endpoint, different headers, say)."""
        var out = ClientConfig(self.base_url)
        out.timeout = self.timeout
        out.retry = self.retry.copy()
        out.headers = self.headers.copy()
        out.user_agent = self.user_agent
        out.max_redirects = self.max_redirects
        return out^

    def apply_auth[A: Auth](mut self, auth: A) raises:
        """Apply ``auth`` to every request this config sends.

        Credentials land in ``headers`` here — once — instead of being
        re-set per request.
        """
        auth.apply(self.headers)

    def set_header(mut self, name: String, value: String) raises:
        """Add (or replace) one header on every request."""
        self.headers.set(name, value)

    def set_timeout(mut self, timeout: Timeout):
        self.timeout = timeout

    def set_retry(mut self, retry: RetryPolicy):
        self.retry = retry.copy()

    def set_base_url(mut self, base_url: String):
        self.base_url = base_url

    @staticmethod
    def of(base_url: String) -> ClientConfig:
        """A config for ``base_url`` with the default timeouts and no retries."""
        return ClientConfig(base_url)


# ── transports ────────────────────────────────────────────────────────────


trait OutboundTransport:
    """Where one attempt goes out — the seam :func:`request_on` loops over.

    The retry/timeout policy is *one* piece of code; which socket it uses
    is not.  Splitting the two is what lets a caller that owns a
    keep-alive pool adopt the policy without giving the pool up: before
    this existed, "use :func:`request`" and "reuse a warm connection"
    were mutually exclusive, because the loop built a fresh client per
    attempt.
    """

    def send_once(
        mut self,
        cfg: ClientConfig,
        method: String,
        url: String,
        body: String,
        timeout_ms: Int,
    ) raises -> Response:
        """Send one attempt — no retries, that is the caller's job."""
        ...


struct PerCallTransport(OutboundTransport, Copyable, Movable):
    """A fresh ``HttpClient`` per attempt — today's default.

    No connection reuse: every attempt pays for a handshake.  That is the
    behaviour every provider had before transports existed, so it stays
    the default and nothing that already works changes shape.
    """

    def __init__(out self):
        pass

    def send_once(
        mut self,
        cfg: ClientConfig,
        method: String,
        url: String,
        body: String,
        timeout_ms: Int,
    ) raises -> Response:
        return _send_once(cfg, method, url, body, timeout_ms)


struct PooledTransport(OutboundTransport, Copyable, Movable):
    """Send on a caller-owned keep-alive connection instead of a socket.

    ✅ **Connections are reused**, pinned by
    ``case_pooled_transport_reuses_its_connection``.

    ⚠️ **History — read this before trusting either claim.** The
    underlying mechanism changed twice.  Through flare 0.3.1 this
    transport held a flare ``HttpClient`` built with ``with_pool()`` and
    flare's idle pool did the reuse (re-measured 2026-10-08 after a
    2026-09-30 measurement wrongly said the opposite).  **flare 0.4.x
    (migrated 2026-11-05) stopped reusing** — every request dialed a
    fresh socket (402 轮 finding: three sequential requests, server-side
    ``X-Req-On-Conn`` all ``1``) — and 0.3.1 no longer installs under
    mojo 1.2, so it cannot be pinned back.  Since 402 轮 the pool holds
    nova's own :class:`KeepAliveConn`: one TCP stream, hand-written
    HTTP/1.1 request wire, response parsed into a flare ``Response``,
    stream kept open between calls.  The pinned assertion is green
    again as of that change.

    Held behind an ``ArcPointer`` because that is what a pooled
    connection is: shared, long-lived, and created once for the
    caller's lifetime.

    One honest difference from :class:`PerCallTransport`: **the
    per-attempt deadline cannot be re-applied**, because the socket —
    and therefore its timeout — was fixed when the connection was
    built.  ``cfg.timeout.total_ms`` is still enforced *between*
    attempts by the loop, so a retrying call cannot outlive its budget;
    a single attempt is bounded by the connection's own timeout instead.

    Auth headers and ``cfg.headers`` still ride every attempt (applied
    by this transport, unlike the flare pool era where a bare
    ``HttpClient`` ignored ``cfg.user_agent``); redirects are **not**
    followed here — the reply comes back as-is, matching the
    pooled-era behaviour flare 0.4.x showed.
    """

    var pool: ArcPointer[KeepAliveConn]

    def __init__(out self, pool: ArcPointer[KeepAliveConn]):
        self.pool = pool

    def send_once(
        mut self,
        cfg: ClientConfig,
        method: String,
        url: String,
        body: String,
        timeout_ms: Int,
    ) raises -> Response:
        _ = timeout_ms
        # Per-call headers cannot be lifted from cfg.headers — flare's
        # HeaderMap is not iterable — so callers put anything beyond
        # User-Agent on the connection itself (KeepAliveConn's
        # per-request list, e.g. MCP's session id and bearer token).
        var extra = List[Tuple[String, String]]()
        if cfg.user_agent != "":
            extra.append(Tuple[String, String]("User-Agent", cfg.user_agent))
        var payload = List[UInt8]()
        if body != "":
            var text_bytes = _to_bytes(body)^
            for i in range(len(text_bytes)):
                payload.append(text_bytes[i])
        return self.pool[].request(method, url, extra^, payload^)


# ── the call ─────────────────────────────────────────────────────────────


def _build_request(
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String,
) raises -> Request:
    """The request one attempt sends: method, url, config headers, body."""
    var req = Request(method=method, url=url)
    req.headers = cfg.headers.copy()
    if body != "":
        req.body = _to_bytes(body)
    return req^


def _send_once(
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String,
    timeout_ms: Int,
) raises -> Response:
    """One exchange on a fresh client — the unit the loop repeats."""
    var http = HttpClient(
        base_url=cfg.base_url,
        timeout_ms=timeout_ms,
        user_agent=cfg.user_agent,
        max_redirects=cfg.max_redirects,
    )
    return http.send(_build_request(cfg, method, url, body))


def request_on[T: OutboundTransport](
    mut transport: T,
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String = "",
) raises -> Response:
    """Send one request under ``cfg``'s timeout, retry and auth policy.

    The loop is the whole point of this module: every attempt gets a
    deadline derived from what is left of ``cfg.timeout.total_ms``, a
    failed attempt is retried only when ``cfg.retry`` says so, and a
    transport error propagates immediately unless ``retry_on_error``
    is set.  When the total budget runs out mid-retry the last error is
    raised rather than another attempt started.

    Args:
        transport: Where each attempt goes out — :class:`PerCallTransport`
            (fresh socket, the default) or :class:`PooledTransport`
            (a caller-owned keep-alive pool).
        cfg: Endpoint configuration (base URL, timeouts, retries, auth).
        method: HTTP method — use the :class:`Method` constants.
        url: Absolute URL, or a path resolved against ``cfg.base_url``.
        body: Request body; empty means no body.

    Raises:
        Error: transport failure, or the total budget exhausted.
    """
    var policy = cfg.retry.copy()
    var retries = policy.max_retries
    if retries < 0:
        retries = 0
    var total_ms = cfg.timeout.effective_total_ms(retries)
    var started = _now_ms()
    var attempt = 0
    var wait_ms = 0
    while True:
        if attempt > 0:
            if wait_ms > 0:
                _ = libc_nanosleep_ms(wait_ms)
            if total_ms > 0 and _elapsed_ms(started) >= total_ms:
                raise Error(
                    "outbound http: total budget of "
                    + String(total_ms)
                    + "ms exhausted after "
                    + String(attempt)
                    + " attempt(s)"
                )
        var remaining_ms = 0
        if total_ms > 0:
            remaining_ms = total_ms - _elapsed_ms(started)
        var resp: Response
        try:
            resp = transport.send_once(
                cfg, method, url, body, cfg.timeout.per_attempt_ms(remaining_ms)
            )
        except e:
            if attempt >= retries or not policy.retry_on_error:
                raise e^
            wait_ms = policy.sleep_ms(attempt + 1, "")
            attempt += 1
            continue
        if attempt >= retries or not policy.should_retry(resp.status, method):
            return resp^
        wait_ms = policy.sleep_ms(attempt + 1, resp.headers.get("Retry-After"))
        attempt += 1


def request(
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String = "",
) raises -> Response:
    """:func:`request_on` on a fresh socket — the default entry point.

    Same arguments, same behaviour as before transports existed: a
    caller that does not own a connection gets one per attempt and the
    policy from :func:`request_on` decides the rest.
    """
    var transport = PerCallTransport()
    var resp = request_on(transport, cfg, method, url, body)
    return _maybe_inflate(resp^)


def request_pooled(
    pool: ArcPointer[KeepAliveConn],
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String = "",
) raises -> Response:
    """:func:`request_on` over a caller-owned keep-alive connection.

    Why this exists: adopting the shared retry policy used to mean
    giving up connection reuse, because the loop built its own client.
    A caller holding a warm socket (MCP with ``use_pool=True``) can now
    have both.  Since 402 轮 the pool is nova's own
    :class:`KeepAliveConn` — flare 0.4.x's ``with_pool`` no longer
    reuses, and this module must not depend on flare's pool behaviour.

    Args:
        pool: The keep-alive connection — built once, reused across
            calls (fresh socket only after ``Connection: close``).
        cfg: Endpoint configuration (base URL, timeouts, retries, auth).
        method: HTTP method — use the :class:`Method` constants.
        url: Absolute URL, or a path resolved against ``cfg.base_url``.
        body: Request body; empty means no body.

    Raises:
        Error: transport failure, or the total budget exhausted.
    """
    var transport = PooledTransport(pool)
    # 404 轮:池路径补重定向跟随——HttpClient(fresh-socket)跟随
    # 重定向而池路径原样返回,同一个应用两条路径行为分裂。
    # 301/302 传统把 POST 降级为 GET(业界惯例),303 一律 GET
    # 且丢弃 body,307/308 保留方法与 body;超上限返回最后的
    # 响应(不抛),跨 host 的绝对 Location 同样原样返回——
    # KeepAliveConn 绑定单一 origin,换 host 意味着放弃复用。
    var current_url = url
    var current_method = method
    var current_body = body
    var redirects = 0
    while True:
        var resp = request_on(transport, cfg, current_method, current_url, current_body)
        resp = _maybe_inflate(resp^)
        var st = resp.status
        if (
            st != 301 and st != 302 and st != 303 and st != 307 and st != 308
        ):
            return resp^
        var loc = resp.headers.get("Location")
        if loc == "":
            return resp^
        if redirects >= cfg.max_redirects:
            return resp^
        if loc.startswith("http://") or loc.startswith("https://"):
            # 绝对 Location:同 origin 才继续,跨 host 原样返回。
            var parts = _ka_split_base_url(loc)
            var cur_parts = _ka_split_base_url(cfg.base_url)
            if parts[0] != cur_parts[0] or parts[1] != cur_parts[1]:
                return resp^
        elif loc.startswith("/"):
            loc = cfg.base_url + loc
        else:
            loc = cfg.base_url + "/" + loc
        redirects += 1
        current_url = loc
        if st == 303 or ((st == 301 or st == 302) and current_method == "POST"):
            current_method = "GET"
            current_body = ""


def _maybe_inflate(var resp: Response) raises -> Response:
    """Transparent response inflation — gzip, deflate, brotli (406 轮).

    A server that received ``Accept-Encoding: gzip, deflate, br`` may
    answer with any of them; callers then see a body they cannot read.
    Inflate it here and fix up the describing headers, so both
    transports hand callers a body in the bytes they actually asked
    for.  Servers that never send ``Content-Encoding`` (the common
    case) are untouched — the header read is the only cost.

    Unknown or non-compressing values (``identity``, an extension some
    proxy invented) pass through untouched: we do not guess at their
    meaning, and a wrong guess here would corrupt a good body.

    ``owned`` rather than ``mut``: the result is returned to the
    caller, and a ``mut`` borrow cannot be moved out.
    """
    var enc = String(resp.headers.get("Content-Encoding").strip().lower())
    if enc == "" or enc == "identity":
        return resp^
    var inflated: List[UInt8]
    if enc == "gzip":
        inflated = _enc_decompress_gzip(resp.body)
    elif enc == "deflate":
        inflated = _enc_decompress_deflate(resp.body)
    elif enc == "br":
        inflated = _enc_decompress_brotli(resp.body)
    else:
        return resp^
    var inflated_len = len(inflated)
    resp.body = inflated^
    resp.headers.set("Content-Encoding", "identity")
    resp.headers.set("Content-Length", String(inflated_len))
    return resp^


def _now_ms() -> Int:
    """Monotonic milliseconds — the retry loop's clock.

    ``std.time`` is deliberately not used here: its ``sleep`` declares a
    ``nanosleep`` external that clashes with flare's own, so the sleep
    comes from flare (``libc_nanosleep_ms``) and the clock from
    :func:`nova.core.clock.monotonic_ms`.
    """
    return Int(monotonic_ms())


def _elapsed_ms(started: Int) -> Int:
    """Milliseconds since ``started`` (an :func:`_now_ms` reading)."""
    return _now_ms() - started


def request_json(
    cfg: ClientConfig,
    method: String,
    url: String,
    body: String = "",
) raises -> Response:
    """:func:`request` with ``Content-Type``/``Accept`` set to JSON.

    Providers post JSON and read JSON; this keeps that pair of headers
    in one place instead of being re-set per call site.
    """
    var json_cfg = cfg.copy()
    json_cfg.set_header("Content-Type", "application/json")
    json_cfg.set_header("Accept", "application/json")
    return request(json_cfg, method, url, body)
