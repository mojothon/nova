"""Nova HTTP public surface — HTTP error types.

Forwarded from ``flare.http``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.
"""

from flare.http import HttpError, TooManyRedirects
