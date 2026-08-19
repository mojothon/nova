"""Nova testing utilities — in-process test client and response helpers.

Provides ``TestClient`` for exercising Nova applications without a TCP
socket, plus lightweight response body extractors (``body_text``,
``body_json``) so tests can inspect handler output directly.
"""

from nova.testing.client import (
    TestClient,
    body_text,
    body_json,
    body_lines,
)
