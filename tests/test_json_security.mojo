"""JSON-hijacking protection: every json()-built response carries
``X-Content-Type-Options: nosniff`` by default.

Without it a browser may MIME-sniff a JSON payload and execute it as
HTML — the classic JSON-hijacking vector.  The header is set inside
``nova.http.responses.json()``, so ``json_response``,
``json_response_list`` and ``negotiate_response`` all inherit it.
"""

from std.collections import List

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, json_response, json_response_list
from nova.testing.client import TestClient


struct _Item(Movable):
    var id: Int
    var name: String

    def __init__(out self, id: Int, name: String):
        self.id = id
        self.name = name


def _json_echo(req: NovaRequest) raises -> Response:
    return json('{"ok": true}')


def _json_response_echo(req: NovaRequest) raises -> Response:
    return json_response(_Item(1, "alpha"))


def _json_list_echo(req: NovaRequest) raises -> Response:
    var items = List[_Item]()
    items.append(_Item(1, "alpha"))
    items.append(_Item(2, "beta"))
    return json_response_list(items^)


def _assert_nosniff(mut app: Nova, path: String, msg: String) raises:
    var client = TestClient.from_app(app)
    var resp = client.get(path)
    if resp.status != 200:
        raise Error("FAIL: " + msg + " — expected 200, got " + String(resp.status))
    var xcto = resp.headers.get("X-Content-Type-Options")
    if xcto != "nosniff":
        raise Error(
            "FAIL: " + msg + " — expected X-Content-Type-Options: nosniff,"
            " got '" + xcto + "'"
        )
    print("  [PASS] " + msg)


def main() raises:
    print("JSON security headers:")

    var app1 = Nova()
    app1.get("/json", _json_echo)
    _assert_nosniff(app1, "/json", "json() carries nosniff")

    var app2 = Nova()
    app2.get("/resp", _json_response_echo)
    _assert_nosniff(app2, "/resp", "json_response() carries nosniff")

    var app3 = Nova()
    app3.get("/list", _json_list_echo)
    _assert_nosniff(app3, "/list", "json_response_list() carries nosniff")

    print("\n=== JSON Security: ALL TESTS PASSED ===")
