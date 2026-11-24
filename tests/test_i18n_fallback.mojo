"""Locale fallback in ``nova.i18n`` — the contract, and where it leaves the RFC.

``resolve_locale`` answers a different question than
``nova.http.negotiation.best_language_match`` does, and the two are meant to
stay different:

* ``best_language_match`` implements RFC 4647 *basic filtering* — a range
  matches a tag when they are equal or the range is a prefix of the tag. It
  answers "does this tag qualify?", and returns ``""`` when nothing does.
* ``resolve_locale`` answers "which of my catalogues should I serve this
  reader?" A site that ships ``zh`` must be able to answer a ``zh-CN`` and a
  ``zh-TW`` reader with it, so it falls back to the language subtag and then
  to the caller's default. Under strict filtering it could only answer with
  its default — every Simplified-Chinese reader would get English.

That difference is deliberate, and it is the kind of difference a tidy-minded
commit erases by accident: both functions take an ``Accept-Language`` header
and a list of tags, both return one tag, and "use the existing helper" reads
like a cleanup. So this file pins the policy three ways:

1. each fallback step as a case of its own;
2. the places where the two functions **disagree**, asserted as a pair — if
   they are ever unified, the pair collapses and these fail;
3. the sharp edges of the current implementation (one truncation step only,
   ``*`` is not a wildcard, ``q=0`` is still acceptable), so that a change
   here is a decision rather than a surprise.

Nothing here is an argument that the implementation is right. It is a record
of what it does, kept next to the code that does it.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.http.negotiation import best_language_match
from nova.app import Nova
from nova.i18n.core import resolve_locale
from nova.i18n.middleware import _supported_locale, mount_i18n
from nova.testing.check import check


def _ls(one: String, two: String = "", three: String = "") raises -> List[String]:
    """A supported-locales list, without repeating the append dance."""
    var out = List[String]()
    out.append(one)
    if two != "":
        out.append(two)
    if three != "":
        out.append(three)
    return out^


# ── The fallback itself ─────────────────────────────────────────────────────


def case_region_tag_falls_back_to_the_language() raises:
    """``zh-CN`` is served the ``zh`` catalogue — the whole point of the file.

    Under RFC 4647 basic filtering this is *not* a match: the range
    ``zh-CN`` is neither equal to nor a prefix of the tag ``zh``. It is the
    answer a translated site needs, so this stays.
    """
    var got = resolve_locale("zh-CN", _ls("en", "zh"), "en")
    check(got == "zh", "zh-CN is served zh, got " + got)


def case_fallback_lands_on_the_language_not_an_intermediate_tag() raises:
    """Truncation happens once, straight to the primary subtag.

    ``zh-Hans-CN`` loses both of its subtags in one step, so a catalogue
    registered as ``zh-Hans`` is **not** reachable from it — RFC 4647 lookup
    (§3.4) would have tried ``zh-Hans`` first, and a "proper lookup"
    refactor would silently change which catalogue answers.
    """
    var got = resolve_locale("zh-Hans-CN", _ls("zh-Hans", "zh"), "en")
    check(got == "zh", "zh-Hans-CN lands on zh, not zh-Hans, got " + got)


def case_a_region_catalogue_does_not_reach_another_region() raises:
    """Fallback is to the *language*, not to "some other flavour of it".

    A site that ships only ``zh-TW`` answers a ``zh-CN`` reader with its
    default, not with Traditional Chinese.
    """
    var got = resolve_locale("zh-CN", _ls("en", "zh-TW"), "en")
    check(got == "en", "zh-CN does not borrow zh-TW, got " + got)


def case_quality_decides_which_tag_gets_truncated() raises:
    """Truncation happens inside q-order, so the best tag wins first."""
    var got = resolve_locale("fr;q=0.2,zh-CN;q=0.9,ja;q=0.7", _ls("en", "zh", "ja"), "en")
    check(got == "zh", "the highest-q tag is the one that falls back, got " + got)


def case_the_answer_is_the_supported_spelling() raises:
    """Matching is case-insensitive; what comes back is *our* spelling."""
    var got = resolve_locale("ZH-cn", _ls("zh"), "en")
    check(got == "zh", "the canonical tag comes back, not the header's, got " + got)


def case_default_is_returned_verbatim() raises:
    """The default need not be a supported locale — it is the caller's answer."""
    var got = resolve_locale("de", _ls("en"), "pt-BR")
    check(got == "pt-BR", "an unmatched header yields the default as given, got " + got)


def case_empty_header_is_the_default() raises:
    var got = resolve_locale("", _ls("en", "zh"), "en")
    check(got == "en", "no header means the default, got " + got)


# ── Where the two functions deliberately disagree ───────────────────────────


def case_the_two_helpers_disagree_on_a_region_tag() raises:
    """The pair that a "use the existing helper" commit collapses.

    Both are given ``zh-CN`` against a catalogue list holding ``zh``. The
    RFC function reports no match; the i18n one serves the reader. If they
    ever agree, the fallback is gone.
    """
    var supported = _ls("en", "zh")
    var rfc = best_language_match("zh-CN", supported)
    var i18n = resolve_locale("zh-CN", supported, "en")
    check(rfc == "", "RFC 4647 filtering finds no match for zh-CN, got " + rfc)
    check(i18n == "zh", "i18n does fall back, got " + i18n)


def case_star_is_a_wildcard_for_the_rfc_and_not_for_i18n() raises:
    """``*`` means "anything" in RFC 4647 and nothing at all here."""
    var supported = _ls("zh")
    var rfc = best_language_match("*", supported)
    var i18n = resolve_locale("*", supported, "en")
    check(rfc == "zh", "RFC 4647 lets * match the first tag, got " + rfc)
    check(i18n == "en", "i18n leaves * to the default, got " + i18n)


def case_q_zero_is_unacceptable_for_the_rfc_and_accepted_here() raises:
    """``q=0`` is "not acceptable" (RFC 7231 §5.3.1); here it still wins.

    Kept as a record, not an endorsement: with ``q=0`` the reader has said
    they do not want this tag, and a catalogue lookup that answers it anyway
    is at best surprising. Changing it is a behaviour change with a test to
    update, which is the point of writing it down.
    """
    var supported = _ls("en", "zh")
    var rfc = best_language_match("en;q=0", supported)
    var i18n = resolve_locale("en;q=0", supported, "fr")
    check(rfc == "", "RFC 4647 skips a q=0 range, got " + rfc)
    check(i18n == "en", "i18n currently accepts it, got " + i18n)




def _test_auto_glue_waves() raises:
    """The mount contract, called without a server.

    ``Nova()`` constructs standalone, so ``mount_i18n`` runs its
    full validation and pins the sys-module state that
    ``_supported_locale`` reads back.
    """
    var en = Python.dict()
    _ = en.__setitem__("hi", value=PythonObject("hello"))
    var zh = Python.dict()
    _ = zh.__setitem__("hi", value=PythonObject("nihao"))
    var cat = Python.dict()
    _ = cat.__setitem__("en", value=en)
    _ = cat.__setitem__("zh", value=zh)

    # -- a valid mount succeeds and the lookup reads it back --
    var app = Nova()
    _ = mount_i18n(app, _ls("en", "zh"), "en", cat)
    check(_supported_locale("en") == "en", "first-slot supported locale")
    check(_supported_locale("EN") == "en", "case-insensitive lookup")

    # -- a default outside the locale list raises --
    var raised = False
    try:
        var app2 = Nova()
        _ = mount_i18n(app2, _ls("en", "zh"), "fr", cat)
    except err_g1:
        raised = True
    check(raised, "default outside locales raises")

    # -- a locale without a catalog bucket raises --
    raised = False
    try:
        var app3 = Nova()
        var bad = Python.dict()
        _ = bad.__setitem__("en", value=en)
        _ = mount_i18n(app3, _ls("en", "zh"), "en", bad)
    except err_g2:
        raised = True
    check(raised, "locale without a bucket raises")

def main() raises:
    case_region_tag_falls_back_to_the_language()
    case_fallback_lands_on_the_language_not_an_intermediate_tag()
    case_a_region_catalogue_does_not_reach_another_region()
    case_quality_decides_which_tag_gets_truncated()
    case_the_answer_is_the_supported_spelling()
    case_default_is_returned_verbatim()
    case_empty_header_is_the_default()
    _test_auto_glue_waves()

    case_the_two_helpers_disagree_on_a_region_tag()
    case_star_is_a_wildcard_for_the_rfc_and_not_for_i18n()
    case_q_zero_is_unacceptable_for_the_rfc_and_accepted_here()

    print("[PASS] i18n fallback policy (10 cases)")
