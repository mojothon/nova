"""Forked-server helpers for tests that need the real reactor.

``TestClient`` drives a handler in-process and therefore never enters
the reactor loop.  Anything that depends on *where* a handler runs —
connection parking, keep-alive scheduling, head-of-line blocking —
needs real sockets, which means a real server in a child process.

These are thin re-exports of Flare's fork helpers so tests import from
``nova.testing`` instead of reaching into ``flare.testing``::

    var srv = HttpServer(listener^, config^)
    var pid = fork_offload_server(srv, handler^)
    ... drive it over sockets ...
    kill_forked_server(pid)
"""

from flare.testing import (
    fork_server,
    fork_offload_server,
    kill_forked_server,
)
