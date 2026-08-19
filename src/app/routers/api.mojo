"""API router for the ``/api/v1`` resource namespace.

Defines route groups for ``/api/v1/users`` (user CRUD) and
``/api/v1/auth`` (authentication). Each is returned as a separate
``RouterGroup`` — callers register both with ``Nova.include_router()``.
"""

from nova.routing.group import RouterGroup
from flare.http import Response
from nova.core.request import NovaRequest
from nova.http.responses import json
from app.controllers.user import (
    get_users,
    get_user_by_id,
    create_user,
    batch_create_users,
    crash_test,
)
from app.controllers.auth import (
    register_user,
    login_user,
    get_current_user,
)
from app.controllers.form import (
    upload_file,
    submit_form,
    inspect_cookies,
    set_response_cookie,
)
from app.controllers.sse import (
    typing_demo,
    metrics_demo,
    clock_demo,
)


def dummy_options(req: NovaRequest) raises -> Response:
    """Placeholder OPTIONS handler — never reached in practice.

    The ``cors_middleware`` intercepts all OPTIONS preflight requests
    before routing, so this handler only exists for route-table
    completeness.

    Args:
        req: The incoming ``NovaRequest``.

    Returns:
        An empty 204 ``Response``.
    """
    return json("", 204)


def get_api_router() -> RouterGroup:
    """Build and return the ``/api/v1/users`` route group.

    Returns:
        A fully configured ``RouterGroup`` ready for
        ``Nova.include_router()``.
    """
    var user_router = RouterGroup("/api/v1/users")

    # OPTIONS preflight — registered for completeness but intercepted
    # by cors_middleware before routing.
    user_router.options("", dummy_options)

    user_router.get("", get_users)
    user_router.get("/{id}", get_user_by_id)
    user_router.post("", create_user)
    user_router.post("/batch", batch_create_users)
    user_router.get("/debug/crash", crash_test)

    return user_router^


def get_form_router() -> RouterGroup:
    """Build and return the ``/api/v1/forms`` route group.

    Routes:
    * ``POST /upload`` — multipart file upload
    * ``POST /form`` — URL-encoded form submission
    * ``GET /cookies`` — inspect request cookies
    * ``POST /cookies/set`` — set a response cookie

    Returns:
        A fully configured ``RouterGroup`` ready for
        ``Nova.include_router()``.
    """
    var form_router = RouterGroup("/api/v1/forms")
    form_router.options("", dummy_options)
    form_router.post("/upload", upload_file)
    form_router.post("/form", submit_form)
    form_router.get("/cookies", inspect_cookies)
    form_router.post("/cookies/set", set_response_cookie)
    return form_router^


def get_auth_router() -> RouterGroup:
    """Build and return the ``/api/v1/auth`` route group.

    * ``POST /register`` — create account (public)
    * ``POST /login`` — authenticate, receive JWT (public)
    * ``GET /me`` — current user profile (auth required)

    Returns:
        A fully configured ``RouterGroup`` ready for
        ``Nova.include_router()``.
    """
    var auth_router = RouterGroup("/api/v1/auth")
    auth_router.options("", dummy_options)
    auth_router.post("/register", register_user)
    auth_router.post("/login", login_user)
    auth_router.get("/me", get_current_user)
    return auth_router^


def get_sse_router() -> RouterGroup:
    """Build and return the ``/api/v1/sse`` route group.

    Server-Sent Events endpoints:
    * ``GET /typing`` — LLM-style typing effect demo (text/event-stream)
    * ``GET /metrics`` — bounded metrics stream (5 samples)
    * ``GET /clock`` — named tick-tock events

    All endpoints return ``Content-Type: text/event-stream`` with
    streaming response bodies.  Access from browser via ``EventSource``
    or ``curl -N``.

    Returns:
        A fully configured ``RouterGroup`` ready for
        ``Nova.include_router()``.
    """
    var sse_router = RouterGroup("/api/v1/sse")
    sse_router.options("", dummy_options)
    sse_router.get("/typing", typing_demo)
    sse_router.get("/metrics", metrics_demo)
    sse_router.get("/clock", clock_demo)
    return sse_router^
