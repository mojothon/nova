"""HTTP content negotiation and conditional-request primitives.

``Accept``, ``Accept-Encoding``, ``Accept-Language``, ``If-None-Match``,
``If-Modified-Since`` and ``Range`` are all "the client offers, the
server picks, and if nothing matches the server says so" — the same
algorithm in six dialects. One module implements them once, as pure
functions over header strings, so that:

* the rules are testable without a server (see
  ``tests/test_content_negotiation.mojo``);
* every caller makes the *same* decision, including the awkward ones
  (``q=0`` means "never send me this", ``*/*`` matches but is less
  specific than ``text/*``, a syntactically valid but unsatisfiable
  ``Range`` is a 416 rather than a silently-truncated 200).

Two deliberate, documented deviations from the RFCs:

* **Encoding negotiation never fails the request.** RFC 7231 says a
  server should answer 406 when the client refuses ``identity`` and
  nothing else is acceptable. Nova always has ``identity`` available,
  so it answers uncompressed instead. A client that rejects
  ``identity`` is asking for a dead end; failing to serve a document
  because of it would be a bug, not correctness.
* **Multi-range requests are ignored, not honoured** (served as a
  normal 200). Implementing ``multipart/byteranges`` is a real
  feature; pretending to support it by returning only the first range
  would be a lie.

q-values are parsed into **thousandths** (``q=0.5`` → ``500``) rather
than floats: floats would make the ordering of two equal-looking
preferences depend on binary rounding, and this decision has to be
reproducible.
"""

from std.collections import List

from nova.http.httpdate import parse_http_date


comptime Q_MAX = 1000
"""Q values as thousandths: ``q=1.0`` is ``1000``."""

comptime _HEX = "0123456789abcdef"
"""Lower-case hex digits, shared by the two hex helpers."""


# ── Accept lists ─────────────────────────────────────────────────


struct AcceptItem(Copyable, ImplicitlyCopyable, Movable):
    """One entry of an ``Accept*`` header.

    Fields:
        value: The media type / encoding / language tag, lower-cased
            (``"text/html"``, ``"gzip"``, ``"en-us"``, ``"*"``).
        q: Quality as thousandths, ``0``–``1000``.
    """

    var value: String
    var q: Int

    def __init__(out self, var value: String, q: Int):
        self.value = _lower(value^)
        self.q = q


def parse_accept_list(header: String) -> List[AcceptItem]:
    """Parse any comma-separated ``Accept*`` header into items.

    Handles ``;q=`` (and ``;Q=``) and ignores every other parameter —
    ``text/html;charset=utf-8`` negotiates on the media type alone,
    which is what RFC 9110 asks for.
    """
    var out = List[AcceptItem]()
    if header.byte_length() == 0:
        return out^

    var parts = header.split(",")
    for i in range(len(parts)):
        var piece = _trim(String(parts[i]))
        if piece.byte_length() == 0:
            continue

        var q = Q_MAX
        var semi = piece.find(";")
        if semi >= 0:
            piece = _trim(String(piece[byte=0:semi]))
            var params = String(parts[i])
            var qpos = params.find("q=")
            if qpos < 0:
                qpos = params.find("Q=")
            if qpos >= 0:
                var rest = String(params[byte=qpos + 2 : params.byte_length()])
                q = _parse_q(rest)
        if piece.byte_length() == 0:
            continue
        out.append(AcceptItem(piece^, q))
    return out^


def _parse_q(s: String) -> Int:
    """``"0.75"`` → ``750``; anything unparseable → ``0``.

    Reading an unparseable q as "not acceptable" rather than "1.0"
    keeps a malformed preference from being promoted to a strong one.
    """
    var t = _trim(s)
    var dot = t.find(".")
    var whole = t
    var frac = String("")
    if dot >= 0:
        whole = String(t[byte=0:dot])
        frac = String(t[byte=dot + 1 : t.byte_length()])
    if whole.byte_length() > 0 and not _is_digits(whole):
        return 0
    var value = _atoi(whole) * Q_MAX
    if frac.byte_length() > 0:
        if not _is_digits(frac):
            return 0
        var digits = frac
        if digits.byte_length() > 3:
            var cut = String(digits[byte=0:3])
            digits = cut
        var scale = 1
        if digits.byte_length() == 1:
            scale = 100
        elif digits.byte_length() == 2:
            scale = 10
        value += _atoi(digits) * scale
    if value > Q_MAX:
        return Q_MAX
    return value


# ── Accept (media types) ─────────────────────────────────────────


def media_quality(header: String, media_type: String) raises -> Int:
    """How acceptable ``media_type`` is, ``0`` meaning *not acceptable*.

    Specificity wins: ``text/html`` beats ``text/*`` beats ``*/*``.
    An empty header means "anything goes" (``Q_MAX``).
    """
    if header.byte_length() == 0:
        return Q_MAX
    var wanted = _lower(media_type)
    var items = parse_accept_list(header)
    if len(items) == 0:
        return Q_MAX

    var best = 0
    var best_rank = 0
    for i in range(len(items)):
        var rank = _media_rank(items[i].value, wanted)
        if rank == 0:
            continue
        if rank > best_rank or (rank == best_rank and items[i].q > best):
            best_rank = rank
            best = items[i].q
    return best


def _media_rank(pattern: String, wanted: String) -> Int:
    """0 = no match, 1 = ``*/*``, 2 = ``type/*``, 3 = exact."""
    if pattern == "*/*" or pattern == "*":
        return 1
    var slash = pattern.find("/")
    if slash < 0:
        return 3 if pattern == wanted else 0
    var p_type = String(pattern[byte=0:slash])
    var p_sub = String(pattern[byte=slash + 1 : pattern.byte_length()])
    var w_slash = wanted.find("/")
    if w_slash < 0:
        return 0
    var w_type = String(wanted[byte=0:w_slash])
    var w_sub = String(wanted[byte=w_slash + 1 : wanted.byte_length()])
    if p_type != w_type and p_type != "*":
        return 0
    if p_sub == "*":
        return 2
    return 3 if p_sub == w_sub else 0


def best_media_match(header: String, available: List[String]) raises -> String:
    """Pick the most acceptable of ``available``.

    Returns ``""`` when **nothing** is acceptable — the caller's cue to
    answer 406. Ties break on the server's own order (the most specific
    entry first is the caller's job to arrange).
    """
    if len(available) == 0:
        return String("")
    var best = String("")
    var best_q = 0
    for i in range(len(available)):
        var q = media_quality(header, String(available[i]))
        if q > best_q:
            best_q = q
            best = String(available[i])
    return best


# ── Accept-Encoding ─────────────────────────────────────────────


def select_encoding(header: String, available: List[String]) raises -> String:
    """Pick an encoding from ``available``, or ``""`` for identity.

    ``gzip;q=0`` rules gzip out even when ``*`` would otherwise accept
    it, because the explicit entry is the more specific statement.
    See the module docstring for why this never fails the request.
    """
    var items = parse_accept_list(header)
    if len(items) == 0 or len(available) == 0:
        return String("")

    var best = String("")
    var best_q = 0
    for i in range(len(items)):
        var q = items[i].q
        var v = items[i].value
        if v == "identity":
            if q > best_q:
                best_q = q
                best = String("")
            continue
        if v == "*":
            # A refused encoding stays refused even under ``*``, so the
            # wildcard only gets what the client did not name.
            for j in range(len(available)):
                if not _explicitly_listed(items, available[j]) and q > best_q:
                    best_q = q
                    best = String(available[j])
            continue
        for j in range(len(available)):
            if _lower(String(available[j])) == v and q > best_q:
                best_q = q
                best = String(available[j])
    return best


def _explicitly_listed(items: List[AcceptItem], candidate: String) -> Bool:
    """Whether *candidate* was named outright anywhere in the list."""
    var lowered = _lower(candidate)
    for i in range(len(items)):
        if items[i].value == lowered:
            return True
    return False


# ── Accept-Language (RFC 4647 basic filtering) ───────────────────


def best_language_match(header: String, available: List[String]) raises -> String:
    """Pick a language tag from ``available`` using RFC 4647 filtering.

    A range matches a tag when they are equal (case-insensitively) or
    the range is a prefix of the tag up to a ``-`` — so ``de`` matches
    ``de-DE`` but ``de-DE`` does not match ``de``. Returns ``""`` when
    nothing matches, which is the caller's cue to fall back to its own
    default rather than to invent a locale.
    """
    if len(available) == 0:
        return String("")
    if header.byte_length() == 0:
        return String(available[0])

    var items = parse_accept_list(header)
    var best = String("")
    var best_q = 0
    for i in range(len(items)):
        var q = items[i].q
        if q == 0:
            continue
        var range_tag = items[i].value
        if range_tag == "*":
            if q > best_q:
                best_q = q
                best = String(available[0])
            continue
        for j in range(len(available)):
            var tag = _lower(String(available[j]))
            if tag == range_tag or tag.startswith(range_tag + "-"):
                if q > best_q:
                    best_q = q
                    best = String(available[j])
                break
    return best


# ── Conditional requests (ETag) ──────────────────────────────────


comptime _FNV_OFFSET = UInt64(0xcbf29ce484222325)
comptime _FNV_PRIME = UInt64(0x100000001b3)


struct ContentHash(Movable):
    """FNV-1a/64 accumulator — the validator behind :func:`content_etag`.

    It exists apart from the one-shot function so a caller who is already
    reading a file can fold each chunk in as it arrives, instead of
    holding the whole representation to hash it at the end. That is what
    lets :mod:`nova.http.static` answer a range request while still
    publishing a validator for the *whole* representation: every byte is
    hashed, only the requested ones are kept.
    """

    var bits: UInt64

    def __init__(out self):
        self.bits = _FNV_OFFSET

    def update(mut self, chunk: List[UInt8]):
        """Fold *chunk* into the running hash."""
        var bits = self.bits
        for i in range(len(chunk)):
            bits = bits ^ UInt64(chunk[i])
            bits = bits * _FNV_PRIME
        self.bits = bits

    def etag(self) -> String:
        """The finished validator, in ETag syntax."""
        return '"' + _hex64(self.bits) + '"'


def content_etag(body: List[UInt8]) -> String:
    """A **strong** validator over the bytes themselves (FNV-1a/64).

    This is the ETag :mod:`nova.http.static` uses by default. It costs a
    pass over the bytes for every request, and it is worth that because
    it survives the case the cheap validators do not — same length,
    same mtime second, different bytes.

    Not cryptographic: an attacker who can write the file can pick a
    colliding value. That is fine for revalidation, and would not be
    fine for integrity, which is a different job (and a different tool
    — SRI, not an ETag).

    See :func:`weak_size_etag` and :func:`weak_etag` for the cheap,
    genuinely weak alternatives.
    """
    var acc = ContentHash()
    acc.update(body)
    return acc.etag()


def weak_size_etag(size: Int) -> String:
    """A **weak** validator from the size alone: ``W/"<hex(size)>"``.

    One ``stat``, no read, no hash — the validator for a directory whose
    files are too large to hash per request. The trade is stated plainly
    because it is the whole design: a rewrite that keeps the byte count
    (a config edit, a same-length number) is **invisible**, and the next
    revalidation says "unchanged". Use it where files are replaced by
    deploy rather than edited in place, or where ``Cache-Control``
    already bounds the damage; do not use it where a same-length edit
    must be seen immediately.
    """
    return 'W/"' + _hex(size) + '"'


def weak_etag(size: Int, mtime_ns: Int) -> String:
    """A weak validator from size + mtime — the classic static ETag.

    Weak **on purpose**: a weak ETag is exactly the promise "semantically
    equivalent, not byte-identical". It costs one ``stat`` instead of
    reading and hashing the file, which is what makes it the right
    validator for a directory of large assets.

    :mod:`nova.http.static` reaches it with a **second-resolution**
    mtime, because that is what the platform hands out: ``std.os.stat``
    has no ``st_mtime`` attribute, but it does carry ``st_mtimespec``,
    whose ``_CTimeSpec`` exposes ``tv_sec``. So two writes inside the
    same second are indistinguishable here — the same blind spot
    ``Last-Modified`` has, and the reason ``If-None-Match`` outranks it.
    """
    return 'W/"' + _hex(size) + "-" + _hex(mtime_ns) + '"'


def parse_etag_list(header: String) -> List[String]:
    """Split ``If-None-Match`` into bare validators.

    Strips ``W/``, surrounding quotes and whitespace, since comparison
    is always weak on this side.
    """
    var out = List[String]()
    if header.byte_length() == 0:
        return out^
    var parts = header.split(",")
    for i in range(len(parts)):
        var piece = _trim(String(parts[i]))
        if piece.byte_length() == 0:
            continue
        if piece.startswith("W/"):
            var no_weak = String(piece[byte=2:piece.byte_length()])
            piece = _trim(no_weak)
        if piece.startswith('"') and piece.byte_length() >= 2:
            var unquoted = String(piece[byte=1 : piece.byte_length() - 1])
            piece = unquoted
        if piece.byte_length() > 0:
            out.append(piece^)
    return out^


def etag_matches(if_none_match: String, etag: String) -> Bool:
    """Whether ``If-None-Match`` already has this representation.

    ``*`` matches any existing representation, and the comparison is
    weak (a client's ``W/"x"`` matches a server's ``"x"``) because for
    revalidation purposes the two are the same answer.
    """
    if etag.byte_length() == 0:
        return False
    var header = _trim(if_none_match)
    if header.byte_length() == 0:
        return False
    if header == "*":
        return True

    var want = _trim(etag)
    if want.startswith("W/"):
        var no_weak = String(want[byte=2:want.byte_length()])
        want = _trim(no_weak)
    if want.startswith('"') and want.byte_length() >= 2:
        var unquoted = String(want[byte=1 : want.byte_length() - 1])
        want = unquoted

    var candidates = parse_etag_list(header)
    for i in range(len(candidates)):
        if String(candidates[i]) == want:
            return True
    return False


def unmodified_since(last_modified: Int, if_modified_since: String) -> Bool:
    """``If-Modified-Since`` — unchanged as far as the client knows.

    Compares in whole seconds, which is all an HTTP-date carries: a
    representation whose ``Last-Modified`` is at or before the date in
    the header has not changed since the client last looked.

    A header that is not a date is **ignored**, not read as the epoch —
    RFC 9110 §13.2.2 requires it, and "epoch" would answer "modified"
    for every resource on the server. ``last_modified < 0`` means the
    origin has no date for this representation, so the date axis is
    silent and the answer is "modified".
    """
    if last_modified < 0 or if_modified_since.byte_length() == 0:
        return False
    var since = parse_http_date(if_modified_since)
    if since < 0:
        return False
    return last_modified <= since


def not_modified(
    etag: String,
    if_none_match: String,
    last_modified: Int = -1,
    if_modified_since: String = "",
) -> Bool:
    """RFC 9110 §13.2.2 — both conditional axes, in their proper order.

    ``If-None-Match`` decides whenever it is present: a client that sends
    both headers is asking the stronger question first, and a validator
    that does not match must not be rescued by a date that happens to
    look fresh. Only when there is no ``If-None-Match`` does
    ``If-Modified-Since`` get a say.

    Keeping this in one function is the point — the precedence rule is
    the part that gets re-implemented wrong, usually as "check whichever
    header is there", which answers 304 to a client whose ETag no longer
    matches anything.
    """
    if if_none_match.byte_length() > 0:
        return etag_matches(if_none_match, etag)
    return unmodified_since(last_modified, if_modified_since)


# ── Range ───────────────────────────────────────────────────────


struct RangeResult(Copyable, ImplicitlyCopyable, Movable):
    """The outcome of interpreting one ``Range`` header.

    Fields:
        present: A single satisfiable-or-not byte range was requested.
            ``False`` means "serve the whole thing" — no header, an
            unsupported unit, or a multi-range we decline to honour.
        satisfiable: ``False`` with ``present`` → answer 416.
        start: First byte, inclusive.
        end: Last byte, inclusive.
    """

    var present: Bool
    var satisfiable: Bool
    var start: Int
    var end: Int

    def __init__(out self):
        self.present = False
        self.satisfiable = False
        self.start = 0
        self.end = 0

    def __init__(
        out self,
        present: Bool,
        satisfiable: Bool,
        start: Int,
        end: Int,
    ):
        self.present = present
        self.satisfiable = satisfiable
        self.start = start
        self.end = end

    def length(self) -> Int:
        """Number of bytes in the range (``0`` when unsatisfiable)."""
        if not self.satisfiable:
            return 0
        return self.end - self.start + 1


def parse_range(header: String, size: Int) -> RangeResult:
    """Interpret ``Range`` against a representation of ``size`` bytes.

    Understands ``bytes=0-99``, ``bytes=100-`` and the suffix form
    ``bytes=-100`` (last 100 bytes). A syntactically valid range that
    cannot be satisfied (first byte past EOF, or ``N-M`` with ``N >
    M``) comes back as ``present`` + not ``satisfiable`` → 416.
    """
    var raw = _trim(header)
    if raw.byte_length() == 0:
        return RangeResult()

    var lower = _lower(raw)
    if not lower.startswith("bytes="):
        return RangeResult()  # other units: RFC lets us ignore it

    var spec = _trim(String(raw[byte=6:raw.byte_length()]))
    if spec.byte_length() == 0:
        return RangeResult()
    if spec.find(",") >= 0:
        return RangeResult()  # multi-range: not honoured (see module docs)

    var dash = spec.find("-")
    if dash < 0:
        return RangeResult()

    var first = String(spec[byte=0:dash])
    var second = String(spec[byte=dash + 1 : spec.byte_length()])

    var start: Int
    var end = size - 1
    if first.byte_length() == 0:
        # Suffix form: last N bytes.
        if not _is_digits(second):
            return RangeResult()
        var n = _atoi(second)
        if n == 0:
            return RangeResult(True, False, 0, 0)
        start = size - n
        if start < 0:
            start = 0
    else:
        if not _is_digits(first):
            return RangeResult()
        start = _atoi(first)
        if second.byte_length() > 0:
            if not _is_digits(second):
                return RangeResult()
            end = _atoi(second)
            if end > size - 1:
                end = size - 1

    if start > end or start >= size:
        return RangeResult(True, False, 0, 0)
    return RangeResult(True, True, start, end)


def content_range_value(start: Int, end: Int, size: Int) -> String:
    """``Content-Range`` for a 206 (``"bytes 0-99/200"``)."""
    return "bytes " + String(start) + "-" + String(end) + "/" + String(size)


def unsatisfied_range_value(size: Int) -> String:
    """``Content-Range`` for a 416 (``"bytes */200"``)."""
    return "bytes */" + String(size)


# ── Small helpers ────────────────────────────────────────────────


def _trim(s: String) -> String:
    """``s`` without leading/trailing spaces and tabs."""
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var lo = 0
    var hi = n
    while lo < hi and _is_space(Int(p[unsafe_offset=lo])):
        lo += 1
    while hi > lo and _is_space(Int(p[unsafe_offset=hi - 1])):
        hi -= 1
    return String(s[byte=lo:hi])


def _is_space(b: Int) -> Bool:
    return b == 32 or b == 9 or b == 10 or b == 13


def _lower(s: String) -> String:
    """ASCII lower-case (header values are ASCII by construction)."""
    var out = List[UInt8]()
    for b in s.as_bytes():
        if b >= UInt8(65) and b <= UInt8(90):
            out.append(b + UInt8(32))
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span[UInt8, _](out))


def _is_digits(s: String) -> Bool:
    if s.byte_length() == 0:
        return False
    for b in s.as_bytes():
        if b < UInt8(48) or b > UInt8(57):
            return False
    return True


def _atoi(s: String) -> Int:
    var value = 0
    for b in s.as_bytes():
        value = value * 10 + (Int(b) - 48)
    return value


def _hex64(v: UInt64) -> String:
    """``v`` as 16 zero-padded lowercase hex digits (stable length)."""
    var out = String("")
    var n = v
    var i = 0
    while i < 16:
        var d = Int(n & UInt64(15))
        out = String(_HEX[byte=d : d + 1]) + out
        n = n >> 4
        i += 1
    return out


def _hex(v: Int) -> String:
    var digits = "0123456789abcdef"
    if v == 0:
        return String("0")
    var n = v
    var out = String("")
    while n > 0:
        var d = n % 16
        out = String(digits[byte=d : d + 1]) + out
        n = n // 16
    return out
