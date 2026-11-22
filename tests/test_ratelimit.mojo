"""``middlewares/ratelimit`` — the token-bucket core, previously
compile-only.

The middleware wires requests into ``_take_token``; the bucket math
itself is testable without HTTP: FNV-1a has published vectors, the
cell is plain atomic slots over an (intentionally leaked) allocation,
and refill/cap/spend semantics can be driven by hand-chosen times.
"""

from nova.middlewares.ratelimit import (
    CELL_STRIDE,
    STRIPES,
    TOKEN_ONE,
    _alloc_cell,
    _bucket_for,
    _client_hash,
    _fnv1a,
    _stock,
    _take_token,
)
from nova.testing.check import check


def case_fnv1a_matches_published_vectors() raises:
    """FNV-1a 64-bit: the basis, one byte, and multi-byte keys — the
    same answer in every process is the whole point of FNV."""
    check(
        _fnv1a("") == Int64(-3750763034362895579),
        "the empty key is the FNV basis itself",
    )
    check(_fnv1a("a") == Int64(-5808556873153909620), "the one-byte vector")
    check(_fnv1a("foobar") == Int64(-8821353812377114648), "the foobar vector")
    check(_fnv1a("192.168.1.7") == Int64(4006165005902712510), "an ip-like key")
    check(
        _fnv1a("192.168.1.7") == _fnv1a("192.168.1.7"),
        "the same key hashes identically",
    )
    check(_fnv1a("a") != _fnv1a("b"), "one byte apart hashes apart")


def case_client_hash_is_fnv_and_never_zero() raises:
    check(
        _client_hash("10.0.0.1") == _fnv1a("10.0.0.1"),
        "the client hash is the plain FNV of the key",
    )
    check(_client_hash("") == Int64(-3750763034362895579), "the basis is not zero")
    check(_client_hash("x") != 0, "a real key is not zero")


def case_take_token_burst_refill_and_clamp() raises:
    """The cell is born burst=2, rate=1 (one token per second): two spends drain the
    bucket, a third is refused, two seconds buy exactly two more."""
    var cell = _alloc_cell(STRIPES * CELL_STRIDE)
    var t0 = Int64(1_000_000_000)
    _stock(cell, 0, Int64(7), t0, 2)

    check(_take_token(cell, 0, t0, 1, 2), "the first spend")
    check(_take_token(cell, 0, t0, 1, 2), "the second spend")
    check(not _take_token(cell, 0, t0, 1, 2), "the bucket is empty")

    var t1 = t0 + Int64(2_000_000_000)
    check(_take_token(cell, 0, t1, 1, 2), "two seconds refill one... a token arrives")
    check(_take_token(cell, 0, t1, 1, 2), "the second refilled token")
    check(not _take_token(cell, 0, t1, 1, 2), "the refill is spent exactly")

    # A half-full bucket idles past the cap: the refill must stop at
    # capacity, not stack on top of it (two extra seconds cannot buy
    # three spends out of a burst-2 bucket).
    var cell3 = _alloc_cell(STRIPES * CELL_STRIDE)
    _stock(cell3, 0, Int64(7), t0, 2)
    check(_take_token(cell3, 0, t0, 1, 2), "spend one out of a full bucket")
    var t2 = t0 + Int64(2_000_000_000)
    check(_take_token(cell3, 0, t2, 1, 2), "the idle refill tops the bucket up")
    check(_take_token(cell3, 0, t2, 1, 2), "the topped-up second token")
    check(not _take_token(cell3, 0, t2, 1, 2), "the cap held the third back")

    # Time going backwards must not mint tokens: the refill clamps at 0.
    var cell2 = _alloc_cell(STRIPES * CELL_STRIDE)
    _stock(cell2, 0, Int64(7), t1, 2)
    check(
        _take_token(cell2, 0, t0, 1, 2),
        "an earlier timestamp spends from stock without minting",
    )
    check(
        _take_token(cell2, 0, t0, 1, 2),
        "the clamp keeps the second spend honest",
    )


def case_bucket_for_assigns_remembers_and_shares() raises:
    """First sight stocks a stripe, the same key returns to it, and a
    stranger gets its own stripe (the table has room for both)."""
    var cell = _alloc_cell(STRIPES * CELL_STRIDE)
    var now = Int64(1_000_000_000)

    var k1 = _client_hash("10.0.0.1")
    var k2 = _client_hash("10.0.0.2")
    var s1 = _bucket_for(cell, k1, now, 8)
    check(
        _cell_owner(cell, s1) == k1,
        "the first key owns the stripe it was given",
    )
    check(_bucket_for(cell, k1, now, 8) == s1, "the same key returns to its stripe")
    var s2 = _bucket_for(cell, k2, now, 8)
    check(s2 != s1, "a different key gets a different stripe while there is room")
    check(_bucket_for(cell, k2, now, 8) == s2, "the second key also remembers")

    # A negative hash must still land in [0, STRIPES).
    var kn = Int64(-5)
    var sn = _bucket_for(cell, kn, now, 8)
    check(sn >= 0 and sn < STRIPES, "a negative key wraps into the table")
    check(_bucket_for(cell, kn, now, 8) == sn, "the negative key also remembers")


def _cell_owner(cell: Int, stripe: Int) -> Int64:
    from nova.middlewares.ratelimit import SLOT_OWNER, _bucket_slot, _cell_load_i64
    return _cell_load_i64(cell, _bucket_slot(stripe, SLOT_OWNER))


def main() raises:
    case_fnv1a_matches_published_vectors()
    case_client_hash_is_fnv_and_never_zero()
    case_take_token_burst_refill_and_clamp()
    case_bucket_for_assigns_remembers_and_shares()
    print("all ratelimit cases passed")
