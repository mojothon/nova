"""RFC 4122 version-4 UUIDs without the ``uuid`` module round-trip.

The task broker and the A2A client only needed ``uuid4()`` — pulling
in CPython's ``uuid`` module (plus its platform shims) for sixteen
random bytes is a poor trade.  This module reads straight from
``/dev/urandom`` and formats per RFC 4122 §4.4:

* ``uuid_v4()`` — ``xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx`` (36 chars,
  hyphenated, lowercase — byte-identical to ``str(uuid.uuid4())``)
* ``uuid_v4_hex()`` — same value as 32 lowercase hex chars, for
  callers that used ``uuid4().hex``

The version nibble is forced to ``4`` and the variant bits to ``10``
(``y`` ∈ ``8..b``); the remaining 122 bits come from the OS CSPRNG.
"""

from std.ffi import c_int, external_call
from std.memory import Pointer
from std.collections import List


def _random_bytes(n: Int) raises -> List[UInt8]:
    """Read *n* bytes from ``/dev/urandom``.

    Deliberately does not reuse ``nova.core.fsio`` — that helper
    sizes its buffer with ``fseek/ftell``, which is meaningless on a
    character device.  Here we ``fread`` exactly *n* bytes instead.

    Raises:
        Error: If the device cannot be opened or short-reads.
    """
    var path_ = String("/dev/urandom")
    var mode_ = String("rb")
    var f = external_call["fopen", UInt64](
        path_.as_c_string_slice(), mode_.as_c_string_slice()
    )
    if f == 0:
        raise Error("uuid: cannot open /dev/urandom")
    var buf = external_call["malloc", UInt64](n)
    if buf == 0:
        _ = external_call["fclose", c_int](f)
        raise Error("uuid: out of memory")
    var got = Int(
        external_call["fread", c_int](buf, c_int(1), c_int(n), f)
    )
    _ = external_call["fclose", c_int](f)
    var p = Pointer[UInt8, MutUntrackedOrigin](
        unsafe_from_address=Int(buf)
    )
    var out = List[UInt8]()
    for i in range(got):
        out.append((p.unsafe_offset(i)).unsafe_load())
    _ = external_call["free", NoneType](buf)
    if got != n:
        raise Error(
            "uuid: short read from /dev/urandom (" + String(got)
            + "/" + String(n) + " bytes)"
        )
    return out^


def _hex_digit(v: UInt8) -> String:
    """Low nibble of *v* as one lowercase hex character."""
    var hex = String("0123456789abcdef")
    return String(hex[byte=Int(v & 0x0f)])


def uuid_v4() raises -> String:
    """A random (version 4) UUID, hyphenated lowercase — 36 chars.

    Byte-identical in shape to ``str(uuid.uuid4())`` from CPython.

    Raises:
        Error: If the OS CSPRNG cannot be read.
    """
    var b = _random_bytes(16)
    b[6] = (b[6] & 0x0f) | 0x40
    b[8] = (b[8] & 0x3f) | 0x80
    var out = String()
    for i in range(16):
        if i == 4 or i == 6 or i == 8 or i == 10:
            out += "-"
        out += _hex_digit(b[i] >> 4)
        out += _hex_digit(b[i])
    return out


def uuid_v4_hex() raises -> String:
    """A random (version 4) UUID as 32 lowercase hex chars (no hyphens).

    Same value ``uuid_v4()`` would produce; matches ``uuid4().hex``.

    Raises:
        Error: If the OS CSPRNG cannot be read.
    """
    var b = _random_bytes(16)
    b[6] = (b[6] & 0x0f) | 0x40
    b[8] = (b[8] & 0x3f) | 0x80
    var out = String()
    for i in range(16):
        out += _hex_digit(b[i] >> 4)
        out += _hex_digit(b[i])
    return out
