"""Nova built-in middlewares — production-ready, configurable.

Each middleware is a standalone struct with an ``install()`` method
that returns a ``MiddlewareHandler``. Register them with
``Nova.add_middleware()`` before starting the server.

Middleware ordering matters — register in this recommended sequence:

1. ``RequestIDMiddleware`` — inject request ID first
2. ``RecoveryMiddleware`` — catch panics
3. ``LoggerMiddleware`` — log all requests
4. ``CORSMiddleware`` — handle CORS
5. ``RateLimitMiddleware`` — enforce rate limits
6. ``CompressionMiddleware`` — compress responses (runs outermost
   on the response path to compress the final body)

Usage::

    from nova.middlewares import (
        RequestIDMiddleware, RecoveryMiddleware, LoggerMiddleware,
        CORSMiddleware, RateLimitMiddleware, CompressionMiddleware,
    )

    var app = Nova()

    var rid = RequestIDMiddleware()
    app.add_middleware(rid.install()^)

    var recovery = RecoveryMiddleware()
    app.add_middleware(recovery.install()^)

    var logger = LoggerMiddleware()
    app.add_middleware(logger.install()^)

    var cors = CORSMiddleware.permissive()
    app.add_middleware(cors.install()^)

    var rl = RateLimitMiddleware(rate=100, burst=20)
    app.add_middleware(rl.install()^)

    var comp = CompressionMiddleware()
    app.add_middleware(comp.install()^)
"""

from nova.middlewares.cors import (
    CORSMiddleware,
    CorsConfig,
)
from nova.middlewares.logger import (
    LoggerMiddleware,
    LOG_LEVEL_DEBUG,
    LOG_LEVEL_INFO,
    LOG_LEVEL_WARN,
    LOG_LEVEL_ERROR,
)
from nova.middlewares.recovery import RecoveryMiddleware
from nova.middlewares.compression import CompressionMiddleware
from nova.middlewares.problem import ProblemDetailsMiddleware
from nova.middlewares.legacy_errors import LegacyErrorBodiesMiddleware
from nova.middlewares.ratelimit import RateLimitMiddleware
from nova.middlewares.requestid import RequestIDMiddleware
