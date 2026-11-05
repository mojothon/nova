"""Native cryptographic randomness and constant-time comparison.

Replaces the Python ``secrets`` / ``os.urandom`` /
``hmac.compare_digest`` bridges used across the security,
observability, and agent layers with pure-Mojo implementations:

* ``random_bytes`` / ``random_hex`` draw from the OS CSPRNG
  (``/dev/urandom``) through Mojo's builtin ``open`` — no Python
  round-trip, no GIL, no import cost.  flare reads the same device
  for its session ids (``flare.http.session.new_session_id``).
* ``constant_time_compare`` is a fixed-timing loop over the byte
  payloads with no early exit, mirroring what
  ``secrets.compare_digest`` / ``hmac.compare_digest`` provide.

Both randomness functions raise on any OS-level failure (short read,
open error) rather than falling back to a weaker PRNG: a CSRF token,
trace id, or password salt must never come from a non-crypto source.
"""

from std.collections import List


comptime _HEX = "0123456789abcdef"


def random_bytes(n: Int) raises -> List[UInt8]:
    """Return *n* cryptographically random bytes from the OS CSPRNG.

    Raises:
        Error: when ``/dev/urandom`` cannot be opened or returns fewer
            than *n* bytes.
    """
    var raw: List[UInt8]
    with open("/dev/urandom", "r") as f:
        raw = f.read_bytes(n)
    if len(raw) < n:
        raise Error("random_bytes: short read from /dev/urandom")
    return raw^


def random_hex(n_bytes: Int) raises -> String:
    """Return *n_bytes* random bytes rendered as lowercase hex."""
    var raw = random_bytes(n_bytes)
    var out = String(capacity_bytes=n_bytes * 2 + 1)
    for i in range(n_bytes):
        out += _HEX[byte=Int(raw[i]) >> 4]
        out += _HEX[byte=Int(raw[i]) & 0xF]
    return out^


def constant_time_compare(a: String, b: String) -> Bool:
    """Return True when *a* and *b* are byte-identical in fixed time.

    Both byte payloads are walked in full — the loop count depends only
    on the longer input, never on where a mismatch occurs, so timing
    reveals nothing about the content.  Length mismatches contribute a
    difference bit immediately and the longer payload is still walked.
    """
    var la = a.byte_length()
    var lb = b.byte_length()
    var diff = la ^ lb
    var n = la if la > lb else lb
    var pa = a.unsafe_ptr()
    var pb = b.unsafe_ptr()
    for i in range(n):
        diff |= Int(pa[unsafe_offset=i]) ^ Int(pb[unsafe_offset=i])
    return diff == 0
