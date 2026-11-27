"""Package smoke test — run during conda packaging (recipe ``tests`` stage).

Verifies the built ``nova.mojoc`` can be imported and serves a real request
through the public facade (``Nova`` + ``TestClient``).  The full 57-section
suite lives in CI (``pixi run test``); this is the lightweight publish gate.
"""

from nova import Nova, NovaRequest, Response, text, TestClient, body_text


def main() raises:
    var app = Nova()

    def hello(req: NovaRequest) raises -> Response:
        return text("world")

    app.get("/hello", hello)

    var client = TestClient.from_app(app)
    var resp = client.get("/hello")
    if resp.status != 200:
        raise Error("smoke: expected status 200, got " + String(resp.status))
    if body_text(resp) != "world":
        raise Error("smoke: expected body 'world', got '" + body_text(resp) + "'")
    print("nova smoke test: ok")
