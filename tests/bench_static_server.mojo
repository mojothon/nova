"""Static-file server for the memory-pressure benchmark.

Serves a large file via StaticFiles so scripts/bench_memory.sh can
hammer it with ranged and full requests while sampling RSS.  Keep the
routes stable — the script compares RSS before/after load.
"""

from nova.app import Nova
from nova.http.static import StaticFiles


def main() raises:
    var app = Nova()
    app.mount_static("/static", StaticFiles("/tmp/nova_bench_static/"))
    app.run(host="127.0.0.1", port=8214)
