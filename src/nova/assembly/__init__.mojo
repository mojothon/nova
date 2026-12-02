"""Nova application assembly — the Flare ``Handler`` bridge layer.

``app_handler`` hosts ``NovaAppHandler`` (the adapter that runs the
middleware pipeline per request) plus ``SharedNovaHandler`` and the
module-level 404 terminal.  It sits in its own package — deliberately
outside both ``core`` and ``http`` — so the HTTP/3 server, the
developer facade (``nova.app``) and graceful shutdown can share it
without a circular import (374 轮, audit: docs/plans/architecture-audit-369.md).
"""
