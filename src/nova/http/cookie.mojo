"""Nova HTTP public surface — cookie parsing.

Forwarded from ``flare.http.cookie``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.
"""

from flare.http.cookie import (
    Cookie, CookieJar, SameSite, parse_cookie_header, parse_set_cookie_header,
)
