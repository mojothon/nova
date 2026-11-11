"""``middlewares/cors`` — origin matching, preflight, and header
stamping, previously compile-only.

The Fetch-standard rule gets its own assertions: ``*`` answers plain
cross-origin requests but must refuse credentialed ones (the caller
falls back to an exact origin echo), and every stamped response
carries ``Vary: Origin`` so caches never share an answer across
origins.
"""

from nova.middlewares.configs import CorsConfig
from nova.middlewares.cors import (
    _handle_preflight,
    _join_parts,
    _origin_allowed,
    _stamp_cors_headers,
)
from nova.http.responses import json
from nova.testing.check import check


def _config() -> CorsConfig:
    # CorsConfig() ships with methods GET/HEAD/POST and headers
    # Content-Type/Authorization — the tests pin nothing extra.
    return CorsConfig()^


def case_origin_matching_contract() raises:
    var c = _config()
    c.allowed_origins.append("https://app.example.com")

    check(
        not _origin_allowed("", c),
        "an empty origin is refused even against a list",
    )
    check(
        _origin_allowed("https://app.example.com", c),
        "an exact entry matches",
    )
    check(
        not _origin_allowed("https://app.example.com.", c),
        "a near-miss origin is refused",
    )
    check(
        not _origin_allowed("https://app.example.com", CorsConfig()),
        "the default config denies everything",
    )

    var star = _config()
    star.allowed_origins.append("*")
    check(_origin_allowed("https://anywhere.dev", star), "the wildcard allows anyone")
    check(
        not _origin_allowed("", star),
        "the wildcard still refuses an empty origin",
    )

    star.allow_credentials = True
    check(
        not _origin_allowed("https://anywhere.dev", star),
        "the wildcard refuses credentialed requests (Fetch standard)",
    )

    var cred_exact = _config()
    cred_exact.allowed_origins.append("https://app.example.com")
    cred_exact.allow_credentials = True
    check(
        _origin_allowed("https://app.example.com", cred_exact),
        "an exact entry still works with credentials",
    )


def case_join_parts() raises:
    var one = List[String]()
    check(_join_parts(one, ", ") == "", "an empty list joins to the empty string")
    one.append("GET")
    check(_join_parts(one, ", ") == "GET", "a single part has no separator")
    one.append("POST")
    one.append("DELETE")
    check(_join_parts(one, ", ") == "GET, POST, DELETE", "parts are separated evenly")


def case_preflight_response() raises:
    var c = _config()
    var resp = _handle_preflight("https://app.example.com", "X-Custom", c)
    check(resp.status == 204, "preflight answers 204, got " + String(resp.status))
    check(
        resp.headers.get("Access-Control-Allow-Origin") == "https://app.example.com",
        "the origin is echoed",
    )
    check(
        resp.headers.get("Access-Control-Allow-Methods") == "GET, HEAD, POST",
        "methods are joined with a comma-space, got '"
        + resp.headers.get("Access-Control-Allow-Methods") + "'",
    )
    check(
        resp.headers.get("Access-Control-Allow-Headers")
        == "Content-Type, Authorization",
        "a pinned header list wins over the echo",
    )
    check(
        resp.headers.get("Access-Control-Max-Age") == "86400",
        "the default max-age is 24h, got "
        + resp.headers.get("Access-Control-Max-Age"),
    )

    var open_c = CorsConfig()
    open_c.allowed_headers = List[String]()
    var echo = _handle_preflight("https://app.example.com", "X-Custom, X-Other", open_c)
    check(
        echo.headers.get("Access-Control-Allow-Headers") == "X-Custom, X-Other",
        "an unpinned list echoes what the browser asked",
    )


def case_stamping_rules() raises:
    var star = _config()
    star.allowed_origins.append("*")
    var resp = json("{}")
    _stamp_cors_headers(resp, "https://app.example.com", star)
    check(
        resp.headers.get("Access-Control-Allow-Origin") == "*",
        "a lone wildcard stamps a literal star",
    )
    check(resp.headers.get("Vary") == "Origin", "every stamped answer carries Vary: Origin")

    var cred = _config()
    cred.allowed_origins.append("https://app.example.com")
    cred.allow_credentials = True
    var resp2 = json("{}")
    _stamp_cors_headers(resp2, "https://app.example.com", cred)
    check(
        resp2.headers.get("Access-Control-Allow-Origin") == "https://app.example.com",
        "credentials force an exact origin echo",
    )
    check(
        resp2.headers.get("Access-Control-Allow-Credentials") == "true",
        "the credentials header is set",
    )

    var multi = _config()
    multi.allowed_origins.append("https://a.example.com")
    multi.allowed_origins.append("https://b.example.com")
    var resp3 = json("{}")
    _stamp_cors_headers(resp3, "https://b.example.com", multi)
    check(
        resp3.headers.get("Access-Control-Allow-Origin") == "https://b.example.com",
        "a multi-entry list echoes the requesting origin",
    )

    var expose = _config()
    expose.allowed_origins.append("https://app.example.com")
    expose.exposed_headers.append("X-RateLimit-Remaining")
    var resp4 = json("{}")
    _stamp_cors_headers(resp4, "https://app.example.com", expose)
    check(
        resp4.headers.get("Access-Control-Expose-Headers") == "X-RateLimit-Remaining",
        "exposed headers are stamped when configured",
    )


def main() raises:
    case_origin_matching_contract()
    case_join_parts()
    case_preflight_response()
    case_stamping_rules()
    print("all cors cases passed")
