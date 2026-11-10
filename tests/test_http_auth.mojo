"""Regression net for the client auth abstraction — ``http.auth``.

``ApiKeyAuth`` was written for the provider layer (Anthropic's
``x-api-key``) and had no direct tests; its contract is small but
behavioural: an empty ``value`` sets **nothing**, so "no key
configured" behaves like no auth at all — exactly what local servers
(Ollama, vLLM) expect — and an empty ``header_name`` likewise writes
no header.  ``BearerAuth`` / ``BasicAuth`` come from flare and are
locked here through the same ``apply`` seam so the whole
``ClientConfig.apply_auth`` family behaves uniformly.

Covered:

* default header is ``X-API-Key``;
* a configured key lands on the named header verbatim (custom
  lowercase names included — some APIs demand them);
* empty value / empty header name are no-ops, and neither corrupts
  headers that were already set;
* apply over an existing header of the same name **replaces** it
  (config-time application, last config wins);
* ``BearerAuth`` and ``BasicAuth`` produce the ``Authorization``
  header spellings (``Bearer <token>``, ``Basic <base64>``).
"""

from nova.http import BasicAuth, BearerAuth
from nova.http.auth import ApiKeyAuth
from nova.http.headers import HeaderMap
from nova.testing.check import check


def _header_or(headers: HeaderMap, name: String) -> String:
    return headers.get(name)


def case_default_header_is_x_api_key() raises:
    var a = ApiKeyAuth(value="secret-1")
    check(a.header_name == "X-API-Key", "default header name")
    check(a.value == "secret-1", "value carried")

    var h = HeaderMap()
    a.apply(h)
    check(
        _header_or(h, "X-API-Key") == "secret-1",
        "default header carries the key",
    )


def case_custom_header_name() raises:
    var a = ApiKeyAuth(header_name="x-api-key", value="anthropic-key")
    var h = HeaderMap()
    a.apply(h)
    check(
        _header_or(h, "x-api-key") == "anthropic-key",
        "custom lowercase header written",
    )
    # HeaderMap lookups are case-insensitive, so the same entry is
    # reachable by its canonical spelling too — no separate default
    # entry exists to leak.
    check(
        _header_or(h, "X-API-Key") == "anthropic-key",
        "lookup folds case onto the same entry",
    )


def case_empty_value_sets_nothing() raises:
    var a = ApiKeyAuth(value="")
    var h = HeaderMap()
    _ = h.set("X-API-Key", "pre-existing")
    a.apply(h)
    check(
        _header_or(h, "X-API-Key") == "pre-existing",
        "an unset key leaves existing headers untouched",
    )


def case_empty_header_name_sets_nothing() raises:
    var a = ApiKeyAuth(header_name="", value="secret-2")
    var h = HeaderMap()
    a.apply(h)
    check(
        _header_or(h, "X-API-Key") == "" and _header_or(h, "x-api-key") == "",
        "an empty header name writes no header",
    )


def case_apply_replaces_same_header() raises:
    var a = ApiKeyAuth(header_name="x-api-key", value="second")
    var h = HeaderMap()
    _ = h.set("x-api-key", "first")
    a.apply(h)
    check(
        _header_or(h, "x-api-key") == "second",
        "config-time apply replaces, last config wins",
    )


def case_bearer_and_basic_spellings() raises:
    var b = BearerAuth(token="tok-1")
    var h = HeaderMap()
    b.apply(h)
    check(
        _header_or(h, "Authorization") == "Bearer tok-1",
        "Bearer spelling",
    )

    var ba = BasicAuth(username="u", password="p")
    var h2 = HeaderMap()
    ba.apply(h2)
    var auth = _header_or(h2, "Authorization")
    check(
        auth.find("Basic ") == 0 and auth.byte_length() > 6,
        "Basic spelling with a base64 payload",
    )


def main() raises:
    print()
    print("=== client auth regression net ===")
    print()

    case_default_header_is_x_api_key()
    case_custom_header_name()
    case_empty_value_sets_nothing()
    case_empty_header_name_sets_nothing()
    case_apply_replaces_same_header()
    case_bearer_and_basic_spellings()

    print()
    print("all client auth cases passed")
