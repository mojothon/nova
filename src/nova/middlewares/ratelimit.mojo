"""RateLimitMiddleware — token-bucket rate limiting for Nova.

Implements a token bucket shared across worker processes via atomic
heap cells: ``rate`` is how fast tokens come back (per second),
``burst`` is how many may be spent back to back.  When the bucket is
empty, requests receive ``429 Too Many Requests`` with a ``Retry-After``
header.

Usage::

    # 100 requests/second, 20 of them back to back
    var rl = RateLimitMiddleware(rate=100, burst=20)
    app.add_middleware(rl.install())

    # One bucket per client address — opt-in, and the buckets live in a
    # fixed table (see ``STRIPES``), so more distinct clients than
    # stripes means some of them share one
    var rl = RateLimitMiddleware(rate=10, burst=5, per_client=True)
    app.add_middleware(rl.install()^)
"""

from nova.http import Response
from std.atomic import Atomic, Ordering
from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.time import perf_counter_ns

from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler, Pipeline
from nova.http.problem import PROBLEM_CONTENT_TYPE, problem
from nova.middlewares.configs import RateLimitConfig, middleware_config_rate_limit


comptime DEFAULT_RATE_LIMIT_MESSAGE = (
    '{"type":"about:blank","title":"Too Many Requests","status":429}'
)
"""Default 429 body: a problem document, like every other default error.

Spelled out rather than ``problem(429).to_json()`` because ``problem``
is ``raises`` and a ``comptime`` alias has to be computable without one.
``_rate_limited_response`` compares against it to decide whether the
body it is sending is a problem document (and so what Content-Type to
claim); a custom ``message`` is the user's own body and is plain JSON.
"""


# ── Shared atomic cell helpers ──────────────────────────────────────────────

def _alloc_cell(n: Int) -> Int:
    """Allocate *n*-slot zeroed Int cell; return its address.

    Leaked on purpose: middleware structs are ``Copyable`` and copies
    share the address, so freeing would double-free across workers.
    One small cell per middleware instance is a bounded leak.
    """
    var p = unsafe_alloc[Int](n)
    for i in range(n):
        p.unsafe_offset(i).unsafe_write(0)
    return Int(p)


@always_inline
def _cell_load_i64(addr: Int, slot: Int) -> Int64:
    """Atomic acquire-load from cell slot."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    return Atomic[DType.int64].load[ordering=Ordering.ACQUIRE](s)


@always_inline
def _cell_store_i64(addr: Int, slot: Int, v: Int64):
    """Atomic release-store to cell slot."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    Atomic[DType.int64].store[ordering=Ordering.RELEASE](s, v)


@always_inline
def _cell_fetch_add_i64(addr: Int, slot: Int, delta: Int64) -> Int64:
    """Atomic fetch-add on cell slot. Returns the old value."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    return Atomic[DType.int64].fetch_add[ordering=Ordering.RELAXED](s, delta)


@always_inline
def _cell_cas_i64(addr: Int, slot: Int, mut expected: Int64, desired: Int64) -> Bool:
    """Compare-and-swap a cell slot; ``expected`` takes the value seen."""
    var p = Pointer[Int, MutUntrackedOrigin](unsafe_from_address=addr)
    var s = p.unsafe_offset(slot).unsafe_bitcast[Scalar[DType.int64]]()
    return Atomic[DType.int64].compare_exchange[
        success_ordering=Ordering.ACQUIRE_RELEASE,
        failure_ordering=Ordering.ACQUIRE,
    ](s, expected, desired)


# ── Bucket layout ───────────────────────────────────────────────────────────

comptime TOKEN_ONE = 1_000_000_000
"""One token, on the nanosecond scale the bucket counts in.

Counting tokens in nanoseconds makes the refill a plain multiply —
``elapsed_ns * rate`` — with no division and no float in the request
path.
"""

comptime STRIPES = 1024
"""Buckets the table holds.  Fixed: no lock, no growth, no eviction pass.

1024 buckets × 3 cells × 8 B = 24 KiB, allocated once in ``install()`` —
nothing on the request path scales with this number.

It used to be 64. Past ~64 concurrently active clients, a newcomer found
every probe taken and was handed the base slot, evicting its tenant — and
an eviction *restocks* the bucket, so both clients got a full quota back
instead of the one they had just spent. Per-client limiting quietly
stopped limiting. 1024 does not remove that ceiling (a fixed table always
has one), it moves it past the client count one worker realistically
sees. Counting per API key or per tenant across workers still belongs in
Redis; see README「已知缺口」第 9 条.
"""

comptime PROBES = 4
"""How far to look for a client's bucket before the base slot is reused."""

comptime CAS_RETRIES = 4
"""Spend attempts before a request is refused as a loser of a race."""

comptime CELL_STRIDE = 3
"""Slots per bucket: owner, tokens, last refill stamp."""

comptime SLOT_OWNER = 0
comptime SLOT_TOKENS = 1
comptime SLOT_LAST = 2


@always_inline
def _bucket_full(burst: Int) -> Int64:
    """Capacity of a bucket, in token units."""
    return Int64(burst) * Int64(TOKEN_ONE)


@always_inline
def _bucket_slot(stripe: Int, slot: Int) -> Int:
    """Cell index of *slot* inside *stripe*."""
    return stripe * CELL_STRIDE + slot


def _fnv1a(key: String) -> Int64:
    """FNV-1a over the key's bytes — the same answer in every process."""
    var h = Int64(-3750763034362895579)
    var p = key.unsafe_ptr()
    for i in range(key.byte_length()):
        h = h ^ Int64(Int(p.unsafe_offset(i)[]))
        h = h * Int64(1099511628211)
    return h


def _client_hash(raw: String) -> Int64:
    """Hash of whatever identifies this client; never 0 (that means empty)."""
    var h = _fnv1a(raw)
    if h == 0:
        h = 1
    return h


# ── RateLimitMiddleware ──────────────────────────────────────────────────────

struct RateLimitMiddleware(Movable, Copyable):
    """Token-bucket rate limiter.

    Fields:
        rate: Tokens added per second — the sustained rate (default 100).
        burst: Bucket capacity, i.e. how many requests may arrive back
            to back (default 20).
        status_code: HTTP status for rate-limited responses (default 429).
        message: Body of the rate-limited response.
        per_client: Keep one bucket per client address instead of one
            bucket for everything (default False).  A header-keyed
            bucket is deliberately not on offer — middleware only sees
            the headers NovaRequest carries, which is a fixed list, so a
            header nobody grabbed would put every client in one bucket
            while looking configured.
    """

    var rate: Int
    var burst: Int
    var status_code: Int
    var message: String
    var per_client: Bool

    def __init__(out self):
        self.rate = 100
        self.burst = 20
        self.status_code = 429
        self.message = String(DEFAULT_RATE_LIMIT_MESSAGE)
        self.per_client = False

    def __init__(
        out self,
        rate: Int = 100,
        burst: Int = 20,
        status_code: Int = 429,
        message: String = String(DEFAULT_RATE_LIMIT_MESSAGE),
        per_client: Bool = False,
    ):
        self.rate = rate
        self.burst = burst
        self.status_code = status_code
        self.message = message
        self.per_client = per_client

    def install(mut self) raises -> MiddlewareHandler:
        """Allocate the atomic cells, store config, return ``MiddlewareHandler``.

        The cell address is stored in the config dict so the middleware
        function can find it at request time.  Only stripe 0 starts
        stocked: it is the bucket global mode spends from, and per-client
        mode stocks a stripe the first time it sees that client.
        """
        var cell_addr = _alloc_cell(STRIPES * CELL_STRIDE)
        _cell_store_i64(
            cell_addr, _bucket_slot(0, SLOT_TOKENS), _bucket_full(self.burst)
        )
        _cell_store_i64(cell_addr, _bucket_slot(0, SLOT_LAST), 0)

        var config = RateLimitConfig(
            self.rate,
            self.burst,
            self.status_code,
            self.message,
            self.per_client,
            cell_addr,
        )

        return MiddlewareHandler(
            _ratelimit_fn,
            middleware_config_rate_limit(config^),
            python_free=True,
        )


# ── The bucket itself ───────────────────────────────────────────────────────

def _take_token(
    cell_addr: Int, stripe: Int, now_ns: Int64, rate: Int, burst: Int
) -> Bool:
    """Spend one token from *stripe*'s bucket; ``False`` when it is empty.

    The bucket is refilled before it is read, capped at ``burst``, and
    spent with a compare-exchange — two racing requests cannot spend the
    same token, and a request that loses the race only ever sees a
    fresher bucket, never a staler one.

    ``rate`` is what makes this a rate limiter rather than a window
    counter: the tokens come back at ``rate`` per second, so a smaller
    ``rate`` refills the bucket more slowly and admits fewer requests in
    the same stretch of time.
    """
    var tokens_slot = _bucket_slot(stripe, SLOT_TOKENS)
    var last_slot = _bucket_slot(stripe, SLOT_LAST)
    var cap = _bucket_full(burst)

    for _ in range(CAS_RETRIES):
        var tokens = _cell_load_i64(cell_addr, tokens_slot)
        var last = _cell_load_i64(cell_addr, last_slot)
        var refill = Int64(0)
        if last != 0:
            refill = (now_ns - last) * Int64(rate)
            if refill < 0:
                refill = 0
        var avail = tokens + refill
        if avail > cap:
            avail = cap
        if avail < Int64(TOKEN_ONE):
            return False
        var expected = tokens
        if _cell_cas_i64(
            cell_addr, tokens_slot, expected, avail - Int64(TOKEN_ONE)
        ):
            _cell_store_i64(cell_addr, last_slot, now_ns)
            return True
    return False


def _stock(cell_addr: Int, stripe: Int, owner: Int64, now_ns: Int64, burst: Int):
    """Hand *stripe* to *owner* with a full bucket."""
    _cell_store_i64(cell_addr, _bucket_slot(stripe, SLOT_OWNER), owner)
    _cell_store_i64(
        cell_addr, _bucket_slot(stripe, SLOT_TOKENS), _bucket_full(burst)
    )
    _cell_store_i64(cell_addr, _bucket_slot(stripe, SLOT_LAST), now_ns)


def _bucket_for(cell_addr: Int, key: Int64, now_ns: Int64, burst: Int) -> Int:
    """Stripe owning *key*, stocked the first time it is seen.

    A fixed table with linear probing: the first slot the key hashes onto
    that is free — or already its own — becomes its bucket.  When every
    probe is held by somebody else, the base slot is restocked and handed
    over; the evicted client claims another stripe on its next request.
    That is the honest consequence of a table with no lock and no growth:
    more distinct clients than stripes means some of them share.
    """
    var base = Int(key % Int64(STRIPES))
    if base < 0:
        base = base + STRIPES
    for probe in range(PROBES):
        var stripe = base + probe
        if stripe >= STRIPES:
            stripe = stripe - STRIPES
        var owner = _cell_load_i64(cell_addr, _bucket_slot(stripe, SLOT_OWNER))
        if owner == key:
            return stripe
        if owner == 0:
            _stock(cell_addr, stripe, key, now_ns, burst)
            return stripe
    _stock(cell_addr, base, key, now_ns, burst)
    return base


# ── Middleware function ──────────────────────────────────────────────────────

def _ratelimit_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Spend one token, or answer 429.

    Global mode spends stripe 0 for every request; per-client mode first
    picks the stripe that owns this client address.  The address is
    ``client_ip()``, so behind a proxy it needs ``set_trusted_proxies``
    — without it every client is the proxy.  ``Retry-After: 1`` is exact
    rather than a placeholder: a request is refused only when the bucket
    holds less than one token, so at ``rate >= 1`` one second always
    refills enough to admit the next one.
    """
    var config = pipeline.cfg().value()[].rate_limit.copy()
    var rate = config.rate
    var burst = config.burst
    var status_code = config.status_code
    var message = config.message
    var cell_addr = config.cell_addr
    var now_ns = Int64(perf_counter_ns())

    var stripe = 0
    if config.per_client:
        stripe = _bucket_for(
            cell_addr, _client_hash(req.client_ip()), now_ns, burst
        )

    if not _take_token(cell_addr, stripe, now_ns, rate, burst):
        return _rate_limited_response(status_code, message)

    return pipeline.next(req^)


def _rate_limited_response(status: Int, message: String) raises -> Response:
    """Build a rate-limited error response.

    The default ``message`` *is* a problem document and goes out as
    ``application/problem+json``; a custom one belongs to the caller and
    is served as plain JSON.  Either way ``Retry-After`` rides along —
    it says something a problem document cannot.
    """
    var body = List[UInt8]()
    var src = message.unsafe_ptr()
    for i in range(message.byte_length()):
        body.append(src.unsafe_offset(i)[])
    var resp = Response(status=status, body=body^)
    var is_problem = message == String(DEFAULT_RATE_LIMIT_MESSAGE)
    var content_type = (
        PROBLEM_CONTENT_TYPE if is_problem
        else "application/json; charset=utf-8"
    )
    resp.headers.set("Content-Type", content_type)
    resp.headers.set("Content-Length", String(message.byte_length()))
    resp.headers.set("Retry-After", "1")
    return resp^
