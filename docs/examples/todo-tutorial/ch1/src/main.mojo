"""第 1 章结束时的 main.mojo:Hello World + 健康检查."""

from nova.app import Nova

from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json, text





def hello(req: NovaRequest) raises -> Response:

    return text("Hello from Nova!")





def health(req: NovaRequest) raises -> Response:

    return json('{"status": "ok"}')





def build_app() raises -> Nova:

    var app = Nova()

    app.get("/", hello)

    app.get("/health", health)

    return app^





def main() raises:

    var app = build_app()

    print("Todo API 运行在 http://127.0.0.1:8000")

    app.run(

        host="127.0.0.1",

        port=8000,

        reuse_port=True,

        graceful_shutdown_ms=3_000,

    )

