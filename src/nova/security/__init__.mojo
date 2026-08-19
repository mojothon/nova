"""
``nova.security`` — authentication, authorisation, and hardening primitives.

## Public API

```mojo
from nova.security import (
    # Auth
    jwt_create, jwt_verify,
    hash_password, verify_password,
    # CSRF
    CsrfMiddleware, CsrfConfig, csrf_set_cookie,
    # Security headers
    SecurityHeadersMiddleware, SecurityHeadersConfig,
)
```

* :func:`jwt_create(secret, user_id, role, email, expires_in) -> String` —
  Create a signed HS256 JWT with email claim for user identity verification.
* :func:`jwt_verify(secret, token) -> PythonObject` —
  Verify signature and expiration, return claims dict.
* :func:`hash_password(plaintext) -> String` —
  Hash via mojo-bcrypt native KDF (``$nova-bcrypt$`` format).
* :func:`verify_password(plaintext, hashed) -> Bool` —
  Verifies native and legacy ``$2b$`` formats.
* ``CsrfMiddleware`` — Double-submit cookie CSRF protection.
* ``SecurityHeadersMiddleware`` — Helmet-style security response headers.
"""

from nova.security.jwt import jwt_create, jwt_verify
from nova.security.hash import hash_password, verify_password
from nova.security.csrf import (
    CsrfMiddleware, CsrfConfig, csrf_set_cookie,
)
from nova.security.headers import (
    SecurityHeadersMiddleware, SecurityHeadersConfig,
)
