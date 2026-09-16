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


# ── Accept-Language parsing (RFC 7231 §5.3.5) ─────────────────────────────


def parse_accept_language(header: String) raises -> List[String]:
    """Parse an ``Accept-Language`` header into tags, best quality first.

    Handles the q-weight grammar (``zh-CN,zh;q=0.9,en;q=0.8``): results are
    ordered by descending quality, ties preserving document order, and
    malformed or empty segments are skipped.  ``*`` is kept as-is for the
    caller to interpret.
    """
    var py = Python.evaluate(
        "lambda h: [s.strip().split(';')[0] for s in sorted("
        "h.split(','), key=lambda s: -float("
        "s.split(';q=')[1] if ';q=' in s else 1)) if s.strip()]"
    )(PythonObject(header))
    var n = Int(py=Python.int(Python.evaluate("len")(py)))
    var out = List[String]()
    for i in range(n):
        out.append(String(py[i]))
    return out^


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


def format_message(msg: String, params: PythonObject) raises -> String:
    """Substitute ``{name}`` placeholders in *msg* with *params*.

    *params* is a Python dict mapping names to values.  Placeholders without
    a matching key are left untouched (no exception raised).
    """
    try:
        var r = Python.evaluate(
            "lambda m, p: m.format_map("
            "type('_NovaMissing', (dict,), "
            "{'__missing__': lambda self, k: '{' + k + '}'})(p))"
        )(PythonObject(msg), params)
        return String(r)
    except:
        return msg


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
