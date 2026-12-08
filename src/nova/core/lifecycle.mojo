"""Request Lifecycle Hooks for Nova applications.

Provides four hook types modelled on Flask/Starlette patterns:

- ``StartHandler`` — runs once when ``app.run()`` starts (e.g. DB warm-up).
- ``ShutdownHandler`` — runs once when the process exits (e.g. close connections).
- ``BeforeRequestHook`` — runs before every request (e.g. logging, auth setup).
- ``AfterRequestHook`` — runs after every response, modifying the response
  in-place (e.g. add headers, transform body).

Usage::

    def on_start() raises -> Bool:
        print("Server is starting")
        return True

    def log_req(method, path) raises -> Bool:
        print(method, path)
        return True

    def add_header(var resp) raises -> Response:
        resp.headers.set("X-Nova", "1")
        return resp

    app.on_startup(StartHandler(on_start))
    app.before_request(BeforeRequestHook(log_req))
    app.after_request(AfterRequestHook(add_header))
"""

# 同 core/request.mojo：从定义处导入，避开 nova.http 聚合入口的循环。
from nova.http.response import Response


# ── Application-level Hooks ────────────────────────────────────────────

struct StartHandler(Movable, Copyable):
    """Startup callback: ``def() raises thin -> Bool``.

    Runs once before the server begins accepting connections.
    The return value is ignored — always return ``True`` (needed
    for Mojo 1.0b2 ``raises`` / ``raises thin`` compatibility).
    """

    var f: def() raises thin -> Bool

    def __init__(out self, f: def() raises thin -> Bool):
        self.f = f


struct ShutdownHandler(Movable, Copyable):
    """Shutdown callback: ``def() raises thin -> Bool``.

    Runs once after the server event loop exits.
    The return value is ignored — always return ``True`` (needed
    for Mojo 1.0b2 ``raises`` / ``raises thin`` compatibility).
    """

    var f: def() raises thin -> Bool

    def __init__(out self, f: def() raises thin -> Bool):
        self.f = f


# ── Per-request Hooks ──────────────────────────────────────────────────

struct BeforeRequestHook(Movable, Copyable):
    """Pre-request callback: ``def(method, path) raises thin -> Bool``.

    Runs before the route handler on every request.  Useful for
    logging, rate-limiting lookups, or seeding per-request state via
    middleware.

    The return value is currently ignored but must be ``True`` (used as
    an explicit return to satisfy Mojo 1.0b2 function-pointer
    compatibility between ``raises`` and ``raises thin`` signatures).

    For full ``NovaRequest`` access (body, headers, state), register a
    :class:`~nova.middlewares.pipeline.MiddlewareHandler` instead.
    """

    var f: def(String, String) raises thin -> Bool

    def __init__(out self, f: def(String, String) raises thin -> Bool):
        self.f = f


struct AfterRequestHook(Movable, Copyable):
    """Post-response callback: ``def(var Response) raises thin -> Response``.

    Runs after the route handler produces a response (including error
    responses).  The handler takes ownership of the ``Response`` and
    **must** return a ``Response`` (the original or a modified one).

    Hooks are applied in registration order via tail recursion to
    avoid Mojo 1.0b2 for-loop ownership-reassignment limitations.

    Note: ``var`` in the signature means the hook receives
    **move-only ownership** of the Response — it can read, mutate,
    and reassign fields freely.
    """

    var f: def(var Response) raises thin -> Response

    def __init__(out self, f: def(var Response) raises thin -> Response):
        self.f = f
