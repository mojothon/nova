"""Package facade smoke tests — verify ``src/nova/__init__.mojo`` re-exports.

The primary assertion is *compile-time*: importing representative
high-frequency symbols from every sub-package through the top-level
``nova`` package proves the facade wires correctly (import propagation,
no name clashes, ``comptime Field`` alias visible).

Runtime checks then exercise facade symbols end-to-end: a real ``Nova``
app via ``TestClient``, the response helpers, the ``Field``/``Schema``
alias, and cross-module symbols (security JWT, events, DI, tasks).
"""

from json.parser import loads

from nova import (
    Nova,
    NovaRequest,
    Request,
    Response,
    MiddlewareHandler,
    Pipeline,
    ExceptionHandler,
    Router,
    RouterGroup,
    VersionedGroup,
    Strategy,
    Schema,
    Field,
    ValidationResult,
    json,
    html,
    text,
    redirect,
    StaticFiles,
    StreamingResponse,
    TestClient,
    body_text,
    body_json,
    log_info,
    log_error,
    MetricsMiddleware,
    TraceMiddleware,
    HealthRegistry,
    jwt_create,
    jwt_verify,
    hash_password,
    verify_password,
    CsrfMiddleware,
    SecurityHeadersMiddleware,
    CacheMiddleware,
    generate_etag,
    BackgroundTasks,
    TaskRunner,
    EventBus,
    DIContainer,
    Engine,
    NovaModel,
    SQLiteDriver,
    McpClient,
    McpServer,
    OpenAIProvider,
    AnthropicProvider,
    A2AClient,
    Agent,
    AgentPipeline,
    RouteDesc,
    emit_openapi_json,
    swagger_ui_html,
    run_ws_server,
)


# ═══════════════════════════════════════════════════════════════════
#  Assertion helpers
# ═══════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal(a: String, b: String, msg: String = "") raises:
    if a != b:
        var detail = msg if msg != "" else "assert_equal failed"
        raise Error(detail + ": '" + a + "' != '" + b + "'")


# ═══════════════════════════════════════════════════════════════════
#  Runtime checks
# ═══════════════════════════════════════════════════════════════════


def test_nova_app_route() raises:
    # Facade must expose Nova / NovaRequest / Response / text / TestClient /
    # body_text so a hello-world app compiles from the top-level import alone.
    var app = Nova()

    def hello(req: NovaRequest) raises -> Response:
        return text("world")

    app.get("/hello", hello)

    var client = TestClient.from_app(app)
    var resp = client.get("/hello")
    assert_true(resp.status == 200, "status 200")
    assert_equal(body_text(resp), "world", "body text")


def test_response_helpers() raises:
    var t = text("plain")
    assert_true(t.status == 200, "text status")
    assert_equal(body_text(t), "plain", "text body")

    var h = html("<b>hi</b>")
    assert_true(h.status == 200, "html status")
    assert_true(body_text(h).find("<b>") >= 0, "html body")

    var j = json("{\"ok\": true}")
    assert_true(j.status == 200, "json status")
    assert_true(body_text(j).find("\"ok\"") >= 0, "json body")


def test_redirect_helper() raises:
    var r = redirect("/login")
    assert_true(r.status == 302, "redirect status 302")
    assert_equal(body_text(r), "", "redirect body empty (Location is a header)")


def test_router_construct() raises:
    var router = Router()
    var group = RouterGroup("/api")
    var versioned = VersionedGroup.path("/api/v1")
    assert_true(versioned.prefix != "", "versioned prefix set")
    _ = router
    _ = group


def test_field_alias_and_schema() raises:
    # ``Field`` must be the comptime alias wired through the facade.
    var s = Schema()
    var name_f = Field.required()
    s.field("name", name_f)
    var result = s.validate(loads("{\"name\": \"alice\"}"))
    assert_true(result.is_ok(), "valid body ok")
    var data = result.unwrap()
    assert_equal(data["name"], "alice", "name extracted")

    var bad = s.validate(loads("{}"))
    assert_true(not bad.is_ok(), "missing name rejected")
    var resp = bad.error_response()
    assert_true(resp.status == 422, "422 status")


def test_jwt_roundtrip() raises:
    var token = jwt_create("facade-secret", "u42", "admin", "a@b.co", 3600)
    assert_true(token != "", "token non-empty")
    var claims = jwt_verify("facade-secret", token)
    assert_true(String(claims) != "", "claims non-empty")


def test_containers_construct() raises:
    # Facade-level EventBus / BackgroundTasks / DIContainer constructible.
    var bus = EventBus()
    var bg = BackgroundTasks()
    var di = DIContainer()
    _ = bus
    _ = bg
    _ = di


def test_log_callable() raises:
    log_info("package facade smoke test")
    log_error("package facade smoke test (expected)")


# ═══════════════════════════════════════════════════════════════════
#  main
# ═══════════════════════════════════════════════════════════════════


def main() raises:
    var tests = List[String]()
    tests.append("test_nova_app_route")
    tests.append("test_response_helpers")
    tests.append("test_redirect_helper")
    tests.append("test_router_construct")
    tests.append("test_field_alias_and_schema")
    tests.append("test_jwt_roundtrip")
    tests.append("test_containers_construct")
    tests.append("test_log_callable")

    var passed = 0
    var total = len(tests)
    for i in range(total):
        var name = tests[i]
        try:
            if name == "test_nova_app_route":
                test_nova_app_route()
            elif name == "test_response_helpers":
                test_response_helpers()
            elif name == "test_redirect_helper":
                test_redirect_helper()
            elif name == "test_router_construct":
                test_router_construct()
            elif name == "test_field_alias_and_schema":
                test_field_alias_and_schema()
            elif name == "test_jwt_roundtrip":
                test_jwt_roundtrip()
            elif name == "test_containers_construct":
                test_containers_construct()
            elif name == "test_log_callable":
                test_log_callable()
            else:
                raise Error("unknown test: " + name)
            print("PASS: " + name)
            passed += 1
        except e:
            print("FAIL: " + name + " — " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed != total:
        raise Error("Some tests FAILED")
