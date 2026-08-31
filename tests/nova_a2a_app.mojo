"""A real Nova app serving an A2A agent — the cross-process e2e server.

Run (via ``tests/run_tests.sh`` section 71, or by hand):

    pixi run mojo build -I src tests/nova_a2a_app.mojo -o /tmp/nova_a2a_e2e_app
    LD_LIBRARY_PATH=.pixi/envs/default/lib CONDA_PREFIX=.pixi/envs/default \
        /tmp/nova_a2a_e2e_app

Serves the full A2A wire contract on ``127.0.0.1:18090/a2a`` plus a
``/health`` liveness route, so ``tests/test_a2a_e2e.mojo`` can drive a
remote ``A2AClient`` against a genuinely separate process.
"""
from std.python import Python

from nova import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.a2a import A2AAgent


def _health(req: NovaRequest) raises -> Response:
    return text("ok", 200)


def main() raises:
    var app = Nova()
    app.get("/health", _health)

    var agent = A2AAgent(
        name="nova-e2e-agent",
        url="http://127.0.0.1:18090/a2a",
        description="A2A cross-process e2e test agent",
    )
    agent.add_skill(
        "echo",
        "Echo skill",
        Python.evaluate("lambda params, task: {'text': 'echoed'}"),
        "Echoes the prompt back.",
    )
    agent.mount(app, "/a2a")

    print("nova_a2a_app: serving A2A on 127.0.0.1:18090/a2a")
    app.run(
        host="127.0.0.1",
        port=18090,
        reuse_port=False,
        graceful_shutdown_ms=5_000,
    )
    print("nova_a2a_app: server exited cleanly")
