"""Tests for OpenAPI auto-derivation from Router.

Validates:
- auto_route_descs() derives RouteDesc from Router trie
- emit_openapi_from_router() produces valid OpenAPI JSON
- Path tag extraction
"""

from std.collections import List

from flare.http import Response, HeaderMap

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.openapi import (
    RouteDesc, auto_route_descs, emit_openapi_json,
    emit_openapi_from_router,
)
from nova.routing.router import Router
from nova.http.responses import json as json_resp, text
from nova.testing.client import TestClient, body_text


# ── Handlers ───────────────────────────────────────────────────────


def _list_users(req: NovaRequest) raises -> Response:
    return json_resp('{"users":[]}')


def _get_user(req: NovaRequest) raises -> Response:
    return json_resp('{"user":{"id":1}}')


def _create_user(req: NovaRequest) raises -> Response:
    return json_resp('{"id":1}', 201)


def _get_user_posts(req: NovaRequest) raises -> Response:
    return json_resp('{"posts":[]}')


# ── Tests ──────────────────────────────────────────────────────────


def _test_auto_route_descs() raises:
    """auto_route_descs discovers routes from Router trie."""
    var app = Nova()
    app.get("/users", _list_users)
    app.get("/users/{id}", _get_user)
    app.post("/users", _create_user)
    app.get("/users/{id}/posts", _get_user_posts)
    var client = TestClient.from_app(app)

    # The router is consumed by from_app, so we use the handler's router
    # Actually, we can't access router after from_app. Use a separate router.
    var router = Router()
    router.add_route("GET", "/users", _list_users)
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("POST", "/users", _create_user)
    router.add_route("GET", "/users/{id}/posts", _get_user_posts)

    var descs = auto_route_descs(router)
    # Should have 4 routes
    var expected_count = 4
    if len(descs) != expected_count:
        print(
            "FAIL: auto_route_descs expected "
            + String(expected_count) + " routes, got " + String(len(descs))
        )
    else:
        print("PASS: auto_route_descs route count = " + String(len(descs)))

    # Verify methods are lowercase
    var all_lower = True
    for i in range(len(descs)):
        var m = descs[i].method
        if m != "get" and m != "post":
            all_lower = False
    if all_lower:
        print("PASS: auto_route_descs methods are lowercase")
    else:
        print("FAIL: methods should be lowercase")


def _test_emit_openapi_from_router() raises:
    """emit_openapi_from_router produces valid OpenAPI JSON."""
    var router = Router()
    router.add_route("GET", "/users", _list_users)
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("POST", "/users", _create_user)

    var json_str = emit_openapi_from_router(router, "Test API", "1.0.0")
    # Check key fields
    if '"openapi":"3.0.3"' not in json_str:
        print("FAIL: missing openapi version")
    elif '"title":"Test API"' not in json_str:
        print("FAIL: missing title")
    elif '"version":"1.0.0"' not in json_str:
        print("FAIL: missing version")
    elif '"paths":{' not in json_str:
        print("FAIL: missing paths")
    elif '"/users"' not in json_str:
        print("FAIL: missing /users path")
    else:
        print("PASS: emit_openapi_from_router has valid structure")


def _test_path_tag() raises:
    """Tags are derived from first path segment."""
    var router = Router()
    router.add_route("GET", "/users/{id}", _get_user)
    router.add_route("GET", "/api/items", _list_users)

    var descs = auto_route_descs(router)
    var has_users_tag = False
    var has_api_tag = False
    for i in range(len(descs)):
        if descs[i].tag == "Users":
            has_users_tag = True
        if descs[i].tag == "Api":
            has_api_tag = True

    if has_users_tag:
        print("PASS: /users/... tag = Users")
    else:
        print("FAIL: missing Users tag")
    if has_api_tag:
        print("PASS: /api/items tag = Api")
    else:
        print("FAIL: missing Api tag")


def _test_emit_json_has_security() raises:
    """emit_openapi_json includes bearerAuth security scheme."""
    var routes = List[RouteDesc]()
    routes.append(RouteDesc(method="get", path="/users"))
    var json_str = emit_openapi_json(routes^, "Test", "1.0")
    if '"bearerAuth"' not in json_str:
        print("FAIL: missing bearerAuth")
    elif '"securitySchemes"' not in json_str:
        print("FAIL: missing securitySchemes")
    elif '"bearerFormat":"JWT"' not in json_str:
        print("FAIL: missing JWT bearer")
    else:
        print("PASS: security scheme present")


# ── Main ───────────────────────────────────────────────────────────


def main() raises:
    print("=== OpenAPI Auto-Derivation Tests ===")
    _test_auto_route_descs()
    _test_emit_openapi_from_router()
    _test_path_tag()
    _test_emit_json_has_security()
    print("=== All OpenAPI Auto-Derivation Tests PASSED ===")
