"""Application-level middlewares for request/response lifecycle hooks.

These are the concrete middleware functions that users register with
``Nova.add_middleware()``. Each receives ``NovaRequest`` +
``Pipeline`` and must return ``Response``.
"""

from flare.http import Response
from std.python import Python, PythonObject
from std.time import perf_counter_ns
from nova.core.request import NovaRequest
from nova.core.middleware import Pipeline
from nova.utils.logging import Logger, LOG_LEVEL_INFO, LOG_LEVEL_DEBUG, LOG_LEVEL_WARN
from nova.http.responses import json
from json.value import Value
from json.parser import loads
from json.serialize import dumps as json_dumps
from nova.di.container import di_get_engine, di_cache_hotpath, di_build_scope
from nova.observability.metrics import metrics_cache_hotpath
from app.database import get_engine


def _init_middleware_caches() raises:
    """Pre‑cache Python objects used in hot‑path middleware functions.

    Must be called once at startup (e.g. from ``init_db()`` or
    ``main()``).  Since Mojo 1.0b2 forbids mutable module‑level
    ``var``, cached references are stashed as attributes on the
    ``sys`` Python module.

    Cached objects:
    * ``sys._nova_stderr`` — unbuffered stderr handle
    * ``sys._nova_environ`` — ``os.environ`` dict
    * ``sys._nova_is_none`` — ``lambda o: o is None``
    """
    var sys_mod = Python.import_module("sys")
    sys_mod._nova_stderr = sys_mod.stderr
    var os_mod = Python.import_module("os")
    sys_mod._nova_environ = os_mod.environ
    sys_mod._nova_is_none = Python.evaluate("lambda o: o is None")

    # Pre-compile the DI hot-path lambdas so build_scope_dict never
    # recompiles Python code per request.
    di_cache_hotpath()
    # Pre-compile the metrics hot-path lambdas (metrics middleware runs
    # on every request).
    metrics_cache_hotpath()


def _get_cached_stderr() raises -> PythonObject:
    """Return cached stderr handle; fall back to fresh import."""
    try:
        return Python.import_module("sys")._nova_stderr
    except:
        return Python.import_module("sys").stderr


def _get_cached_environ() raises -> PythonObject:
    """Return cached ``os.environ``; fall back to fresh import."""
    try:
        return Python.import_module("sys")._nova_environ
    except:
        return Python.import_module("os").environ


def _get_cached_is_none() raises -> PythonObject:
    """Return cached ``lambda o: o is None``; fall back to fresh eval."""
    try:
        return Python.import_module("sys")._nova_is_none
    except:
        return Python.evaluate("lambda o: o is None")


def _stderr(msg: String) raises:
    """Write to stderr — unbuffered diagnostic logging.

    Explicitly flushes after each write so diagnostic messages survive
    process termination when stderr is redirected to a file.
    """
    _ = _get_cached_stderr().write(msg)
    _ = _get_cached_stderr().flush()


def _json_err(msg: String, status: Int) raises -> Response:
    """Return a ``{"error": msg}`` JSON error response."""
    var obj = loads("{}")
    obj.set("error", Value(msg))
    return json(json_dumps(obj) + "\n", status)


def _jwt_secret() raises -> String:
    """Read ``JWT_SECRET`` from environment.

    Falls back to a dev default if the variable is not set.
    Uses cached ``os.environ`` to avoid repeated Python imports.
    """
    try:
        var env = _get_cached_environ()
        if Python.evaluate("lambda d: 'JWT_SECRET' in d")(env):
            return String(env["JWT_SECRET"])
        return "nova-dev-secret-change-in-production"
    except:
        return "nova-dev-secret-change-in-production"


def _is_public_path(url: String) -> Bool:
    """Return True if ``url`` belongs to a public (no‑auth) route.

    Public paths:
    * ``POST /api/v1/auth/register``
    * ``POST /api/v1/auth/login``
    * ``GET /`` — health check
    * ``GET /root`` — health check
    * ``GET /docs`` — Swagger UI
    * ``GET /openapi.json`` — OpenAPI 3.0 spec
    * ``/api/v1/users/debug/*`` — debug / test routes (no auth)
    * ``/api/v1/forms/*`` — form/multipart/cookie demo routes (no auth)
    """
    # Auth endpoints are public
    if url.startswith("/api/v1/auth/register"):
        return True
    if url.startswith("/api/v1/auth/login"):
        return True
    # Debug / test routes — no auth required
    if url.startswith("/api/v1/users/debug/"):
        return True
    # Form / multipart / cookie demo routes — no auth required
    if url.startswith("/api/v1/forms/"):
        return True
    # SSE streaming demo routes — no auth required
    if url.startswith("/api/v1/sse/"):
        return True
    # In-process LLM inference (/v1/chat, SSE) — public demo endpoint.
    # On production deployments, gate this route behind auth as needed.
    if url == "/v1/chat":
        return True
    # Root health checks
    if url == "/" or url == "/root":
        return True
    # Observability endpoints — always public (monitoring scrapers
    # and orchestrator probes have no JWT).
    if url == "/health" or url == "/ready" or url == "/metrics":
        return True
    # OpenAPI / Swagger UI — public documentation
    if url == "/docs":
        return True
    if url == "/openapi.json":
        return True
    return False


# ── Middleware functions ────────────────────────────────────────────


def recovery_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Catch unhandled exceptions and return a 500 JSON error response.

    Wraps the entire downstream pipeline in a try/except so that any
    uncaught exception becomes a structured error instead of crashing
    the server.

    Args:
        req: Incoming ``NovaRequest``; transferred into the pipeline.
        pipeline: The downstream middleware chain.

    Returns:
        The ``Response`` from the pipeline, or a 500 JSON error when an
        exception is caught. This function never raises — all exceptions
        are caught and converted to 500 responses.
    """
    var logger = Logger("NovaRecovery", LOG_LEVEL_INFO)
    var url = req.url  # Capture before req is consumed
    try:
        return pipeline.next(req^)
    except e:
        var err_str = String(e)
        _stderr("[NovaRecovery] EXCEPTION: " + err_str + " | url=" + url + "\n")
        logger.error("Unhandled exception caught: " + err_str)
        return _json_err("Internal Server Error", 500)


def logger_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Log every request with method, URL, and response status.

    Emits an ``[IN-----]`` line before the handler runs and an
    ``[OUT----]`` line afterwards.

    Args:
        req: Incoming ``NovaRequest``; transferred into the pipeline.
        pipeline: The downstream middleware chain.

    Returns:
        The downstream ``Response`` unmodified.

    Raises:
        Error: Propagated from ``pipeline.next()``.
    """
    var logger = Logger("NovaRouter", LOG_LEVEL_INFO)
    var method = req.method
    var url = req.url

    logger.info("[IN-----] " + method + " " + url)
    var res = pipeline.next(req^)
    logger.info(
        "[OUT----] " + method + " " + url + " | Status: " + String(res.status)
    )
    return res^


def timing_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Measure and log request-processing wall-clock time in milliseconds.

    Uses ``std.time.perf_counter_ns`` for high-resolution timing.

    Args:
        req: Incoming ``NovaRequest``; transferred into the pipeline.
        pipeline: The downstream middleware chain.

    Returns:
        The downstream ``Response`` unmodified.

    Raises:
        Error: Propagated from ``pipeline.next()``.
    """
    # WARN level: the per-request debug line would otherwise fire on
    # EVERY request (Logger was constructed at DEBUG), turning each
    # request into a stdout write syscall — measured as ~tens of µs of
    # latency under load.  The measurement itself is still taken.
    var logger = Logger("NovaTiming", LOG_LEVEL_WARN)
    var start_time = perf_counter_ns()

    var res = pipeline.next(req^)

    var end_time = perf_counter_ns()
    var duration_ms = Float64(end_time - start_time) / 1_000_000.0

    logger.debug("Request processed in " + String(duration_ms) + " ms")
    return res^


def di_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Populate ``req.di`` with all registered dependencies.

    Must be registered BEFORE ``auth_middleware`` so downstream
    middlewares and handlers can use typed DI accessors
    (``di_get_engine``, etc.).

    The container data is shared via ``sys`` module attributes
    (Mojo 1.0b2 mutable-globals workaround).  ``di_build_scope``
    resolves dependencies directly off the ``sys`` module, avoiding
    per-request ``DIContainer`` construction (each ctor does Python
    ``import_module`` + try/except, measurable under load).
    """
    di_build_scope(req)
    return pipeline.next(req^)


def auth_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """JWT‑based authentication middleware.

    1. Skip authentication for public routes (auth register/login,
       root health checks, OPTIONS preflight).
    2. Extract Bearer token from ``Authorization`` header.
    3. Verify JWT signature and expiration via HS256.
    4. Verify the user still exists in the database with the same
       email as in the JWT claims (prevents recycled user IDs).
    5. Inject ``user_id``, ``role``, and ``email`` into
       ``req.state`` so downstream handlers can use them.

    On failure: returns 401 with ``{"error": "..."}``.

    Args:
        req: Incoming ``NovaRequest``; transferred on success.
        pipeline: The downstream middleware chain.

    Returns:
        Downstream ``Response`` on success, 401 JSON on failure.
    """
    # WARN level: the public-route debug line below would otherwise fire
    # on EVERY request (Logger was constructed at DEBUG) — a stdout
    # write syscall per request.  Suppressed for the hot path.
    var logger = Logger("NovaAuth", LOG_LEVEL_WARN)
    var is_public = _is_public_path(req.url)

    if is_public:
        logger.debug("Public route — skipping auth: " + req.url)

    # ── Debug: log every non-public route hitting auth ─────────
    if not is_public:
        _stderr(
            "[NovaAuth] AUTH CHECK: method=" + req.method
            + " url=" + req.url + "\n"
        )

    # ── Extract token (only for protected routes) ──────────────
    if not is_public:
        var auth_header = req.header("Authorization")
        if auth_header == "":
            logger.warn("Auth failed — missing Authorization header")
            return _json_err("Missing Authorization header", 401)

        if not auth_header.startswith("Bearer "):
            logger.warn("Auth failed — scheme is not Bearer")
            return _json_err("Authorization scheme must be Bearer", 401)

        var token = _slice_from(auth_header, 7)

        if token == "":
            logger.warn("Auth failed — empty Bearer token")
            return _json_err("Empty Bearer token", 401)

        # ── Debug: log full auth context for /users routes ─────
        if req.url.startswith("/users"):
            var tok_suffix = token
            if tok_suffix.byte_length() > 20:
                tok_suffix = _slice_from(token, token.byte_length() - 20)
            _stderr(
                "[NovaAuth] DEBUG: method=" + req.method
                + " url=" + req.url
                + " token_suffix=" + tok_suffix + "\n"
            )

        # ── Verify JWT + extract claims ────────────────────────
        try:
            var secret = _jwt_secret()
            _stderr(
                "[NovaAuth] JWT secret_len=" + String(secret.byte_length())
                + " token_len=" + String(token.byte_length())
                + " url=" + req.url + "\n"
            )
            var claims = _jwt_verify_claims(secret, token)
            _stderr("[NovaAuth] JWT verify OK — extracting claims\n")

            var user_id_py = claims["sub"]
            var role_py = claims["role"]
            var email_py = claims.get("email", PythonObject(""))

            var user_id = String(user_id_py)
            var role = String(role_py)
            var email = String(email_py)

            _stderr(
                "[NovaAuth] claims: sub=" + user_id
                + " role=" + role + " email=" + email
                + " url=" + req.url + "\n"
            )

            # ── Verify user still exists with matching email ───
            if not _verify_user_in_db(user_id, email):
                logger.warn(
                    "Auth failed — user_id=" + user_id
                    + " email mismatch or user deleted"
                )
                return _json_err("Invalid or expired token", 401)

            req.state["user_id"] = user_id
            req.state["role"] = role
            req.state["email"] = email

            logger.debug(
                "Auth success — user_id=" + user_id
                + " role=" + role + " email=" + email
            )
        except e:
            _stderr(
                "[NovaAuth] JWT verify EXCEPTION: " + String(e)
                + " | url=" + req.url + "\n"
            )
            logger.warn("Auth failed — JWT invalid: " + String(e))
            return _json_err("Invalid or expired token", 401)

    # ── Single ownership transfer point ────────────────────────
    return pipeline.next(req^)


def cors_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Add CORS headers to every response.

    OPTIONS preflight requests are short-circuited with a 204 response.
    Normal requests flow through the pipeline and have CORS headers
    appended on the way out.

    Args:
        req: Incoming ``NovaRequest``; transferred into the pipeline for
            normal requests, consumed directly for OPTIONS preflights.
        pipeline: The downstream middleware chain.

    Returns:
        A 204 response with CORS headers for OPTIONS; the downstream
        ``Response`` with added CORS headers otherwise.

    Raises:
        Error: Propagated from ``pipeline.next()`` for normal requests.
    """
    var logger = Logger("NovaCORS", LOG_LEVEL_DEBUG)

    # Preflight — short-circuit before the pipeline.
    if req.method == "OPTIONS":
        logger.debug("Intercepted OPTIONS preflight for: " + req.url)
        var res = json("", 204)

        res.headers.set("Access-Control-Allow-Origin", "*")
        res.headers.set(
            "Access-Control-Allow-Methods",
            "GET, POST, PUT, DELETE, OPTIONS",
        )
        res.headers.set(
            "Access-Control-Allow-Headers",
            "Content-Type, Authorization",
        )
        res.headers.set("Access-Control-Max-Age", "86400")

        return res^

    # Normal request — let the pipeline run, then stamp the response.
    var res = pipeline.next(req^)
    res.headers.set("Access-Control-Allow-Origin", "*")
    return res^


# ── Helpers ─────────────────────────────────────────────────────────


def _verify_user_in_db(
    user_id: String, email: String
) raises -> Bool:
    """Check that a user with the given id AND email exists.

    Uses ``SELECT COUNT(*)`` to avoid the unreliable ``_is_py_none`` /
    cached‑lambda pattern.

    Returns ``True`` if the user exists and the email matches,
    ``False`` otherwise.
    """
    try:
        var engine = get_engine()
        var params = Python.list()
        _ = params.append(user_id)
        _ = params.append(email)

        var sql_py = PythonObject(
            "SELECT COUNT(*) FROM users WHERE id = ? AND email = ?"
        )
        var sql_str = String(sql_py)
        var row = engine.driver.fetch_one(sql_str, params)
        # COUNT(*) always returns a row like (count,) — never None
        var count = Int(py=Python.int(row[0]))
        var ok = count > 0
        if not ok:
            _stderr(
                "[NovaAuth] _verify_user_in_db FAIL: no row for user_id="
                + user_id + " email=" + email + "\n"
            )
        else:
            _stderr(
                "[NovaAuth] _verify_user_in_db OK: user_id="
                + user_id + " email=" + email + "\n"
            )
        return ok
    except e:
        _stderr(
            "[NovaAuth] _verify_user_in_db EXCEPTION: " + String(e)
            + " | user_id=" + user_id + " email=" + email + "\n"
        )
        return False


def _slice_from(s: String, start: Int) -> String:
    """Return ``s[start:]`` as a new String."""
    var n = s.byte_length()
    if start >= n:
        return ""
    var out = String(capacity=n - start)
    var p = s.unsafe_ptr()
    for i in range(start, n):
        out += chr(Int(p[unsafe_offset=i]))
    return out^


def _jwt_verify_claims(secret: String, token: String) raises -> PythonObject:
    """Verify a JWT and return the claims dict.

    Delegates to ``nova.security.jwt_verify`` — kept as a thin
    wrapper so the middleware only depends on the public API.
    """
    from nova.security import jwt_verify
    return jwt_verify(secret, token)


def require_role(req: NovaRequest, allowed: String) raises -> Bool:
    """Check whether the authenticated user has one of the allowed roles.

    ``allowed`` is a comma‑separated list like ``"admin,moderator"``.

    Returns:
        ``True`` if the user's role is in the allowed list.

    Usage inside a handler::

        if not require_role(req, "admin"):
            return json('{"error":"Forbidden"}', 403).
    """
    try:
        user_role = req.state["role"]
    except:
        return False

    if user_role == "admin":
        # Admin has all permissions — short‑circuit
        return True

    var n = allowed.byte_length()
    var p = allowed.unsafe_ptr()
    var start = 0
    for i in range(n + 1):
        if i == n or Int(p[i]) == ord(","):
            var end = i
            # Trim whitespace
            while start < end and Int(p[start]) == ord(" "):
                start += 1
            while end > start and Int(p[end - 1]) == ord(" "):
                end -= 1
            if start < end:
                var role = _slice_at(allowed, start, end)
                if role == user_role:
                    return True
            start = i + 1

    return False


def _slice_at(s: String, start: Int, end: Int) -> String:
    """Return ``s[start:end]`` as a new String."""
    if start >= end:
        return ""
    var out = String(capacity=end - start)
    var p = s.unsafe_ptr()
    for i in range(start, end):
        out += chr(Int(p[i]))
    return out^
