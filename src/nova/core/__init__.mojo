"""``nova.core`` — dependency-free building blocks.

Kept deliberately free of imports from the rest of Nova (no ``nova.http``,
no Python interop) so that anything — including ``nova.security`` — can
depend on it without an import cycle.
"""

from nova.core.json_escape import (
    json_escape,
    json_escape_bytes,
    needs_escape,
    scan_plain_string,
)
