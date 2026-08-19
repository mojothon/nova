"""Form & multipart upload controllers.

Demonstrates Nova's form/multipart/cookie capabilities:
- ``POST /api/v1/upload`` — multipart file upload
- ``POST /api/v1/form`` — URL-encoded form submission
- ``GET /api/v1/cookies`` — inspect request cookies
- ``POST /api/v1/cookies/set`` — set a response cookie
"""

from flare.http import Response, Cookie
from nova.core.request import NovaRequest
from nova.http.responses import json, text, set_cookie


def upload_file(req: NovaRequest) raises -> Response:
    """Handle multipart file upload.

    Expects ``Content-Type: multipart/form-data`` with a ``file`` field.
    Returns the uploaded filename, content type, and byte size as JSON.

    Args:
        req: Incoming ``NovaRequest`` with multipart body.

    Returns:
        JSON with upload metadata (200) or error (400).
    """
    try:
        var multipart = req.multipart()
        var file_opt = multipart.file("file")
        if not file_opt:
            return json('{"error": "No file field in upload"}', 400)

        var part = file_opt.value().copy()
        var content_type = part.content_type
        if content_type == "":
            content_type = "application/octet-stream"

        var msg = (
            '{"filename": "'
            + part.filename
            + '", "content_type": "'
            + content_type
            + '", "size": '
            + String(len(part.body))
            + "}"
        )
        return json(msg, 200)
    except e:
        return json('{"error": "Upload failed"}', 400)


def submit_form(req: NovaRequest) raises -> Response:
    """Handle URL-encoded form submission.

    Expects ``Content-Type: application/x-www-form-urlencoded``.
    Reads ``name`` and ``email`` fields.

    Args:
        req: Incoming ``NovaRequest`` with form body.

    Returns:
        JSON echoing the submitted fields (200) or error (400).
    """
    try:
        var form = req.form()
        var name = form.get("name")
        var email = form.get("email")

        # Simple JSON string building (avoids Python interop overhead)
        var msg = '{"name": "' + name + '", "email": "' + email + '"}'
        return json(msg, 200)
    except e:
        return json('{"error": "Form parse failed"}', 400)


def inspect_cookies(req: NovaRequest) raises -> Response:
    """Return all cookies from the request as JSON.

    Demonstrates ``req.cookies()`` — parses the ``Cookie`` header
    and returns the cookie string with count.

    Args:
        req: Incoming ``NovaRequest``.

    Returns:
        JSON object with cookie header and count (200).
    """
    try:
        var jar = req.cookies()
        var n = jar.len()
        if n == 0:
            return json('{"cookies": "", "count": 0}', 200)

        var header = jar.to_request_header()
        var msg = '{"cookies": "' + header + '", "count": ' + String(n) + '}'
        return json(msg, 200)
    except e:
        return json('{"error": "Cookie parse failed"}', 400)


def set_response_cookie(req: NovaRequest) raises -> Response:
    """Set a session cookie on the response.

    Demonstrates ``set_cookie()`` — creates an ``HttpOnly``,
    ``Secure``, ``SameSite=Lax`` session cookie.

    Args:
        req: Incoming ``NovaRequest`` (unused).

    Returns:
        JSON confirmation with ``Set-Cookie`` header (200).
    """
    try:
        var resp = json('{"message": "Cookie set"}', 200)
        set_cookie(
            resp,
            Cookie(
                "nova_session",
                "demo-session-token",
                path="/",
                http_only=True,
                secure=False,  # Set True in production (HTTPS)
                same_site="Lax",
            ),
        )
        return resp^
    except e:
        return json('{"error": "Failed to set cookie"}', 500)
