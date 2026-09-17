"""Server-side sessions for Nova.

Sessions live on the server (memory or Redis) while the browser only holds
an opaque signed cookie. See :mod:`nova.session.middleware` for the full
API documentation and usage examples.

Two ways to read and write a session:

* ``session_get_str`` / ``session_set_str`` / ``session_del_str`` /
  ``session_data`` — Mojo (``Dict[String, String]`` in ``req.scope``).
  Nothing here crosses into CPython; prefer these.
* ``session_get`` / ``session_set`` — the 1.0 ``PythonObject`` pair, kept
  as a bridge over the same state.
"""
from nova.session.middleware import (
    SessionMiddleware,
    mount_session,
    session_get,
    session_set,
    session_get_str,
    session_set_str,
    session_del_str,
    session_data,
    session_touch,
    session_destroy,
    session_rotate,
    session_id,
)
from nova.session.store import RedisSessionStore, SessionMemory
