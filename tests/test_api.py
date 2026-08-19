#!/usr/bin/env python3
"""Nova API Integration Tests — JWT auth flow + user CRUD.

Prerequisites:
    ./nova must be running on 127.0.0.1:8080 (start with: ./nova --workers 2)

Usage:
    python3 tests/test_api.py
"""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any


BASE = "http://127.0.0.1:8080"
OK = 0
FAIL = 0


def _parse_json(body: str) -> Any:
    """Try to parse body as JSON; return raw string if it fails."""
    if not body:
        return {}
    try:
        return json.loads(body)
    except json.JSONDecodeError:
        return body


def do(method: str, path: str, data: dict | None = None, token: str | None = None) -> tuple[int, Any]:
    """Make an HTTP request with JSON body and return (status, parsed_body)."""
    url = BASE + path
    body = json.dumps(data).encode() if data else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            resp_body = r.read().decode()
            return r.status, _parse_json(resp_body)
    except urllib.error.HTTPError as e:
        resp_body = e.read().decode() if e.fp else ""
        return e.code, _parse_json(resp_body)


def do_raw(method: str, path: str, body: bytes | None = None, headers: dict | None = None, token: str | None = None) -> tuple[int, Any]:
    """Make an HTTP request with raw body bytes and custom headers."""
    url = BASE + path
    hdrs = (headers or {}).copy()
    if token:
        hdrs["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(url, data=body, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            resp_body = r.read().decode()
            resp_headers = dict(r.headers)
            return r.status, (_parse_json(resp_body), resp_headers)
    except urllib.error.HTTPError as e:
        resp_body = e.read().decode() if e.fp else ""
        resp_headers = dict(e.headers)
        return e.code, (_parse_json(resp_body), resp_headers)


def check(name: str, cond: bool, detail: str = ""):
    global OK, FAIL
    if cond:
        OK += 1
        print(f"  PASS  {name}")
    else:
        FAIL += 1
        print(f"  FAIL  {name}  —  {detail}")


def banner(title: str):
    print(f"\n{'='*60}")
    print(f"  {title}")
    print(f"{'='*60}")


# =============================================================================
# Test: Health check
# =============================================================================
banner("1. Health Check")

code, _ = do("GET", "/")
check("GET / returns 200", code == 200, f"got {code}")

code, body = do("GET", "/root")
check("GET /root returns 200", code == 200, f"got {code}")

code, _ = do("GET", "/docs")
check("GET /docs returns 200 (Swagger UI)", code == 200, f"got {code}")

code, _ = do("GET", "/openapi.json")
check("GET /openapi.json returns 200", code == 200, f"got {code}")


# =============================================================================
# Test: Auth — Registration
# =============================================================================
banner("2. Auth — Registration")

# Valid registration
code, body = do("POST", "/api/v1/auth/register", {
    "name": "Alice",
    "email": "alice@test.com",
    "password": "secret123",
    "role": "user"
})
check("register valid user → 201", code == 201, f"got {code}: {body}")
if code == 201:
    check("register returns id", "id" in body, str(body))
    check("register returns email", body.get("email") == "alice@test.com", str(body))

# Duplicate email
code, body = do("POST", "/api/v1/auth/register", {
    "name": "AliceDup",
    "email": "alice@test.com",
    "password": "secret456",
})
check("duplicate email → 409", code == 409, f"got {code}: {body}")

# Missing required fields
code, body = do("POST", "/api/v1/auth/register", {"name": "Bob"})
check("missing email+password → 422", code == 422, f"got {code}: {body}")
if code == 422 and isinstance(body, dict) and "detail" in body:
    check("422 has detail array", isinstance(body["detail"], list), str(body))

# Short password
code, body = do("POST", "/api/v1/auth/register", {
    "name": "Carl",
    "email": "carl@test.com",
    "password": "ab",  # min_length=6
})
check("short password → 422", code == 422, f"got {code}: {body}")


# =============================================================================
# Test: Auth — Login + JWT
# =============================================================================
banner("3. Auth — Login & JWT")

# Register second user
code, body = do("POST", "/api/v1/auth/register", {
    "name": "BobTester",
    "email": "bob@test.com",
    "password": "bobpass123",
})
check("register bob → 201", code == 201, f"got {code}: {body}")

# Valid login
TOKEN = None
code, body = do("POST", "/api/v1/auth/login", {
    "email": "bob@test.com",
    "password": "bobpass123",
})
check("login valid → 200", code == 200, f"got {code}: {body}")
if code == 200:
    TOKEN = body.get("token")
    check("login returns token", TOKEN is not None and len(TOKEN) > 10, str(body)[:80])
    check("login returns token_type: Bearer", body.get("token_type") == "Bearer")
    check("login returns expires_in", isinstance(body.get("expires_in"), int))

# Invalid password
code, body = do("POST", "/api/v1/auth/login", {
    "email": "bob@test.com",
    "password": "wrongpass",
})
check("wrong password → 401", code == 401, f"got {code}")

# Invalid email
code, body = do("POST", "/api/v1/auth/login", {
    "email": "nonexistent@test.com",
    "password": "anything",
})
check("non-existent email → 401", code == 401, f"got {code}")

# Missing fields
code, body = do("POST", "/api/v1/auth/login", {"email": "bob@test.com"})
check("login missing password → 422", code == 422, f"got {code}")


# =============================================================================
# Test: Auth — Current User (authenticated)
# =============================================================================
banner("4. Auth — Current User")

if TOKEN:
    code, body = do("GET", "/api/v1/auth/me", token=TOKEN)
    check("GET /me with token → 200", code == 200, f"got {code}: {body}")
    if code == 200:
        check("/me returns id", "id" in body)
        check("/me returns email", body.get("email") == "bob@test.com")
        check("/me returns role", body.get("role") in ("user", "admin", "viewer"))
        check("/me excludes password_hash", "password_hash" not in body, str(body))

# No token
code, body = do("GET", "/api/v1/auth/me")
check("GET /me without token → 401", code == 401, f"got {code}")

# Invalid token
code, body = do("GET", "/api/v1/auth/me", token="not.a.real.token.xxx")
check("GET /me with invalid token → 401", code == 401, f"got {code}")


# =============================================================================
# Test: User CRUD
# =============================================================================
banner("5. User CRUD")

# Create user (POST /users) — requires auth, so we must have a token
crud_id = None  # guard against NameError when create fails
if TOKEN:
    code, body = do("POST", "/users", {
        "name": "TestUser1",
        "email": "test1@crud.com",
        "password": "pass123456",
        "role": "viewer"
    }, token=TOKEN)
    check("POST /users → 201", code == 201, f"got {code}: {body}")
    if code == 201:
        crud_id = body.get("id")
        check("POST /users returns id", crud_id is not None and crud_id > 0)

    # List users
    code, body = do("GET", "/api/v1/users?limit=10", token=TOKEN)
    check("GET /users → 200", code == 200, f"got {code}")
    if code == 200:
        check("GET /users returns 'users' array", "users" in body)
        check("GET /users returns 'total'", "total" in body)
        check("GET /users has rows", isinstance(body.get("users"), list) and len(body["users"]) > 0)

    # Get user by ID
    if crud_id is not None:
        code, body = do("GET", f"/api/v1/users/{crud_id}", token=TOKEN)
        check("GET /users/:id → 200", code == 200, f"got {code}: {body}")
        if code == 200:
            check("GET /users/:id matches name", body.get("name") == "TestUser1")

    # Get non-existent user
    code, body = do("GET", "/api/v1/users/99999", token=TOKEN)
    check("GET /users/99999 → 404", code == 404, f"got {code}")

    # Invalid ID
    code, body = do("GET", "/api/v1/users/abc", token=TOKEN)
    check("GET /users/abc → 400", code == 400, f"got {code}")

    # Pagination
    code, body = do("GET", "/api/v1/users?limit=1&offset=0", token=TOKEN)
    check("GET /users pagination → 200", code == 200 and isinstance(body.get("users"), list) and len(body["users"]) <= 1)
else:
    check("POST /users → 201", False, "login failed — no token available")


# =============================================================================
# Test: Validation — 422 FastAPI-style errors (V0.2 struct deserialization)
# =============================================================================
banner("6. Validation — 422 Errors (V0.2 FastAPI-style)")

# Test that validation errors come through the new parse_body path
code, body = do("POST", "/api/v1/auth/register", {})
check("empty body → 422", code == 422, f"got {code}")
if code == 422 and isinstance(body, dict) and "detail" in body:
    check("422 detail is list", isinstance(body["detail"], list))
    errors = body["detail"]
    check("422 has field-level errors", len(errors) > 0)
    # Check structure
    err0 = errors[0]
    check("422 error has 'loc'", "loc" in err0 or "field" in err0 or "msg" in err0)

# Test with valid data but invalid role enum
code, body = do("POST", "/api/v1/auth/register", {
    "name": "TestEnum",
    "email": "enum@test.com",
    "password": "secret123",
    "role": "superuser"  # Not in enum
})
check("invalid role enum → 422", code == 422, f"got {code}: {body}")


# =============================================================================
# Test: Recovery middleware (crash test)
# =============================================================================
banner("7. Recovery Middleware")

code, body = do("GET", "/api/v1/users/debug/crash")
check("crash endpoint → 500", code == 500, f"got {code}: {body}")


# =============================================================================
# Test: Form & Multipart & Cookies (V1.0 — Nova Flare wrappers)
# =============================================================================

# ── 8. Form URL-encoded submission ────────────────────────────
banner("8. Form — URL-encoded")

form_data = urllib.parse.urlencode({"name": "NovaTest", "email": "nova@test.com"}).encode()
code, (body, _) = do_raw("POST", "/api/v1/forms/form",
    body=form_data,
    headers={"Content-Type": "application/x-www-form-urlencoded"}
)
check("form submission → 200", code == 200, f"got {code}: {body}")
if code == 200:
    check("form returns name", body.get("name") == "NovaTest", str(body))
    check("form returns email", body.get("email") == "nova@test.com", str(body))

# ── 9. File upload ────────────────────────────────────────────
banner("9. Multipart — File Upload")

# Build a simple multipart form manually
boundary = "----NovaTestBoundary"
crlf = "\r\n"
file_content = b"Hello, Nova! This is a test file upload."
filename = "test_upload.txt"

parts = []
parts.append(f"--{boundary}{crlf}".encode())
parts.append(f'Content-Disposition: form-data; name="file"; filename="{filename}"{crlf}'.encode())
parts.append(f"Content-Type: text/plain{crlf}{crlf}".encode())
parts.append(file_content + crlf.encode())
parts.append(f"--{boundary}--{crlf}".encode())

multipart_body = b"".join(parts)
multipart_ct = f"multipart/form-data; boundary={boundary}"

code, (body, _) = do_raw("POST", "/api/v1/forms/upload",
    body=multipart_body,
    headers={"Content-Type": multipart_ct}
)
check("file upload → 200", code == 200, f"got {code}: {body}")
if code == 200:
    check("upload returns filename", body.get("filename") == filename, str(body))
    check("upload returns size", body.get("size") == len(file_content), str(body))
    check("upload returns content_type", body.get("content_type", "") != "", str(body))

# ── 10. Cookies inspection ────────────────────────────────────
banner("10. Cookie — Inspection")

# Send a request with cookies
code, (body, _) = do_raw("GET", "/api/v1/forms/cookies",
    headers={"Cookie": "session_id=abc123; theme=dark; csrf=token123"}
)
check("cookie inspection → 200", code == 200, f"got {code}: {body}")
if code == 200:
    check("cookie count is 3", body.get("count") == 3, str(body))
    check("cookies string non-empty", len(body.get("cookies", "")) > 0, str(body))

# Empty cookies
code, (body, _) = do_raw("GET", "/api/v1/forms/cookies")
check("no cookies → 200 (count 0)", code == 200 and body.get("count") == 0, str(body))

# ── 11. Set-Cookie on response ────────────────────────────────
banner("11. Cookie — Set-Cookie Response")

code, (body, resp_headers) = do_raw("POST", "/api/v1/forms/cookies/set",
    headers={"Content-Type": "application/json"},
    body=b'{}'
)
check("set cookie → 200", code == 200, f"got {code}: {body}")
if code == 200:
    set_cookie_hdr = resp_headers.get("Set-Cookie", "")
    check("Set-Cookie header present", "nova_session" in set_cookie_hdr, set_cookie_hdr)
    check("Set-Cookie HttpOnly", "HttpOnly" in set_cookie_hdr, set_cookie_hdr)
    check("Set-Cookie SameSite=Lax", "SameSite=Lax" in set_cookie_hdr, set_cookie_hdr)

# ── 12. Content-Type detection ────────────────────────────────
banner("12. Content-Type Detection")

code, (body, _) = do_raw("POST", "/api/v1/forms/form",
    body=form_data,
    headers={"Content-Type": "application/x-www-form-urlencoded"}
)
check("form with correct Content-Type → 200", code == 200, str(body))

# Missing Content-Type for multipart should fail gracefully
code, (body, _) = do_raw("POST", "/api/v1/forms/upload",
    body=b"not-multipart-data",
    headers={}
)
check("multipart without Content-Type → 400", code == 400, str(body))

# =============================================================================
# Summary
# =============================================================================
banner(f"Results: {OK} passed, {FAIL} failed, {OK+FAIL} total")

if FAIL > 0:
    print("\n*** SOME TESTS FAILED ***")
    sys.exit(1)
else:
    print("\n*** ALL TESTS PASSED ***")
    sys.exit(0)
