"""Raw-lane TLS app — V2-18: does concurrency work on the pure-Mojo lane?

Raw routes (``app.raw_get``) are served with no NovaRequest, no
middleware, no DI and no hooks, so nothing on the path touches Python —
that is the same property ``offload=True`` already relies on to run them
on a worker pthread. If concurrency answers here but hangs for ordinary
routes, the limitation is Python interop in NovaAppHandler, not the
thread hand-off.
"""

from std.os import getenv

from flare.http import Request, Response

from nova.app import Nova
from nova.http.responses import text


def hello(req: Request) raises -> Response:
    return text("Hello, Nova!")


def health(req: Request) raises -> Response:
    return text("ok")


def main() raises:
    var app = Nova()
    app.raw_get("/", hello)
    app.raw_get("/health", health)
    app.run(
        host="127.0.0.1",
        port=8443,
        ssl_certfile="/tmp/nova_bench_tls_cert.pem",
        ssl_keyfile="/tmp/nova_bench_tls_key.pem",
        ssl_concurrent=getenv("NOVA_TLS_CONCURRENT", "0") != "0",
    )
