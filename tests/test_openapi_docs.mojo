"""E2E: Nova hosts /openapi.json + /docs only when asked to.

The mount used to be a side effect of ``run()`` — two routes nobody
registered appearing in everybody's app.  Validates what replaced it:

- Explicit mount produces a live OpenAPI document (route walk) + Swagger UI
- Existing user-registered /openapi.json / /docs are never overwritten
- Idempotent re-mount (safe double call)
- Nothing is mounted by default; the switch has two directions
- run()'s own pre-flight honours that switch
- set_openapi_docs() metadata (title/version/description/server URL)
"""

from std.collections import List

from nova import Nova, NovaRequest, Response, text, TestClient, body_text
from nova.app import _openapi_docs_store_get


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
# Test 1: explicit mount — live /openapi.json + Swagger UI /docs
# ═══════════════════════════════════════════════════════════════════

def test_explicit_mount() raises:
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

    # The user's doc routes are handlers, not spec content: they must
    # be filtered OUT of the generated descs (a ==-to-!= flip in the
    # walk filter leaks them into the stored spec).  The stored spec
    # is never served here (the user handler wins) - the store itself
    # is the only place the leak is observable.
    var stored = _openapi_docs_store_get("spec")
    assert_true(
        stored.find("/docs") < 0,
        "user /docs must not leak into the generated spec",
    )
    assert_true(
        stored.find("/openapi.json") < 0,
        "user /openapi.json must not leak into the generated spec",
    )
    assert_true(
        stored.find("/hello") >= 0,
        "normal routes still make it into the spec",
    )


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
# A stock Nova declines the switch, and TestClient sees the routes a
# mount would add — so "nothing was mounted" is observable down here.
# ═══════════════════════════════════════════════════════════════════

def test_no_docs_without_mount() raises:
    var app = Nova()
    app.get("/hello", hello)
    assert_false(app.auto_docs_enabled, "a stock app declines the mount")

    var client = TestClient.from_app(app)
    assert_status(client.get("/openapi.json"), 404, "no spec before mount")
    assert_status(client.get("/docs"), 404, "no docs before mount")


# ═══════════════════════════════════════════════════════════════════
# Test 5: the switch defaults off and flips in both directions.
# ═══════════════════════════════════════════════════════════════════

def test_switch_defaults_off_and_flips_both_ways() raises:
    var app = Nova()
    assert_false(app.auto_docs_enabled, "nothing is hosted unless asked")

    app.enable_openapi_docs()
    assert_true(app.auto_docs_enabled, "enable_openapi_docs() opts in")

    app.disable_openapi_docs()
    assert_false(app.auto_docs_enabled, "disable_openapi_docs() opts back out")


# ═══════════════════════════════════════════════════════════════════
# Test 6: run()'s own pre-flight mounts only when enabled.
#
# _prepare_for_run() is what run() does before it binds a listener —
# same startup handlers, same switch, same handler.  Driving it here
# means this is run()'s answer rather than a paraphrase of its body.
# ═══════════════════════════════════════════════════════════════════

def test_run_preflight_mounts_only_when_enabled() raises:
    var off_app = Nova()
    off_app.get("/hello", hello)
    var off_client = TestClient(off_app._prepare_for_run())
    assert_status(
        off_client.get("/openapi.json"), 404, "run() adds no spec by itself"
    )
    assert_status(
        off_client.get("/docs"), 404, "run() adds no docs by itself"
    )

    var on_app = Nova()
    on_app.get("/hello", hello)
    on_app.enable_openapi_docs()
    var on_client = TestClient(on_app._prepare_for_run())
    assert_status(
        on_client.get("/openapi.json"), 200, "enabled: run() hosts the spec"
    )
    assert_status(
        on_client.get("/docs"), 200, "enabled: run() hosts the Swagger page"
    )
    assert_true(
        "/hello" in body_text(on_client.get("/openapi.json")),
        "the snapshot run() took still lists every route",
    )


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



def test_partial_doc_registration_filters_spec() raises:
    """A user-registered /openapi.json must not enter the spec.

    Registering BOTH doc routes early-returns in
    ``mount_openapi_docs`` - the descs loop never runs. With only
    ONE doc route registered, the walk proceeds and the descs
    filter must drop that user doc route from the generated spec.
    The filter flip leaks it into the store.
    """
    var app = Nova()
    app.get("/hello", hello)
    app.get("/openapi.json", hello)  # ONLY the spec route
    app.mount_openapi_docs()
    var client = TestClient.from_app(app)
    assert_status(client.get("/openapi.json"), 200)
    var stored = _openapi_docs_store_get("spec")
    assert_true(
        stored.find('"/openapi.json"') < 0,
        "user /openapi.json must be filtered from the generated spec",
    )
    assert_true(
        stored.find('"/hello"') >= 0,
        "normal routes still make it into the spec",
    )

def main() raises:
    var total = 0
    var passed = 0
    var tests = List[String]()
    tests.append("test_explicit_mount")
    tests.append("test_user_registered_kept")
    tests.append("test_partial_doc_registration_filters_spec")
    tests.append("test_idempotent_mount")
    tests.append("test_no_docs_without_mount")
    tests.append("test_switch_defaults_off_and_flips_both_ways")
    tests.append("test_run_preflight_mounts_only_when_enabled")
    tests.append("test_custom_metadata")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_explicit_mount":
                test_explicit_mount()
            elif name == "test_user_registered_kept":
                test_user_registered_kept()
            elif name == "test_partial_doc_registration_filters_spec":
                test_partial_doc_registration_filters_spec()
            elif name == "test_idempotent_mount":
                test_idempotent_mount()
            elif name == "test_no_docs_without_mount":
                test_no_docs_without_mount()
            elif name == "test_switch_defaults_off_and_flips_both_ways":
                test_switch_defaults_off_and_flips_both_ways()
            elif name == "test_run_preflight_mounts_only_when_enabled":
                test_run_preflight_mounts_only_when_enabled()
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
