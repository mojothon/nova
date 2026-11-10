"""Minimal Nova app for the startup-latency / RSS benchmark.

The smallest app that still proves the full boot path: reactor up,
router wired, one text handler, one JSON handler.  Keep this file
content stable — scripts/bench_startup.sh tracks its numbers as the
framework-overhead baseline, and a route change here silently moves
the baseline.
"""

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, text


def root(req: NovaRequest) raises -> Response:
    return text("Hello, Nova!")


def health(req: NovaRequest) raises -> Response:
    return json('{"status": "ok"}')


def main() raises:
    var app = Nova()
    app.get("/", root)
    app.get("/health", health)
    app.run(host="127.0.0.1", port=8213)
