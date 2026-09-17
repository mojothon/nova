"""Internationalization core for Nova — catalog lookup and interpolation.

Pure value logic with no HTTP dependency, so it is unit-testable in
isolation.  The middleware layer (``nova.i18n.middleware``) does locale
negotiation per request and calls into these helpers.

A *catalog* is a Python dict ``{locale: {key: message}}``.  Messages may
contain ``{name}`` placeholders; :func:`format_message` substitutes them
from a Python dict of parameters.
"""
from std.collections import List
from std.python import Python, PythonObject


# ── Byte-level string helpers ──────────────────────────────────────────────


def _slice(s: String, start: Int, end: Int) -> String:
    """``s[start:end]`` on **bytes** — ``String`` has no index operator and
    ``len()`` is ambiguous, so every slice here goes through a Span."""
    return String(
        unsafe_from_utf8=Span[UInt8](
            unsafe_ptr=s.unsafe_ptr().unsafe_offset(start), length=end - start
        )
    )


def _is_space(b: UInt8) -> Bool:
    return b == 32 or b == 9 or b == 10 or b == 13


def _trim(s: String) -> String:
    """Strip leading/trailing ASCII whitespace."""
    var n = s.byte_length()
    var p = s.unsafe_ptr()
    var start = 0
    var end = n
    while start < end and _is_space(p[unsafe_offset=start]):
        start += 1
    while end > start and _is_space(p[unsafe_offset=end - 1]):
        end -= 1
    return _slice(s, start, end)


def _is_name_char(b: UInt8) -> Bool:
    """``[A-Za-z0-9_]`` — the placeholder names we are willing to substitute."""
    return (
        (b >= 48 and b <= 57)
        or (b >= 65 and b <= 90)
        or (b >= 97 and b <= 122)
        or b == 95
    )


# ── Accept-Language parsing (RFC 7231 §5.3.5) ─────────────────────────────


def _q_milli(seg: String) -> Int:
    """q-weight of one header segment as thousandths (``1.0`` → ``1000``).

    Integer comparison only: q-weights are three decimals in practice, and a
    float here would drag a conversion into every negotiation.  A segment
    with no (or an unparsable) ``q=`` counts as 1.0 — a malformed weight is
    no reason to fail the whole request.
    """
    var idx = seg.find(";q=")
    if idx < 0:
        return 1000
    var p = seg.unsafe_ptr()
    var n = seg.byte_length()
    var i = idx + 3
    var whole = 0
    var seen_digit = False
    while i < n:
        var b = p[unsafe_offset=i]
        if b < 48 or b > 57:
            break
        whole = whole * 10 + Int(b - 48)
        seen_digit = True
        i += 1
    var frac = 0
    var scale = 100
    if i < n and p[unsafe_offset=i] == 46:  # '.'
        i += 1
        while i < n and scale > 0:
            var b = p[unsafe_offset=i]
            if b < 48 or b > 57:
                break
            frac += Int(b - 48) * scale
            scale = scale // 10
            i += 1
    if not seen_digit:
        return 1000
    return whole * 1000 + frac


def parse_accept_language(header: String) raises -> List[String]:
    """Parse an ``Accept-Language`` header into tags, best quality first.

    Handles the q-weight grammar (``zh-CN,zh;q=0.9,en;q=0.8``): results are
    ordered by descending quality, ties preserving document order, and
    malformed or empty segments are skipped.  ``*`` is kept as-is for the
    caller to interpret.

    Pure Mojo — this used to be a one-line Python list comprehension, which
    meant compiling a lambda on every request that carried the header.
    """
    var tags = List[String]()
    var qs = List[Int]()

    var p = header.unsafe_ptr()
    var n = header.byte_length()
    var seg_start = 0
    var i = 0
    while i <= n:
        if i != n and p[unsafe_offset=i] != 44:  # ','
            i += 1
            continue
        var seg = _trim(_slice(header, seg_start, i))
        seg_start = i + 1
        i += 1
        if seg.byte_length() == 0:
            continue
        var semi = seg.find(";")
        var tag = seg
        if semi >= 0:
            tag = String(seg[byte=0:semi])
        tags.append(tag)
        qs.append(_q_milli(seg))

    # Stable sort by descending q — insertion sort keeps the documented
    # "ties preserve document order" without a comparator closure.
    var j = 1
    while j < len(tags):
        var k = j
        while k > 0 and qs[k - 1] < qs[k]:
            var swap_q = qs[k - 1]
            qs[k - 1] = qs[k]
            qs[k] = swap_q
            var swap_t = tags[k - 1]
            tags[k - 1] = tags[k]
            tags[k] = swap_t
            k -= 1
        j += 1
    return tags^


def _find(items: List[String], s: String) raises -> Int:
    """Index of *s* in *items* (case-insensitive), or ``-1``."""
    var target = s.lower()
    for i in range(len(items)):
        if items[i].lower() == target:
            return i
    return -1


def resolve_locale(
    header: String, supported: List[String], default: String
) raises -> String:
    """Negotiate the best *supported* locale from an ``Accept-Language`` header.

    Matching is case-insensitive and returns the canonical form from
    *supported*: an exact tag match wins first, then a language-prefix match
    (``zh-CN`` matches supported ``zh``), then the caller's *default*.

    .. note::

       This is **deliberately not**
       :func:`nova.http.negotiation.best_language_match`, which
       implements RFC 4647 *basic filtering*
       — under basic filtering ``zh-CN`` does not match a supported
       ``zh``, and a site that ships ``zh`` would answer ``zh-TW`` and
       ``zh-CN`` clients with its default locale. That is the wrong
       answer for i18n, so this stays on lookup-style truncation
       fallback. The two coexist on purpose: one is what the RFC says
       about tag matching, the other is what makes a small translation
       catalogue reach the readers it was written for.
    """
    var tags = parse_accept_language(header)
    for i in range(len(tags)):
        var tag = tags[i]
        var hit = _find(supported, tag)
        if hit >= 0:
            return supported[hit]
        var dash = tag.find("-")
        if dash > 0:
            var lang = String(tag[byte=0:dash])
            var hit2 = _find(supported, lang)
            if hit2 >= 0:
                return supported[hit2]
    return default


# ── Interpolation ──────────────────────────────────────────────────────────


def _param(params: PythonObject, key: String) raises -> Optional[String]:
    """``params[key]`` as a string, or ``None`` when absent/unreadable."""
    try:
        return Optional[String](String(params[key]))
    except:
        return None


def _placeholder_end(msg: String, from_: Int) -> Int:
    """Index of the next ``}`` at or after *from_* (``-1`` when there is none)."""
    var p = msg.unsafe_ptr()
    var n = msg.byte_length()
    var i = from_
    while i < n:
        if p[unsafe_offset=i] == 125:  # '}'
            return i
        i += 1
    return -1


def format_message(msg: String, params: PythonObject) raises -> String:
    """Substitute ``{name}`` placeholders in *msg* with *params*.

    *params* is a Python dict mapping names to values.      Placeholders without
    a matching key are left untouched (no exception raised), as is anything
    that is not a plain ``{name}``.  ``{{`` / ``}}`` collapse to a literal
    brace, matching ``str.format``; a lone ``}`` is passed through rather
    than treated as an error.

    Pure Mojo: the previous ``str.format_map`` version compiled a (rather
    elaborate) lambda on every call, i.e. on every translated message.
    """
    var out = String("")
    var p = msg.unsafe_ptr()
    var n = msg.byte_length()
    var i = 0
    while i < n:
        # }} → }
        if p[unsafe_offset=i] == 125 and i + 1 < n and p[unsafe_offset=i + 1] == 125:
            out += "}"
            i += 2
            continue

        if p[unsafe_offset=i] != 123:  # '{'
            var j = i
            while j < n:
                var c = p[unsafe_offset=j]
                if c == 123:
                    break
                if c == 125 and j + 1 < n and p[unsafe_offset=j + 1] == 125:
                    break
                j += 1
            out += _slice(msg, i, j)
            i = j
            continue

        # {{ → {
        if i + 1 < n and p[unsafe_offset=i + 1] == 123:
            out += "{"
            i += 2
            continue


        var close = _placeholder_end(msg, i + 1)
        var substituted = False
        if close > i + 1:
            var named = True
            var k = i + 1
            while k < close:
                if not _is_name_char(p[unsafe_offset=k]):
                    named = False
                    break
                k += 1
            if named:
                var value = _param(params, _slice(msg, i + 1, close))
                if value is not None:
                    out += value.value()
                    i = close + 1
                    substituted = True
        if not substituted:
            out += _slice(msg, i, i + 1)
            i += 1
    return out^


# ── Catalog lookup ─────────────────────────────────────────────────────────


def _catalog_lookup(
    catalog: PythonObject, locale: String, key: String
) raises -> String:
    """Return the raw message for ``key`` under ``locale`` (``""`` if absent)."""
    try:
        var bucket = catalog[locale]
        var value = bucket[key]
        return String(value)
    except:
        return ""


def translate(
    catalog: PythonObject,
    locale: String,
    default_locale: String,
    key: String,
    var params: Optional[PythonObject] = None,
) raises -> String:
    """Look up *key* in *catalog* for *locale*.

    Falls back to *default_locale*, then to *key* itself.  When *params* (a
    Python dict) is given, ``{name}`` placeholders in the message are
    substituted via :func:`format_message`.
    """
    var msg = _catalog_lookup(catalog, locale, key)
    if msg == "":
        msg = _catalog_lookup(catalog, default_locale, key)
    if msg == "":
        return key
    if params is not None:
        return format_message(msg, params.value())
    return msg
