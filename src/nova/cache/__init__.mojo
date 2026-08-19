"""``nova.cache`` — HTTP response caching with ETag support.

## Public API

```mojo
from nova.cache import (
    CacheMiddleware, CacheConfig,
    CacheEntry, ResponseCache,
    generate_etag,
)
```

* ``CacheMiddleware`` — response cache middleware (ETag + 304).
* ``CacheConfig`` — permissive / production presets.
* ``ResponseCache`` — thread-safe in-memory cache.
* ``generate_etag(body) -> String`` — SHA-256 ETag from body bytes.
"""

from nova.cache.types import (
    CacheEntry,
    CacheConfig,
    ResponseCache,
    CacheMiddleware,
    _gen_etag as generate_etag,
)
