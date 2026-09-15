"""Nova testing utilities — two test clients and response helpers.

``TestClient`` exercises an application without a TCP socket: synthesises
a ``Request`` and calls the handler. Fast, and it does run the middleware
chain — but nothing below the handler boundary executes, so wire framing,
header parsing, keep-alive and server timeouts are out of reach.

``TransportClient`` puts the seam at the socket instead: real HTTP/1.1
bytes written to a real loopback connection against a forked server. Use
it for anything whose answer depends on transport behaviour (timeouts,
framing, keep-alive) or simply when the test should be able to tell you
"I hit 404" and mean "the server really answered 404 over TCP".

Both share :mod:`nova.testing.cookies` so cookie semantics cannot drift
between them, and ``handler_from_app`` so the composition handed to the
server is the same code in either case.

Also exports lightweight response body extractors (``body_text``,
``body_json``, ``body_lines``) for reading handler output directly.
"""

from nova.testing.client import (
    TestClient,
    handler_from_app,
    body_text,
    body_json,
    body_lines,
)
from nova.testing.cookies import TestCookieJar
from nova.testing.server import (
    fork_server,
    fork_offload_server,
    kill_forked_server,
)
from nova.testing.transport import (
    TransportClient,
    WireRequest,
    WireResponse,
    RequestEventHook,
    ResponseEventHook,
    parse_response,
    read_response_bytes,
)
