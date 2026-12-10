"""Comparison API for the Nova / FastAPI / Flask benchmark.

Two routes, no middleware, no database: GET /health and GET /api/items.
The same endpoints are implemented in fastapi_app.py and flask_app.py so the
numbers measure framework overhead rather than a database or auth stack.
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json

def health(req: NovaRequest) raises -> Response:
    """Health probe."""
    return json('{"status":"ok"}')


def items(req: NovaRequest) raises -> Response:
    """Small JSON list."""
    return json(
        '[{"id":1,"title":"alpha"},{"id":2,"title":"beta"},{"id":3,"title":"gamma"}]'
    )


def main() raises:
    var app = Nova()
    app.get("/health", health)
    app.get("/api/items", items)
    app.run(host="127.0.0.1", port=8090)
