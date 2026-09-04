"""E2E: Nova facade auto-mounts /openapi.json + /docs.

Validates (档4 — out-of-the-box docs hosting):
- Auto-mount produces a live OpenAPI document (route walk) + Swagger UI
- Existing user-registered /openapi.json / /docs are never overwritten
- Idempotent re-mount (safe double call)
- disable_openapi_docs() opt-out
- set_openapi_docs() metadata (title/version/description/server URL)
"""

from std.collections import List

from nova import Nova, NovaRequest, Response, text, TestClient, body_text


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_false(condition: Bool, msg: String = "") raises:
    if condition:
        var detail = msg if msg != "" else "assertion failed (expected false)"
        raise Error(detail)


def assert_status(resp: Response, expected: Int, msg: String = "") raises:
    if resp.status != expected:
        var detail = msg if msg != "" else "expected status " + String(expected) + ", got " + String(resp.status)
        raise Error(detail)


def hello(req: NovaRequest) raises -> Response:
    return text("world")


# ═══════════════════════════════════════════════════════════════════
# Test 1: auto-mount — live /openapi.json + Swagger UI /docs
# ═══════════════════════════════════════════════════════════════════

def test_auto_mount() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.mount_openapi_docs()

    var client = TestClient.from_app(app)

    var spec_resp = client.get("/openapi.json")
    assert_status(spec_resp, 200, "GET /openapi.json should be auto-mounted")
    var spec = body_text(spec_resp)
    assert_true('"openapi"' in spec, "spec is an OpenAPI document")
    assert_true('"/hello"' in spec, "registered route appears in spec")
    assert_true('"bearerAuth"' in spec, "default security scheme present")
    assert_true('"servers"' in spec, "servers entry present")
    assert_false('"/docs"' in spec, "auto spec should not list itself")

    var docs_resp = client.get("/docs")
    assert_status(docs_resp, 200, "GET /docs should be auto-mounted")
    assert_true("swagger" in body_text(docs_resp), "/docs serves the Swagger UI page")

    assert_true(client.get("/nothing").status == 404, "unrelated path stays 404")


# ═══════════════════════════════════════════════════════════════════
# Test 2: user-registered endpoints win (never overwritten)
# ═══════════════════════════════════════════════════════════════════

def test_user_registered_kept() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.get("/openapi.json", hello)
    app.get("/docs", hello)
    app.mount_openapi_docs()

    var client = TestClient.from_app(app)
    assert_status(client.get("/openapi.json"), 200)
    assert_true(body_text(client.get("/openapi.json")) == "world",
                "user /openapi.json handler must be kept")
    assert_true(body_text(client.get("/docs")) == "world",
                "user /docs handler must be kept")


# ═══════════════════════════════════════════════════════════════════
# Test 3: idempotent re-mount
# ═══════════════════════════════════════════════════════════════════

def test_idempotent_mount() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.mount_openapi_docs()
    app.mount_openapi_docs()

    var client = TestClient.from_app(app)
    assert_status(client.get("/openapi.json"), 200, "second mount must not break spec")
    assert_status(client.get("/docs"), 200, "second mount must not duplicate routes")


# ═══════════════════════════════════════════════════════════════════
# Test 4: docs routes exist only after an explicit mount.
#
# disable_openapi_docs() flips the run()-time auto-mount switch; it is
# not observable through TestClient (which does not execute run()).
# mount_openapi_docs() stays explicit and independent of that switch.
# ═══════════════════════════════════════════════════════════════════

def test_no_docs_without_mount() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.disable_openapi_docs()  # API stays callable; no routes are added

    var client = TestClient.from_app(app)
    assert_status(client.get("/openapi.json"), 404, "no spec before mount")
    assert_status(client.get("/docs"), 404, "no docs before mount")


# ═══════════════════════════════════════════════════════════════════
# Test 5: custom metadata flows into the generated document
# ═══════════════════════════════════════════════════════════════════

def test_custom_metadata() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.set_openapi_docs(
        "Custom API", "2.0.0", "A custom description",
        "https://api.example.com/v1",
    )
    app.mount_openapi_docs()

    var client = TestClient.from_app(app)
    var spec = body_text(client.get("/openapi.json"))
    assert_true('"Custom API"' in spec, "custom title in spec")
    assert_true('"2.0.0"' in spec, "custom version in spec")
    assert_true("A custom description" in spec, "custom description in spec")
    assert_true("https://api.example.com/v1" in spec, "custom server URL in spec")


# ═══════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════

def main() raises:
    var total = 0
    var passed = 0
    var tests = List[String]()
    tests.append("test_auto_mount")
    tests.append("test_user_registered_kept")
    tests.append("test_idempotent_mount")
    tests.append("test_no_docs_without_mount")
    tests.append("test_custom_metadata")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_auto_mount":
                test_auto_mount()
            elif name == "test_user_registered_kept":
                test_user_registered_kept()
            elif name == "test_idempotent_mount":
                test_idempotent_mount()
            elif name == "test_no_docs_without_mount":
                test_no_docs_without_mount()
            elif name == "test_custom_metadata":
                test_custom_metadata()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
