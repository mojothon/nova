"""``nova.routing`` — route definition, grouping, and API versioning.

## Public API

```mojo
from nova.routing import (
    Router, RouterGroup, RouteRecord,
    VersionedGroup, Strategy,
    parse_version_header, extract_query_version,
)
```

* ``Router`` — Segment Trie (Radix Tree) based route dispatcher.
* ``RouterGroup`` — prefix-based route group for modular organisation.
* ``VersionedGroup`` — API versioned route group (path/header/query strategies).
* ``Strategy`` — Path, Header, or Query versioning strategy enum.
"""

from nova.routing.router import Router
from nova.routing.group import RouterGroup, RouteRecord
from nova.routing.versioning import (
    VersionedGroup, Strategy, VersionedRouteRecord,
    parse_version_header, extract_query_version,
)
