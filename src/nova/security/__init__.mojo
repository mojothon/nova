"""
``nova.security`` — authentication, authorisation, and hardening primitives.

## Public API

```mojo
from nova.security import (
    # Auth
    jwt_create, jwt_verify, jwt_verify_json,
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
* :func:`jwt_verify_json(secret, token) -> json.Value` —
  Same verification, claims as a native ``json.Value`` (no Python).
* :func:`hash_password(plaintext) -> String` —
  Hash with the native pure-Mojo bcrypt_pbkdf (``$nova-bcrypt$`` format).
* :func:`verify_password(plaintext, hashed) -> Bool` —
  Verifies native (pure Mojo) and legacy ``$2b$`` formats; the legacy
  branch is the only path that still reaches for Python ``bcrypt``.
* ``CsrfMiddleware`` — Double-submit cookie CSRF protection.
* ``SecurityHeadersMiddleware`` — Helmet-style security response headers.

* :func:`redact_value(value) -> String` — render secrets as
  ``[secret, N bytes]`` so logs keep the shape but not the credential.
* :func:`redact_headers(headers)` / :func:`redact_headers_in_place(headers)` —
  mask credential-bearing entries of a ``HeaderMap``.
* :func:`redact_wire(raw_bytes) -> String` — same, over raw HTTP bytes
  (the shape you paste from a transport trace).
"""

from nova.security.jwt import jwt_create, jwt_verify, jwt_verify_json
from nova.security.hash import hash_password, verify_password
from nova.security.csrf import (
    CsrfMiddleware, CsrfConfig, csrf_set_cookie,
)
from nova.security.headers import (
    SecurityHeadersMiddleware, SecurityHeadersConfig,
)
from nova.security.redact import (
    is_sensitive_header,
    redact_value,
    redact_header_value,
    redact_headers,
    redact_headers_in_place,
    redact_header_summary,
    redact_wire,
    sensitive_header_names,
)
