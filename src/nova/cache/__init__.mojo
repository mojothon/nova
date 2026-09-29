"""``nova.cache`` — HTTP response caching with ETag support.

## Public API

```mojo
from nova.cache import (
    CacheMiddleware, CacheConfig,
    CacheEntry, CacheEntryData, ResponseCache, RedisResponseCache,
    generate_etag,
)
```

* ``CacheMiddleware`` — response cache middleware (ETag + 304).
* ``CacheConfig`` — permissive / production / redis presets.
* ``ResponseCache`` — thread-safe in-memory cache.
* ``RedisResponseCache`` — distributed cache backed by a shared Redis
  server (entries visible to every Nova worker / host).
* ``generate_etag(body) -> String`` — SHA-256 ETag from body bytes.
* ``CacheEntryData`` — one cached response: what :meth:`lookup` returns.

Reading a cache::

```mojo
var cache = ResponseCache()
var hit = cache.lookup("GET:/thing")   # Optional[CacheEntryData]
if hit:
    print(hit.value().etag)
```

:meth:`ResponseCache.lookup` is the reader, and it is pure Mojo — it is
what the middleware itself uses, and the reason that middleware can
promise ``python_free`` (for the in-memory backend; the Redis one is a
round-trip by construction and stays silent).

⚠️ ``ResponseCache.get()`` is **gone as of 5.0.0**. It returned a Python
dict and that dict was the last reason this type reached CPython at all;
see the migration guide.
"""

from nova.cache.types import (
    CacheEntry,
    CacheConfig,
    ResponseCache,
    CacheMiddleware,
    _gen_etag as generate_etag,
)
from nova.cache.store import (
    CacheEntryData,
)
from nova.cache.redis_cache import (
    RedisResponseCache,
)
