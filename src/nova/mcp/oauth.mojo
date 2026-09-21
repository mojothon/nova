"""MCP OAuth — RFC 7591 dynamic client registration plus OAuth 2.1 / PKCE
authorization for the MCP server, and a small PKCE helper for clients.

The :func:`nova.mcp.server.mcp_handler` gate consults
:func:`mcp_oauth_required` / :func:`mcp_oauth_check_auth` on every JSON-RPC
request: when OAuth is enabled a request without a valid ``Bearer`` token is
rejected with ``401``.

Quick start (server)::

    from nova.mcp import mcp_init_server, mcp_handler
    from nova.mcp.oauth import mount_oauth, mcp_set_oauth_required

    mcp_init_server(server^)
    mcp_set_oauth_required(True)
    mount_oauth(mut app)   # POST /oauth/register · GET /oauth/authorize · POST /oauth/token
    app.post("/mcp", mcp_handler)

Client flow (PKCE)::

    var pair = pkce_pair()                          # {"verifier": ..., "challenge": ...}
    # 1. POST /oauth/register  → client_id
    # 2. user visits GET {base}/authorize?client_id=...&code_challenge=...&redirect_uri=...
    # 3. exchange the code:
    var token = oauth_exchange_code(base, client_id, code, verifier, redirect_uri)
    var client = McpClient(base_url="...").with_bearer(token)
"""

from std.python import Python, PythonObject
from std.collections import List

from json.prelude import loads, dumps
from json.value import Value

from nova.app import Nova
from nova.core.rand import random_bytes, random_hex
from nova.core.request import NovaRequest
from nova.http.responses import redirect, json as nova_json, Response
from nova.mcp.types import _new_array, _new_object
from nova.security.sha256 import sha256

# ── Store ───────────────────────────────────────────────────────────────


def _oauth_store() raises -> PythonObject:
    """Return the ``sys._nova_mcp["oauth"]`` config dict (lazily created)."""
    var sys = Python.import_module("sys")
    var store = Python.evaluate("lambda s: s._nova_mcp")(sys)
    var oauth = Python.evaluate("lambda d: d.get('oauth')")(store)
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(oauth))
    )
    if is_none != 0:
        var cfg = Python.dict()
        _ = cfg.__setitem__(PythonObject("required"), value=PythonObject(False))
        _ = cfg.__setitem__(PythonObject("clients"), value=Python.dict())
        _ = cfg.__setitem__(PythonObject("codes"), value=Python.dict())
        _ = cfg.__setitem__(PythonObject("tokens"), value=Python.dict())
        _ = cfg.__setitem__(PythonObject("token_ttl"), value=PythonObject(3600))
        _ = cfg.__setitem__(PythonObject("code_ttl"), value=PythonObject(600))
        _ = store.__setitem__(PythonObject("oauth"), value=cfg)
        oauth = cfg
    return oauth


# ── PKCE helpers ────────────────────────────────────────────────────────


def pkce_verifier() raises -> String:
    """Generate a 43-char RFC 7636 ``code_verifier`` (CSPRNG)."""
    return _b64url(random_bytes(32))


def pkce_challenge(verifier: String) raises -> String:
    """S256 code challenge for a verifier (base64url, no padding)."""
    var c = verifier.copy()
    var v = c.as_bytes()
    var data = List[UInt8]()
    for i in range(len(v)):
        data.append(v[i])
    return _b64url(sha256(data))


def _b64url(data: List[UInt8]) -> String:
    """Base64url (RFC 4648 §5) of *data*, without ``=`` padding."""
    var alphabet = String(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    )
    var out = String()
    var i = 0
    var n = len(data)
    while i + 3 <= n:
        var v = (
            UInt32(data[i]) << 16
            | UInt32(data[i + 1]) << 8
            | UInt32(data[i + 2])
        )
        out += String(alphabet[byte=Int((v >> 18) & 0x3F)])
        out += String(alphabet[byte=Int((v >> 12) & 0x3F)])
        out += String(alphabet[byte=Int((v >> 6) & 0x3F)])
        out += String(alphabet[byte=Int(v & 0x3F)])
        i += 3
    var rem = n - i
    if rem == 1:
        var v = UInt32(data[i]) << 16
        out += String(alphabet[byte=Int((v >> 18) & 0x3F)])
        out += String(alphabet[byte=Int((v >> 12) & 0x3F)])
    elif rem == 2:
        var v = UInt32(data[i]) << 16 | UInt32(data[i + 1]) << 8
        out += String(alphabet[byte=Int((v >> 18) & 0x3F)])
        out += String(alphabet[byte=Int((v >> 12) & 0x3F)])
        out += String(alphabet[byte=Int((v >> 6) & 0x3F)])
    return out


def pkce_pair() raises -> PythonObject:
    """Return ``{"verifier": ..., "challenge": ...}`` for a PKCE flow."""
    var verifier = pkce_verifier()
    var d = Python.dict()
    _ = d.__setitem__(PythonObject("verifier"), value=PythonObject(verifier))
    _ = d.__setitem__(
        PythonObject("challenge"), value=PythonObject(pkce_challenge(verifier))
    )
    return d


# ── Auth gate (consulted by nova.mcp.server.mcp_handler) ────────────────


def mcp_set_oauth_required(require: Bool) raises:
    """Enable/disable the MCP bearer-token gate on :func:`mcp_handler`."""
    var oauth = _oauth_store()
    _ = oauth.__setitem__(PythonObject("required"), value=PythonObject(require))


def mcp_oauth_required() raises -> Bool:
    var oauth = _oauth_store()
    var r = Python.evaluate("lambda o: bool(o.get('required', False))")(oauth)
    return Bool(py=Python.int(r))


def mcp_oauth_check_auth(auth_header: String) raises -> Bool:
    """Validate ``Authorization: Bearer <token>`` against issued tokens."""
    if auth_header == "":
        return False
    var parts = Python.evaluate("lambda s: s.split(' ', 1)")(
        PythonObject(auth_header)
    )
    var scheme = String(
        Python.evaluate("lambda p: p[0] if len(p) > 0 else ''")(parts)
    )
    var token = String(
        Python.evaluate("lambda p: p[1] if len(p) > 1 else ''")(parts)
    )
    if scheme.lower() != "bearer" or token == "":
        return False
    var oauth = _oauth_store()
    var tokens = Python.evaluate("lambda o: o.get('tokens', {})")(oauth)
    var entry = Python.evaluate("lambda d, k: d.get(k)")(
        tokens, PythonObject(token)
    )
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(entry))
    )
    if is_none != 0:
        return False
    var now = Float64(py=Python.float(
        Python.evaluate("lambda: __import__('time').time()")()
    ))
    var exp = Float64(py=Python.float(
        Python.evaluate("lambda e: float(e.get('expires_at', 0))")(entry)
    ))
    return now < exp


# ── Server endpoints ────────────────────────────────────────────────────


def mount_oauth(mut app: Nova, path: String = "/oauth") raises:
    """Register the OAuth endpoints on *app*.

    - ``POST {path}/register``  — RFC 7591 dynamic client registration
    - ``GET  {path}/authorize`` — PKCE authorization (S256/plain)
    - ``POST {path}/token``     — authorization-code → access token
    """
    app.post(path + "/register", _oauth_register)
    app.get(path + "/authorize", _oauth_authorize)
    app.post(path + "/token", _oauth_token)


def _py_str_list(items: Value) raises -> PythonObject:
    """Materialize a JSON string array as a real Python ``list``.

    The only remaining Python container on the OAuth paths: a client
    record is *state*, and :func:`_oauth_authorize` membership-tests the
    caller's ``redirect_uri`` against it (``r in u``).  Responses, by
    contrast, are built as ``json.Value`` and serialized with
    ``dumps()`` — no dict doubles as a JSON container any more.
    """
    var out = Python.list()
    for i in range(items.array_count()):
        _ = out.append(PythonObject(items[i].string_value()))
    return out


def _oauth_register(req: NovaRequest) raises -> Response:
    """RFC 7591 dynamic client registration (returns ``client_id``)."""
    var raw = req.body_text()
    if raw.byte_length() == 0:
        raw = "{}"
    var data = loads(raw)

    var client_name = "nova-client"
    try:
        var named = data["client_name"]
        if named.is_string():
            client_name = named.string_value()
    except:
        pass
    var uris = _new_array()
    try:
        var asked = data["redirect_uris"]
        if asked.is_array():
            uris = asked.copy()
    except:
        pass
    var client_id = "client-" + random_hex(8)
    var client_secret = random_hex(24)
    var oauth = _oauth_store()
    var clients = Python.evaluate("lambda o: o['clients']")(oauth)
    var entry = Python.dict()
    _ = entry.__setitem__(PythonObject("client_name"), value=PythonObject(client_name))
    _ = entry.__setitem__(PythonObject("client_secret"), value=PythonObject(client_secret))
    _ = entry.__setitem__(PythonObject("redirect_uris"), value=_py_str_list(uris))
    _ = clients.__setitem__(PythonObject(client_id), value=entry)
    var grant_types = _new_array()
    _ = grant_types.append(Value("authorization_code"))
    var resp = _new_object()
    resp.set("client_id", Value(client_id))
    resp.set("client_secret", Value(client_secret))
    resp.set("redirect_uris", uris)
    resp.set("grant_types", grant_types)
    resp.set("token_endpoint_auth_method", Value("none"))
    return nova_json(dumps(resp), status=201)


def _oauth_authorize(req: NovaRequest) raises -> Response:
    """PKCE authorize endpoint (GET).  Returns a 302 redirect carrying the
    one-time code, or JSON for ``redirect_uri=urn:ietf:wg:oauth:2.0:oob``.
    """
    var client_id = req.query("client_id")
    var redirect_uri = req.query("redirect_uri")
    var challenge = req.query("code_challenge")
    var method = req.query("code_challenge_method")
    if method == "":
        method = "S256"
    var state = req.query("state")
    if client_id == "" or redirect_uri == "" or challenge == "":
        return nova_json(
            '{"error":"invalid_request","error_description":"missing client_id, redirect_uri or code_challenge"}',
            status=400,
        )
    if method != "S256" and method != "plain":
        return nova_json(
            '{"error":"invalid_request","error_description":"unsupported code_challenge_method"}',
            status=400,
        )
    var oauth = _oauth_store()
    var clients = Python.evaluate("lambda o: o.get('clients', {})")(oauth)
    var client = Python.evaluate("lambda d, k: d.get(k)")(
        clients, PythonObject(client_id)
    )
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(client))
    )
    if is_none != 0:
        return nova_json('{"error":"invalid_client"}', status=400)
    var uris = Python.evaluate("lambda c: c.get('redirect_uris', [])")(client)
    var uri_ok = Int(
        py=Python.evaluate("lambda u, r: int(r in u)")(uris, PythonObject(redirect_uri))
    )
    if uri_ok == 0:
        return nova_json(
            '{"error":"invalid_request","error_description":"redirect_uri not registered"}',
            status=400,
        )
    var code = "code-" + random_hex(12)
    var codes = Python.evaluate("lambda o: o['codes']")(oauth)
    var entry = Python.dict()
    _ = entry.__setitem__(PythonObject("client_id"), value=PythonObject(client_id))
    _ = entry.__setitem__(PythonObject("challenge"), value=PythonObject(challenge))
    _ = entry.__setitem__(PythonObject("method"), value=PythonObject(method))
    _ = entry.__setitem__(PythonObject("redirect_uri"), value=PythonObject(redirect_uri))
    var ttl = Int(
        py=Python.evaluate("lambda o: int(o.get('code_ttl', 600))")(oauth)
    )
    var now = Float64(py=Python.float(
        Python.evaluate("lambda: __import__('time').time()")()
    ))
    _ = entry.__setitem__(PythonObject("expires_at"), value=PythonObject(now + Float64(ttl)))
    _ = codes.__setitem__(PythonObject(code), value=entry)
    if redirect_uri == "urn:ietf:wg:oauth:2.0:oob":
        var d = _new_object()
        d.set("code", Value(code))
        if state != "":
            d.set("state", Value(state))
        return nova_json(dumps(d))
    var sep = "&" if redirect_uri.find("?") != -1 else "?"
    var loc = redirect_uri + sep + "code=" + code
    if state != "":
        loc += "&state=" + state
    return redirect(loc)


def _oauth_token(req: NovaRequest) raises -> Response:
    """Token endpoint: exchanges a PKCE-verified code for an access token."""
    var urlparse = Python.import_module("urllib.parse")
    var form = Python.evaluate(
        "lambda u, b: u.parse_qs(b, keep_blank_values=True)"
    )(urlparse, PythonObject(req.body_text()))
    var get1 = Python.evaluate("lambda d, k: d.get(k, [''])[0]")
    var grant_type = String(get1(form, PythonObject("grant_type")))
    var code = String(get1(form, PythonObject("code")))
    var verifier = String(get1(form, PythonObject("code_verifier")))
    var client_id = String(get1(form, PythonObject("client_id")))
    var redirect_uri = String(get1(form, PythonObject("redirect_uri")))
    if grant_type != "authorization_code":
        return nova_json('{"error":"unsupported_grant_type"}', status=400)
    var oauth = _oauth_store()
    var codes = Python.evaluate("lambda o: o.get('codes', {})")(oauth)
    var entry = Python.evaluate("lambda d, k: d.get(k)")(
        codes, PythonObject(code)
    )
    var is_none = Int(
        py=Python.int(Python.evaluate("lambda o: int(o is None)")(entry))
    )
    if is_none != 0:
        return nova_json(
            '{"error":"invalid_grant","error_description":"code not found"}',
            status=400,
        )
    var now = Float64(py=Python.float(
        Python.evaluate("lambda: __import__('time').time()")()
    ))
    var exp = Float64(py=Python.float(
        Python.evaluate("lambda e: float(e.get('expires_at', 0))")(entry)
    ))
    if now >= exp:
        return nova_json(
            '{"error":"invalid_grant","error_description":"code expired"}',
            status=400,
        )
    var e_client = String(Python.evaluate("lambda e: e.get('client_id', '')")(entry))
    var e_uri = String(Python.evaluate("lambda e: e.get('redirect_uri', '')")(entry))
    if e_client != client_id or (redirect_uri != "" and e_uri != redirect_uri):
        return nova_json(
            '{"error":"invalid_grant","error_description":"client/redirect mismatch"}',
            status=400,
        )
    var method = String(Python.evaluate("lambda e: e.get('method', 'S256')")(entry))
    var challenge = String(Python.evaluate("lambda e: e.get('challenge', '')")(entry))
    var pkce_ok: Bool
    if method == "plain":
        pkce_ok = verifier == challenge
    else:
        pkce_ok = pkce_challenge(verifier) == challenge
    if not pkce_ok:
        return nova_json(
            '{"error":"invalid_grant","error_description":"PKCE verification failed"}',
            status=400,
        )
    # One-time code — consume it
    _ = Python.evaluate("lambda d, k: d.pop(k, None)")(codes, PythonObject(code))
    var token = "mcp-token-" + random_hex(24)
    var tokens = Python.evaluate("lambda o: o['tokens']")(oauth)
    var ttl = Int(
        py=Python.evaluate("lambda o: int(o.get('token_ttl', 3600))")(oauth)
    )
    var tentry = Python.dict()
    _ = tentry.__setitem__(PythonObject("client_id"), value=PythonObject(client_id))
    _ = tentry.__setitem__(PythonObject("expires_at"), value=PythonObject(now + Float64(ttl)))
    _ = tokens.__setitem__(PythonObject(token), value=tentry)
    var resp = _new_object()
    resp.set("access_token", Value(token))
    resp.set("token_type", Value("Bearer"))
    resp.set("expires_in", Value(ttl))
    return nova_json(dumps(resp))


# ── Client helper ───────────────────────────────────────────────────────


def oauth_exchange_code(
    base_url: String,
    client_id: String,
    code: String,
    verifier: String,
    redirect_uri: String,
) raises -> String:
    """Exchange an authorization code for an access token (client side).

    POSTs ``application/x-www-form-urlencoded`` to
    ``{base_url}/token`` (PKCE ``S256``) and returns the access token.
    """
    var urllib = Python.import_module("urllib.request")
    var urlparse = Python.import_module("urllib.parse")
    var token_url = String(
        Python.evaluate("lambda u: u.rstrip('/') + '/token'")(
            PythonObject(base_url)
        )
    )
    var payload = Python.dict()
    _ = payload.__setitem__(PythonObject("grant_type"), value=PythonObject("authorization_code"))
    _ = payload.__setitem__(PythonObject("code"), value=PythonObject(code))
    _ = payload.__setitem__(PythonObject("client_id"), value=PythonObject(client_id))
    _ = payload.__setitem__(PythonObject("code_verifier"), value=PythonObject(verifier))
    _ = payload.__setitem__(PythonObject("redirect_uri"), value=PythonObject(redirect_uri))
    var body = Python.evaluate("lambda p, d: p.urlencode(d).encode('utf-8')")(
        urlparse, payload
    )
    var req = Python.evaluate(
        "lambda u, url, data: u.Request(url, data=data, headers={"
        "'Content-Type': 'application/x-www-form-urlencoded'})"
    )(urllib, PythonObject(token_url), body)
    var resp = Python.evaluate("lambda u, r: u.urlopen(r, timeout=10)")(urllib, req)
    var text = String(Python.evaluate("lambda r: r.read().decode('utf-8')")(resp))
    var parsed = Python.evaluate("lambda s: __import__('json').loads(s)")(
        PythonObject(text)
    )
    var access = Python.evaluate("lambda d: d.get('access_token', '')")(parsed)
    if String(access) == "":
        raise Error("OAuth token exchange failed: " + text)
    return String(access)
