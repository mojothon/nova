"""Off-reactor handler execution — Nova's window onto ``flare.http.offload``.

``nova.http`` is the single public entry point onto the HTTP stack, so
the offload contract is re-exported here rather than imported from
``flare.http`` by application code.  The semantics are Flare's; only
the import path differs.

A reactor serves its connections one at a time, so a handler that
blocks for 60 ms freezes every keep-alive connection on that reactor
for 60 ms.  A :trait:`OffloadHandler` picks which requests are parked
instead: those run on a worker pthread while the reactor goes back to
its other connections.

.. warning::

   The offloaded ``serve`` runs on a Mojo pthread, which has no CPython
   thread state: **any Python interop on that path is a segfault**
   (per-thread freelists under CPython 3.14).  Nova's normal pipeline
   is not eligible — it allocates two Python dicts per request and its
   middlewares read config through ``sys``.  Only raw routes
   (:mod:`nova.routing.raw`) are offloaded, and they are pure Mojo by
   construction.
"""

from flare.http.offload import (
    OffloadHandler,
    DEFAULT_OFFLOAD_THREADS,
    DEFAULT_OFFLOAD_CAPACITY,
)
