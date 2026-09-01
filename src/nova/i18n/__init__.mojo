"""Internationalization (i18n) for Nova — locale negotiation + catalogs.

An opt-in independent package (same shape as ``nova.session``): the core
package never imports it, applications pull it in on demand via
``from nova.i18n import ...``.

Key pieces:

* :func:`mount_i18n` — middleware that resolves the request locale
  (``query_param`` > ``cookie`` > ``Accept-Language`` > ``default_locale``).
* :func:`locale` — the resolved locale for the current request.
* :func:`t` — translate a key with ``{name}`` interpolation for the current
  request; falls back to the default locale, then to the key itself.
* :func:`translate` — same, for an explicit locale (no request needed).
* :func:`i18n_context` — a Python dict with ``t(key, **kw)`` bound to the
  request locale, for injecting into Jinja2 template contexts.

The pure catalog / negotiation logic lives in :mod:`nova.i18n.core`
(unit-testable without a request).
"""
from nova.i18n.core import (
    parse_accept_language,
    resolve_locale,
    format_message,
)
from nova.i18n.middleware import (
    mount_i18n,
    locale,
    t,
    translate,
    i18n_context,
)
