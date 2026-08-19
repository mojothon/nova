"""Nova DI — lightweight dependency injection container.

Provides app-level registration and per-request scope resolution
via a Python dict stored in ``NovaRequest.di``.  Built for Mojo
1.0b2: no runtime reflection — all type conversions are explicit
helpers.
"""

from nova.di.container import DIContainer
