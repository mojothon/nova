"""Nova HTTP public surface — content encodings.

Forwarded from ``flare.http``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.
"""

from flare.http import Encoding
from flare.http.encoding import (
    compress_brotli,
    compress_gzip,
    decompress_brotli,
    decompress_deflate,
    decompress_gzip,
)
