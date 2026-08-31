"""Server-side sessions for Nova.

Sessions live on the server (memory or Redis) while the browser only holds
an opaque signed cookie. See :mod:`nova.session.middleware` for the full
API documentation and usage examples.
"""
from nova.session.middleware import (
    SessionMiddleware,
    mount_session,
    session_get,
    session_set,
    session_touch,
    session_destroy,
    session_rotate,
    session_id,
)
from nova.session.store import RedisSessionStore
