"""Nova — a high‑performance Mojo web framework.

This package facade re‑exports the most commonly used symbols from every
Nova submodule so you can start with a single import::

    from nova import Nova, NovaRequest, Response, json, Router, Schema, Field

    def hello(req: NovaRequest) raises -> Response:
        return json({"msg": "hi"})

    def main() raises:
        var app = Nova()
        app.get("/", hello)
        app.run("127.0.0.1", 8080)

Sub‑packages remain fully accessible for the complete API — e.g.
``from nova.security import jwt_create``, ``from nova.orm import Engine``.
This file only aggregates the high‑frequency entry points; it does not
hide or shadow any sub‑package.

Notable naming: ``json``/``html``/``text`` here are response helpers from
``nova.http.responses`` (FastAPI style), not the ``std.json`` module.
"""

# ── Core application & request pipeline ──────────────────────────────
from nova.app import Nova
from nova.http import Request, Response
from nova.core.request import NovaRequest
from nova.core.scope import RequestScope
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.http.exception import ExceptionHandler, HTTPErrorInfo
from nova.core.lifecycle import (
    StartHandler,
    ShutdownHandler,
    BeforeRequestHook,
    AfterRequestHook,
)

# ── HTTP response helpers, static files, streaming, templates ────────
from nova.http.responses import (
    json,
    html,
    text,
    redirect,
    set_cookie,
    negotiate,
)
from nova.http.static import StaticFiles
from nova.http.negotiation import (
    best_language_match,
    best_media_match,
    content_etag,
    etag_matches,
    media_quality,
    parse_accept_list,
    parse_etag_list,
    parse_range,
    select_encoding,
    weak_etag,
)
from nova.http.streaming import (
    StreamingResponse,
    background_stream_response,
    ndjson_response,
)
from nova.http.template import TemplateResponse, TemplateRegistry
from nova.gateway import WSGIApp, ASGIApp
from nova.datastar import (
    PatchElements,
    PatchSignals,
    patch_elements,
    patch_signals,
    patch_elements_event,
    patch_signals_event,
)

# ── Routing ──────────────────────────────────────────────────────────
from nova.routing import (
    Router,
    RouterGroup,
    RouteRecord,
    VersionedGroup,
    Strategy,
)

# ── Request‑body validation & serialization ──────────────────────────
from nova.validation import Schema, ValidationResult, ValidationError
from nova.validation.field import FieldConfig

comptime Field = FieldConfig

from nova.serialization import parse_body, BodyResult

# ── Built‑in middlewares ─────────────────────────────────────────────
from nova.middlewares import (
    RequestIDMiddleware,
    RecoveryMiddleware,
    LoggerMiddleware,
    CORSMiddleware,
    RateLimitMiddleware,
    CompressionMiddleware,
)

# ── Observability: metrics, health, logging, tracing ─────────────────
from nova.observability import (
    MetricsMiddleware,
    HealthRegistry,
    liveness_handler,
    readiness_handler,
    log_json,
    log_debug,
    log_info,
    log_warn,
    log_error,
    log_configure_file,
    log_close_file,
    TraceMiddleware,
)

# ── Security, cache, tasks, events, DI ───────────────────────────────
from nova.security import (
    jwt_create,
    jwt_verify,
    hash_password,
    verify_password,
    CsrfMiddleware,
    SecurityHeadersMiddleware,
)
from nova.cache import CacheMiddleware, CacheConfig, generate_etag
from nova.tasks import BackgroundTasks, TaskRunner
from nova.events import EventBus
from nova.di import DIContainer

# ── ORM ──────────────────────────────────────────────────────────────
from nova.orm import (
    NovaModel,
    Engine,
    Query,
    Session,
    SQLiteDriver,
    SQLiteFFIDriver,
    PostgresDriver,
    ConnectionPool,
    PooledSession,
    MigrationManager,
)

# ── AI stack: MCP, LLM, A2A, Agent ───────────────────────────────────
from nova.mcp import (
    McpServer,
    McpClient,
    mcp_init_server,
    mcp_handler,
    mcp_handler_get,
    mcp_mount,
    mount_oauth,
    mcp_set_oauth_required,
    pkce_pair,
    pkce_challenge,
)
from nova.llm import (
    OpenAIProvider,
    AnthropicProvider,
    Message,
    ChatRequest,
    ChatResponse,
    chat_simple,
    chat_simple_stream,
)
from nova.a2a import A2AClient, AgentCard
from nova.agent import (
    Agent,
    AgentResult,
    AgentPipeline,
    agent_init,
    register_agent,
    register_pipeline,
)

# ── Testing & OpenAPI ────────────────────────────────────────────────
from nova.testing import TestClient, body_text, body_json
from nova.openapi import (
    RouteDesc,
    emit_openapi_json,
    swagger_ui_html,
    auto_route_descs,
)

# ── WebSocket convenience entry points ───────────────────────────────
from nova.ws import (
    run_ws_server,
    run_ws_server_multicore,
    WsRoom,
)
