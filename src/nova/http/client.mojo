"""Nova HTTP public surface — the HTTP client.

Forwarded from ``flare.http``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.

Provides :class:`HttpClient` (keep-alive, redirects, auth) plus the
``get``/``post``/``put``/``delete``/``head`` one-shot helpers and
:class:`HttpDownload` for streamed downloads.
"""

from flare.http import (
    HttpClient, HttpDownload, get, post, put, delete, head,
)
