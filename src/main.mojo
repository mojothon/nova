"""
Nova framework entry point — bootstraps the middleware pipeline, registers
routes, and launches the HTTP server on ``127.0.0.1:8080``.

Three runtime modes:

- **Single-process** (default): ``./nova`` — one process, one event loop.
- **Worker mode**: ``./nova --worker`` — run as a worker (spawned by master).
- **Master mode**: ``./nova --workers N`` — spawn N workers with
  ``SO_REUSEPORT`` kernel-level load balancing, monitor health, and restart
  crashed workers.  Target: 100k+ QPS on multi-core.

Powered by the Flare Async I/O Engine.
"""

from std.os import getenv

from nova.http import Response
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.core.middleware import MiddlewareHandler
from nova.utils.logging import Logger, LOG_LEVEL_INFO
from nova.http.responses import json, text, html
from nova.http.sse import stream_sse_response
from nova.security import hash_password
from nova.llm import MaxEngineProvider, Message, ChatRequest
from nova.openapi import RouteDesc, emit_openapi_json, swagger_ui_html
from nova.validation.field import FieldConfig
from nova.worker import (
    is_worker_mode,
    parse_workers_arg,
    worker_count,
    spawn_workers,
    master_monitor,
    cpu_count,
)
from std.collections import List
from std.python import Python, PythonObject

from json.prelude import deserialize_json

from app.middlewares.core import (
    recovery_middleware,
    logger_middleware,
    timing_middleware,
    auth_middleware,
    cors_middleware,
    di_middleware,
    _init_middleware_caches,
)
from app.routers.api import get_api_router, get_auth_router, get_form_router, get_sse_router
from app.database import init_db
from app.models import User
from nova.di.container import _make_db_factory, di_get_engine
from nova.agent.http import register_agent


@fieldwise_init
struct UserCreate(Defaultable, Movable):
    """JSON payload for user creation requests.

    Fields:
        name: The new user's login name.
        email: The new user's email address.
        password: Plaintext password (hashed before storage).
        role: The new user's role (e.g. ``"admin"`` or ``"viewer"``).
    """
    var name: String
    var email: String
    var password: String
    var role: String

    def __init__(out self):
        self.name = ""
        self.email = ""
        self.password = ""
        self.role = ""


def create_user(req: NovaRequest) raises -> Response:
    """Create a user from a JSON request body and persist via ORM.

    Legacy endpoint (POST /users).  The request body must contain at
    least ``name`` — ``email``, ``password``, and ``role`` are optional
    for backward compatibility with clients that send varying field sets.
    """
    try:
        var payload: UserCreate
        try:
            payload = deserialize_json[UserCreate](req.body_text())
        except e:
            # 422 on deserialization failure (missing / mismatched fields)
            return json('{"error": "Invalid request body", "detail": "' + String(e) + '"}', 422)

        var pw_hash = ""
        if payload.password != "":
            pw_hash = hash_password(payload.password)

        var user = User()
        user.name = payload.name
        user.email = payload.email
        user.password_hash = pw_hash
        user.role = payload.role

        var engine = di_get_engine(req.di)
        var user_id = engine.save[User](user)

        var msg = (
            '{"status": "success", "message": "User created", "id": '
            + String(user_id) + '}'
        )
        return json(msg, 201)  # Explicitly return 201 Created
    except e:
        return json('{"error": "Internal Server Error"}', 500)


def read_root(req: NovaRequest) raises -> Response:
    """Root health-check handler.

    Returns a simple JSON payload confirming the framework is alive.

    Args:
        req: The incoming Nova request.

    Returns:
        ``Response`` with HTTP 200 and a JSON status message.
    """
    var logger = Logger("App", LOG_LEVEL_INFO)
    logger.info("Executing read_root handler")
    return json('{"message": "Hello from Nova Framework!", "status": "success"}')


def hello(req: NovaRequest) raises -> Response:
    """Root health-check handler.

    Returns a plain-text confirmation that the framework is alive.

    Args:
        req: The incoming Nova request.

    Returns:
        ``Response`` with HTTP 200 and a ``text/plain`` body.
    """
    return text("Hello, Nova!")


def _build_openapi_routes() raises -> List[RouteDesc]:
    """Build the OpenAPI route descriptor list.

    Each route carries method, path, summary, tag, and optional
    request body field schemas.  Call once at startup.
    """
    var routes = List[RouteDesc]()

    # ── Auth routes ─────────────────────────────────────────
    var auth_tag = "auth"

    # POST /api/v1/auth/register
    var reg = RouteDesc.new("post", "/api/v1/auth/register", "Register a new user", auth_tag)
    reg.public()
    var reg_fields = _register_body_fields()
    reg.body_schema(reg_fields^)
    routes.append(reg^)

    # POST /api/v1/auth/login
    var login = RouteDesc.new("post", "/api/v1/auth/login", "Login and receive JWT", auth_tag)
    login.public()
    var login_fields = _login_body_fields()
    login.body_schema(login_fields^)
    routes.append(login^)

    # GET /api/v1/auth/me
    routes.append(RouteDesc.new("get", "/api/v1/auth/me", "Get current user profile", auth_tag))

    # ── User routes ─────────────────────────────────────────
    var user_tag = "users"

    # GET /api/v1/users
    routes.append(RouteDesc.new("get", "/api/v1/users", "List all users", user_tag))

    # GET /api/v1/users/{id}
    routes.append(RouteDesc.new("get", "/api/v1/users/{id}", "Get user by ID", user_tag))

    # POST /api/v1/users
    var cu = RouteDesc.new("post", "/api/v1/users", "Create a new user", user_tag)
    var cu_fields = _create_user_body_fields()
    cu.body_schema(cu_fields^)
    routes.append(cu^)

    # POST /api/v1/users/batch
    routes.append(RouteDesc.new("post", "/api/v1/users/batch", "Batch create users", user_tag))

    # ── Root / health / LLM ─────────────────────────────────
    var sys_tag = "system"
    var health = RouteDesc.new("get", "/", "Health check (plain text)", sys_tag)
    health.public()
    routes.append(health^)

    # POST /v1/chat — in-process MAX Engine inference (SSE stream)
    var llm_tag = "llm"
    var chat = RouteDesc.new("post", "/v1/chat", "Chat with MAX Engine (SSE stream)", llm_tag)
    chat.public()
    routes.append(chat^)

    var health_json = RouteDesc.new("get", "/root", "Health check (JSON)", sys_tag)
    health_json.public()
    routes.append(health_json^)
    routes.append(RouteDesc.new("post", "/users", "Create user (legacy)", user_tag))

    return routes^


def _register_body_fields() raises -> List[FieldConfig]:
    """Return ``FieldConfig`` list matching ``register_user`` schema."""
    var fields = List[FieldConfig]()
    var f = FieldConfig()
    f.name = "name"; f._required = True; f._min_len = 1
    fields.append(f.copy())
    f.name = "email"; f._required = True; f._min_len = 1
    fields.append(f.copy())
    f.name = "password"; f._required = True; f._min_len = 6; f.type_name = "string"
    fields.append(f.copy())
    f.name = "role"; f._required = False; f._default = "user"
    f._min_len = 0; f.type_name = "string"
    var enums = List[String]()
    enums.append("admin"); enums.append("user"); enums.append("viewer")
    f._enum_vals = enums^
    fields.append(f.copy())
    return fields^


def _login_body_fields() raises -> List[FieldConfig]:
    """Return ``FieldConfig`` list matching ``login_user`` schema."""
    var fields = List[FieldConfig]()
    var f = FieldConfig()
    f.name = "email"; f._required = True; f._min_len = 1
    fields.append(f.copy())
    f.name = "password"; f._required = True; f._min_len = 1
    fields.append(f.copy())
    return fields^


def _create_user_body_fields() raises -> List[FieldConfig]:
    """Return ``FieldConfig`` list matching ``create_user`` schema."""
    var fields = List[FieldConfig]()
    var f = FieldConfig()
    f.name = "name"; f._required = True; f._min_len = 1
    fields.append(f.copy())
    f.name = "email"; f._required = False; f._default = ""
    f._min_len = 0
    fields.append(f.copy())
    f.name = "password"; f._required = False; f._default = ""
    fields.append(f.copy())
    f.name = "role"; f._required = False; f._default = "user"
    var enums = List[String]()
    enums.append("admin"); enums.append("user"); enums.append("viewer")
    f._enum_vals = enums^
    fields.append(f.copy())
    return fields^


def _register_routes(mut app: Nova) raises:
    """Register all routes, route groups, and OpenAPI/docs endpoints."""
    var logger = Logger("NovaMain", LOG_LEVEL_INFO)

    logger.info("Registering routes...")
    app.get("/root", read_root)
    app.get("/", hello)

    # Direct POST /users (backward compat, deprecated in favour of REST).
    app.post("/users", create_user)

    # REST API route groups.
    var api_router = get_api_router()
    app.include_router(api_router)

    var auth_router = get_auth_router()
    app.include_router(auth_router)

    var form_router = get_form_router()
    app.include_router(form_router)

    # SSE streaming endpoints
    var sse_router = get_sse_router()
    app.include_router(sse_router)

    # LLM inference: in-process MAX Engine, streamed as SSE.
    # Lazy pipeline build — zero startup cost until first request.
    app.post("/v1/chat", handle_llm_chat)

    # Agent endpoints — POST /agent plus the
    # human-in-the-loop approval surface (approve / reject / status).
    # Answers 503 until agent_init() has been called (see nova.agent.http).
    register_agent(app)

    # ── OpenAPI / Swagger UI routes ──────────────────────────────

    # /openapi.json — machine-readable OpenAPI 3.0 spec.
    def openapi_handler(req: NovaRequest) raises -> Response:
        var routes = _build_openapi_routes()
        return json(
            emit_openapi_json(
                routes^,
                "Nova API",
                "1.0.0",
                "REST API for the Nova framework — built with Mojo + Flare",
            )
        )

    # /docs — interactive Swagger UI.
    def docs_handler(req: NovaRequest) raises -> Response:
        return html(swagger_ui_html())

    app.get("/openapi.json", openapi_handler)
    app.get("/docs", docs_handler)


def _register_middlewares(mut app: Nova, logger: Logger) raises:
    """Register the middleware pipeline on *app*.  Middlewares run
    in registration order — outermost first.

    Pipeline: recovery → timing → CORS → DI → auth
    """
    logger.info("Registering middlewares...")
    # Outermost: global exception recovery.
    app.add_middleware(MiddlewareHandler(recovery_middleware))

    # Request logging commented out for benchmarks.
    # app.add_middleware(MiddlewareHandler(logger_middleware))
    app.add_middleware(MiddlewareHandler(timing_middleware))

    # CORS must be applied before auth.
    app.add_middleware(MiddlewareHandler(cors_middleware))

    # DI: populates req.di with typed dependencies (before auth)
    app.add_middleware(MiddlewareHandler(di_middleware))

    # Auth is the innermost middleware (JWT verification).
    # Public routes (/api/v1/auth/register, /api/v1/auth/login, /, /root)
    # are skipped by the middleware itself.
    app.add_middleware(MiddlewareHandler(auth_middleware))


def _env_or(key: String, default: String) raises -> String:
    """Read an environment variable with a fallback default (native)."""
    var v = getenv(key, default)
    if v.byte_length() == 0:
        return default
    return v


def _default_llm_provider() raises -> MaxEngineProvider:
    """Default LLM provider: in-process MAX Engine inference.

    Configuration via environment variables:

    - ``NOVA_LLM_MODEL_PATH`` — local model directory
      (default ``/tmp/qwen2.5-0.5b-f32``)
    - ``NOVA_LLM_QUANTIZATION`` — ``"float32"`` (CPU) / ``"int4"``,
      ``"float16"`` (GPU)
    - ``NOVA_LLM_DEVICE`` — ``"cpu"`` (default) / ``"cuda"``
      (machines with a full CUDA 12.1+ driver)

    The pipeline is lazily built on first request (cached per process
    in the Python helper), so enabling this route costs nothing at
    startup.
    """
    var path = _env_or("NOVA_LLM_MODEL_PATH", "/tmp/qwen2.5-0.5b-f32")
    var enc = _env_or("NOVA_LLM_QUANTIZATION", "float32")
    return MaxEngineProvider(model_path=path, quantization_encoding=enc)


def handle_llm_chat(req: NovaRequest) raises -> Response:
    """POST /v1/chat — in-process MAX Engine inference streamed as SSE.

    Body: ``{"prompt": "...", "max_tokens": 96}`` (``max_tokens`` optional).
    Uses the default LLM provider (see :func:`_default_llm_provider`).
    """
    var body = req.json()
    var prompt = ""
    var max_tokens = 96
    if body.is_object():
        var keys = body.object_keys()
        for i in range(len(keys)):
            if keys[i] == "prompt":
                prompt = body.get("prompt")
            elif keys[i] == "max_tokens":
                max_tokens = Int(body.get("max_tokens"))
    if prompt == "":
        prompt = "The capital of France is"

    var msgs = List[Message]()
    msgs.append(Message.user(prompt))
    var engine = _default_llm_provider()
    var ch = engine.chat_to_sse(
        ChatRequest(messages=msgs, max_tokens=max_tokens)
    )
    return stream_sse_response(ch^)


def _build_app() raises -> Nova:
    """Create and configure a fully-wired Nova application.

    Returns a ready-to-serve ``Nova`` instance with database, middleware,
    routes, and OpenAPI/docs all registered.
    """
    var logger = Logger("NovaMain", LOG_LEVEL_INFO)

    logger.info("Initializing database...")
    init_db()
    _init_middleware_caches()

    var app = Nova()

    # ── Register DI providers ─────────────────────────────────
    var sys_mod = Python.import_module("sys")
    var conn = sys_mod._nova_db_conn
    var db_path = sys_mod._nova_db_path
    var db_factory = _make_db_factory(conn, db_path)
    app.di_container.value().register_scoped("db", db_factory)

    logger.info("DI: registered db provider (scoped)")

    # Observability: /metrics (Prometheus), /health (liveness), /ready
    # (readiness).  These are registered before the auth middleware so
    # the metrics middleware wraps every request in the pipeline.
    app.enable_metrics("/metrics")
    app.health("/health", "/ready")
    logger.info("Observability: /metrics, /health, /ready enabled")

    _register_middlewares(app, logger)
    _register_routes(app)
    return app^


def _framework_version() raises -> String:
    """Read the framework version from the root ``VERSION`` file.

    Single source of truth for versioning (see README "版本与兼容性承诺").
    Falls back to a hard-coded constant when ``VERSION`` is absent
    (e.g. bare binary run outside the repo).
    """
    try:
        var raw: String
        with open("VERSION", "r") as f:
            raw = f.read()
        var v = String(raw.strip())
        if v.byte_length() > 0:
            return v
        return "0.8.0"
    except:
        return "0.8.0"


def _print_banner(host: String, port: Int, mode: String, num_workers: Int = 0) raises:
    """Print the startup banner with mode-specific info."""
    var addr = host + ":" + String(port)
    print("")
    print("  Nova Framework v" + _framework_version() + "  |  Mojo + Flare  |  " + mode)
    print("  ─────────────────────────────────────────")
    print("  Listening on  http://" + addr)
    print("  API Docs      http://" + addr + "/docs")
    print("  OpenAPI Spec  http://" + addr + "/openapi.json")
    if num_workers > 0:
        print("  Workers       " + String(num_workers) + " (kernel load-balanced)")
    print("")


def main() raises:
    """Bootstrap the Nova application.

    Mode selection (mutually exclusive):

    1. ``--worker``          → Worker mode (spawned by master).
    2. ``--workers N``       → Master mode (spawn N workers, monitor).
    3. no flag               → Single-process legacy mode.
    """
    # ── Worker mode ────────────────────────────────────────────
    if is_worker_mode():
        var logger = Logger("NovaWorker", LOG_LEVEL_INFO)
        logger.info("Worker starting...")
        var app = _build_app()
        _print_banner("127.0.0.1", 8080, "Worker")
        # Graceful shutdown: on master SIGTERM, drain in-flight requests
        # for up to 10s (matches master's SIGTERM→wait→SIGKILL window).
        app.run(
            host="127.0.0.1",
            port=8080,
            reuse_port=True,
            graceful_shutdown_ms=10_000,
        )
        return

    # ── Master mode: --workers N ───────────────────────────────
    var workers_arg = parse_workers_arg()
    if workers_arg > 0:
        var num = worker_count(workers_arg)
        print("Nova: [Master] Starting with", num, "workers (CPU cores:", cpu_count(), ")")
        var workers = spawn_workers(num)
        master_monitor(workers)
        return

    # ── Single-process legacy mode ─────────────────────────────
    var app = _build_app()
    _print_banner("127.0.0.1", 8080, "Single-Process")
    # Graceful shutdown on SIGTERM/SIGINT (Ctrl+C drains in-flight
    # requests before exiting).
    app.run(
        host="127.0.0.1",
        port=8080,
        reuse_port=True,
        graceful_shutdown_ms=10_000,
    )
    print("Nova: [Server] Server stopped.")
