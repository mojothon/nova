"""Nova HTTP public surface — server entry points.

Forwarded from ``flare.http``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.
"""

from flare.http import HttpServer, ServerConfig
from flare.http.server import not_found
