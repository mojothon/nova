# === Test: MCP OAuth 2.1 PKCE endpoints ===
# Covers the register -> authorize -> token flow plus four negative paths.
# This surface had no test at all before; the register/token responses are
# now built as json.Value, so these assertions also pin down that the payload
# stays valid JSON with the expected fields and nested arrays.
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject

from nova.http import HeaderMap
from nova.http.request import Request
from flare.net import SocketAddr, IpAddr
from nova.core.request import NovaRequest
from nova.testing.client import TestClient, body_text, body_json
from nova.app import Nova
from nova.mcp.oauth import (
    oauth_exchange_code,
    mount_oauth, pkce_pair, pkce_challenge, pkce_verifier,
    mcp_oauth_check_auth, _oauth_store, _b64url,
    mcp_set_oauth_authorizer, mcp_oauth_subject, mcp_oauth_scope,
    mcp_set_oauth_require_identity, mcp_oauth_require_identity,
    mcp_set_oauth_required, mcp_oauth_required,
)
from nova.mcp.registration import mcp_init_server
from nova.mcp.server import McpServer, mcp_handler_get
from nova.mcp.session import _mcp_issue_session, _mcp_sessions
from nova.mcp.types import McpServerCapabilities, McpServerInfo

comptime OOB = "urn:ietf:wg:oauth:2.0:oob"


def assert_true(condition: Bool, msg: String = "") raises:
    """Helper: fail loudly when *condition* is false."""
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Helper: convert String to List[UInt8] using memcpy."""
    var n = s.byte_length()
    var body_bytes = List[UInt8]()
    if n == 0:
        return body_bytes^
    body_bytes.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=body_bytes.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return body_bytes^


def _init_store() raises:
    """Ensure ``sys._nova_mcp`` exists — ``mount_oauth`` writes into it."""
    var caps = McpServerCapabilities(tools=True)
    var server = McpServer(McpServerInfo("OauthTestServer", "0.1"), caps)
    mcp_init_server(server^)
    mcp_set_oauth_authorizer(Python.evaluate("lambda auth, cid, uri, scope: 'test-user'"))


def test_dynamic_client_registration_shape() raises:
    """Registration returns client_id/secret and echoes redirect_uris."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var body = _str_to_bytes(
        '{"redirect_uris":["' + OOB + '","https://example.com/cb"],'
        '"client_name":"probe-client"}'
    )
    var resp = client.post("/oauth/register", body=body^, headers=headers^)
    assert_true(resp.status == 201, "register returns 201 Created")

    var parsed = body_json(resp)
    assert_true(
        parsed["client_id"].string_value().startswith("client-"),
        "client_id has the client- prefix",
    )
    assert_true(
        parsed["client_secret"].string_value().byte_length() == 48,
        "client_secret is random_hex(24) = 48 chars",
    )
    assert_true(
        parsed["token_endpoint_auth_method"].string_value() == "none",
        "public client → token_endpoint_auth_method is none",
    )
    var grants = parsed["grant_types"]
    assert_true(grants.is_array(), "grant_types is a JSON array")
    assert_true(grants.array_count() == 1, "grant_types has exactly one entry")
    assert_true(
        grants[0].string_value() == "authorization_code",
        "grant_types[0] is 'authorization_code'",
    )
    var uris = parsed["redirect_uris"]
    assert_true(uris.array_count() == 2, "both redirect_uris round-trip")
    assert_true(
        uris[0].string_value() == OOB, "redirect_uri order is preserved"
    )
    assert_true(
        uris[1].string_value() == "https://example.com/cb",
        "second redirect_uri comes back unchanged",
    )


def test_register_defaults_without_body() raises:
    """An empty body yields the default client_name and no redirect_uris."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var resp = client.post(
        "/oauth/register", body=_str_to_bytes(""), headers=headers^
    )
    assert_true(resp.status == 201, "empty body still registers")

    var parsed = body_json(resp)
    assert_true(
        parsed["client_id"].string_value().startswith("client-"),
        "client_id is issued for an empty registration",
    )
    assert_true(
        parsed["redirect_uris"].array_count() == 0,
        "missing redirect_uris serializes as an empty array",
    )

    # the default client_name is stored verbatim (auto-str pin)
    var stored = String(
        _oauth_store()["clients"][parsed["client_id"].string_value()]["client_name"]
    )
    assert_true(stored == "nova-client", "default client_name stored: " + stored)


def test_authorize_error_bodies_and_redirect() raises:
    """Unknown client and unregistered redirect_uri answer named errors,
    and the redirect flow carries code= in Location (auto-str pins)."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var unknown = client.get(
        "/oauth/authorize?client_id=client-none"
        + "&redirect_uri=" + OOB
        + "&code_challenge=whatever"
    )
    assert_true(unknown.status == 400, "unknown client is 400")
    assert_true(
        body_text(unknown).find('\"error\":\"invalid_client\"') >= 0,
        "unknown client error body: " + body_text(unknown),
    )
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["https://app.example/cb"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()
    var baduri = client.get(
        "/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB
        + "&code_challenge=whatever"
    )
    assert_true(baduri.status == 400, "unregistered redirect is 400")
    assert_true(
        body_text(baduri).find('\"error\":\"invalid_request\"') >= 0,
        "unregistered redirect error body: " + body_text(baduri),
    )
    assert_true(
        body_text(baduri).startswith('{\"error\":\"invalid_request\"'),
        "error body starts verbatim: " + body_text(baduri),
    )
    var pair = pkce_pair()
    var redir = client.get(
        "/oauth/authorize?client_id=" + cid
        + "&redirect_uri=https://app.example/cb"
        + "&code_challenge=" + String(pair["challenge"])
        + "&code_challenge_method=S256"
        + "&state=st-9"
    )
    assert_true(redir.status == 302, "redirect flow answers 302")
    var loc = redir.headers.get("Location")
    assert_true(loc.find("code=") >= 0, "Location carries code=: " + loc)
    assert_true(loc.find("state=st-9") >= 0, "Location carries state: " + loc)


def test_exchange_code_patches_urlopen() raises:
    """Oauth_exchange_code builds the PKCE token request and reads
    access_token — with urlopen monkeypatched so no network is
    touched. The fake captures the form body so the code and
    verifier travel (auto-str pins)."""
    _init_store()
    _ = Python.evaluate(
        "exec('import urllib.request\\nimport json\\n_fail_mode = False\\nclass R:\\n    def read(self): return json.dumps({\"access_token\": \"tok-123\", \"token_type\": \"bearer\"}).encode() if not globals().get(\"_fail_mode\") else json.dumps({\"error\": \"server_error\"}).encode()\\ndef _f(req, timeout=None):\\n    globals()[\"_cb\"] = req.data.decode(\"utf-8\")\\n    return R()\\nurllib.request.urlopen = _f')"
    )
    var tok = oauth_exchange_code(
        "https://authz.example/", "client-1", "code-xyz",
        "verifier-abc", "https://app.example/cb",
    )
    assert_true(tok == "tok-123", "exchange returns access_token: " + tok)
    var body = String(Python.evaluate("_cb"))
    assert_true(body.find("code=code-xyz") >= 0, "code travels: " + body)
    assert_true(body.find("code_verifier=verifier-abc") >= 0,
        "verifier travels: " + body)
    assert_true(body.find("grant_type=authorization_code") >= 0,
        "grant type form field: " + body)

    # empty access_token raises with the exchange-failed prefix
    _ = Python.evaluate(
        "exec('_fail_mode = True')"
    )
    var raised = False
    var msg = ""
    try:
        _ = oauth_exchange_code(
            "https://authz.example/", "client-1", "code-xyz",
            "verifier-abc", "https://app.example/cb",
        )
    except e:
        raised = True
        msg = String(e)
    assert_true(raised, "empty access_token raises")
    assert_true(
        msg.find("OAuth token exchange failed") >= 0, 
        "raise names the exchange failure: " + msg
    )


def test_plain_pkce_flow() raises:
    """The plain challenge method travels authorize -> token verbatim."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=PLAIN-VERIFIER"
            + "&code_challenge_method=plain"
        )
    )["code"].string_value()
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=PLAIN-VERIFIER"
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(tok.status == 200, "plain PKCE exchange is 200: " + body_text(tok))


def test_code_ttl_expiry_rejects_exchange() raises:
    """A zero code_ttl makes the code expire before the exchange."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    _ = _oauth_store().__setitem__(PythonObject("code_ttl"), value=PythonObject(0))
    _ = Python.evaluate("exec('import time; time.sleep(0.05)')")
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
        )
    )["code"].string_value()
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(tok.status == 400, "expired code is 400: " + String(tok.status))
    _ = _oauth_store().__setitem__(PythonObject("code_ttl"), value=PythonObject(600))


def test_token_ttl_reaches_expires_in() raises:
    """A custom token_ttl surfaces as expires_in on the answer."""
    _init_store()
    _ = _oauth_store().__setitem__(PythonObject("token_ttl"), value=PythonObject(90))
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
        )
    )["code"].string_value()
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(
        body_json(tok)["expires_in"].int_value() == 90,
        "token_ttl surfaces as expires_in: " + body_text(tok),
    )
    _ = _oauth_store().__setitem__(PythonObject("token_ttl"), value=PythonObject(3600))


def test_unsupported_grant_type_body() raises:
    """A non-authorization-code grant answers its named error verbatim."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var resp = client.post(
        "/oauth/token",
        body=_str_to_bytes("grant_type=password&code=x"),
        headers=form_headers^,
    )
    assert_true(resp.status == 400, "password grant is 400")
    assert_true(
        body_text(resp).startswith('{\"error\":\"unsupported_grant_type\"}'),
        "grant error body starts verbatim: " + body_text(resp),
    )


def test_authorizer_empty_string_denies() raises:
    """An authorizer that returns an empty string denies access."""
    _init_store()
    mcp_set_oauth_authorizer(Python.evaluate("lambda a, b, c, d: ''"))
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var resp = client.get(
        "/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB
        + "&code_challenge=whatever",
    )
    assert_true(resp.status == 403, "empty subject is 403, got " + String(resp.status))
    assert_true(
        body_text(resp).startswith('{\"error\":\"access_denied\"}'),
        "denied body starts verbatim: " + body_text(resp),
    )


def test_authorizer_exception_is_access_denied() raises:
    """An authorizer that throws answers 403 with a named error."""
    _init_store()
    mcp_set_oauth_authorizer(Python.evaluate("lambda a, b, c, d: 1 / 0"))
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var resp = client.get(
        "/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB
        + "&code_challenge=whatever"
    )
    assert_true(resp.status == 403, "authorizer failure is 403, got " + String(resp.status) + ": " + body_text(resp))
    assert_true(
        body_text(resp).find('\"error\":\"access_denied\"') >= 0,
        "authorizer failure error body: " + body_text(resp),
    )
    assert_true(
        body_text(resp).startswith('{\"error\":\"access_denied\"}'),
        "403 body starts verbatim: " + body_text(resp),
    )


def test_authorization_header_reaches_authorizer() raises:
    """The Authorization header is what the authorizer receives."""
    _init_store()
    mcp_set_oauth_authorizer(Python.evaluate("lambda a, b, c, d: a"))
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"]}'
            ),
            headers=headers^,
        )
    )["client_id"].string_value()
    var auth_headers = HeaderMap()
    auth_headers.set("Authorization", "Bearer alpha-9")
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB
            + "&code_challenge=PLAIN-VERIFIER&code_challenge_method=plain",
            headers=auth_headers^,
        )
    )["code"].string_value()
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=PLAIN-VERIFIER"
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    var t = body_json(tok)
    assert_true(
        mcp_oauth_subject("Bearer " + t["access_token"].string_value())
        == "Bearer alpha-9",
        "Authorization header bound as subject",
    )


def test_authorize_oob_returns_code_and_state() raises:
    """OOB authorize answers JSON {"code", "state"} for the PKCE flow."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()

    var pair = pkce_pair()
    var auth = client.get(
        "/oauth/authorize?client_id=" + cid
        + "&redirect_uri=" + OOB
        + "&code_challenge=" + String(pair["challenge"])
        + "&code_challenge_method=S256&state=xyz"
    )
    assert_true(auth.status == 200, "OOB authorize answers 200")
    var d = body_json(auth)
    assert_true(
        d["code"].string_value().startswith("code-"),
        "authorization code has the code- prefix",
    )
    assert_true(d["state"].string_value() == "xyz", "state is echoed back")


def test_named_registration_stores_client_name() raises:
    """A registration body's client_name lands in the client entry."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var parsed = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes(
                '{"redirect_uris":["' + OOB + '"],"client_name":"my-app"}'
            ),
            headers=headers^,
        )
    )
    var stored = String(
        _oauth_store()["clients"][parsed["client_id"].string_value()]["client_name"]
    )
    assert_true(stored == "my-app", "asked client_name stored: " + stored)


def test_full_pkce_exchange_issues_token() raises:
    """Register -> S256 authorize -> token exchange yields a usable bearer."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
            + "&code_challenge_method=S256"
        )
    )["code"].string_value()

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var tok = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(tok.status == 200, "token exchange answers 200")

    var t = body_json(tok)
    assert_true(
        t["access_token"].string_value().startswith("mcp-token-"),
        "access_token has the mcp-token- prefix",
    )
    assert_true(mcp_oauth_subject("Bearer " + t["access_token"].string_value()) == "test-user", "issued token binds subject")
    assert_true(t["token_type"].string_value() == "Bearer", "token_type is Bearer")
    assert_true(t["expires_in"].int_value() == 3600, "expires_in defaults to 3600")
    assert_true(
        mcp_oauth_check_auth("Bearer " + t["access_token"].string_value()),
        "issued token passes the bearer gate",
    )


def test_token_rejects_bad_verifier() raises:
    """A wrong code_verifier fails PKCE and issues no access_token."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pkce_pair()["challenge"])
            + "&code_challenge_method=S256"
        )
    )["code"].string_value()

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=not-the-verifier"
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var resp = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(resp.status == 400, "wrong verifier → 400")
    var raw = body_text(resp)
    assert_true(
        raw.find("PKCE verification failed") != -1,
        "error payload names PKCE verification failed",
    )
    assert_true(raw.find("access_token") == -1, "no access_token on failure")


def test_code_is_single_use() raises:
    """A code may be exchanged once; the replay is an invalid_grant."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
            + "&code_challenge_method=S256"
        )
    )["code"].string_value()

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var first = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
    )
    assert_true(first.status == 200, "first exchange succeeds")
    var second_headers = HeaderMap()
    second_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var second = client.post(
        "/oauth/token", body=_str_to_bytes(form), headers=second_headers^
    )
    assert_true(second.status == 400, "replayed code → 400")
    assert_true(
        body_text(second).find("code not found") != -1,
        "replayed code reports 'code not found'",
    )


def test_authorize_rejects_unregistered_redirect() raises:
    """A redirect_uri outside the registered list is rejected, no code."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()

    var resp = client.get(
        "/oauth/authorize?client_id=" + cid
        + "&redirect_uri=https://example.com/not-registered"
        + "&code_challenge=" + String(pkce_pair()["challenge"])
        + "&code_challenge_method=S256"
    )
    assert_true(resp.status == 400, "unregistered redirect_uri → 400")
    var raw = body_text(resp)
    assert_true(
        raw.find("redirect_uri not registered") != -1,
        "error payload names redirect_uri not registered",
    )
    assert_true(raw.find("code-") == -1, "no authorization code leaks")


def test_authorize_needs_registered_client() raises:
    """An unknown client_id is invalid_client, not a free authorization."""
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var resp = client.get(
        "/oauth/authorize?client_id=client-does-not-exist"
        + "&redirect_uri=" + OOB
        + "&code_challenge=" + String(pkce_pair()["challenge"])
        + "&code_challenge_method=S256"
    )
    assert_true(resp.status == 400, "unknown client_id → 400")
    assert_true(
        body_text(resp).find("invalid_client") != -1,
        "unknown client_id reports invalid_client",
    )


def test_bearer_gate_header_shapes() raises:
    """Only ``Bearer <token>`` with a live token gets past the gate.

    ``mcp_oauth_check_auth`` runs on every JSON-RPC request when OAuth is
    enabled, and its header split is Mojo now rather than
    ``str.split(' ', 1)``.  Pinned here: wrong scheme, absent space, empty
    token, an unknown token wearing the right shape, the case of the
    scheme, and — last, because it needs a store write — the expiry
    comparison, which has to fail a token whose shape is perfect.
    """
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var json_headers = HeaderMap()
    json_headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=json_headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
            + "&code_challenge_method=S256"
        )
    )["code"].string_value()

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var token = body_json(
        client.post(
            "/oauth/token", body=_str_to_bytes(form), headers=form_headers^
        )
    )["access_token"].string_value()

    assert_true(mcp_oauth_check_auth("Bearer " + token), "valid bearer passes")
    assert_true(
        mcp_oauth_check_auth("bearer " + token), "the scheme is case-insensitive"
    )
    assert_true(
        not mcp_oauth_check_auth("Bearer  " + token),
        "a second space belongs to the token, so it is unknown",
    )
    assert_true(
        not mcp_oauth_check_auth("Basic " + token), "wrong scheme is rejected"
    )
    assert_true(
        not mcp_oauth_check_auth("Bearer" + token), "a missing space is rejected"
    )
    assert_true(not mcp_oauth_check_auth("Bearer "), "an empty token is rejected")
    assert_true(
        not mcp_oauth_check_auth("Bearer " + token + "x"),
        "an unknown token is rejected",
    )
    assert_true(not mcp_oauth_check_auth(""), "no header is rejected")

    var oauth = _oauth_store()
    var tokens = oauth["tokens"]
    var entry = tokens[PythonObject(token)]
    entry["expires_at"] = PythonObject(0.0)
    assert_true(
        not mcp_oauth_check_auth("Bearer " + token),
        "an expired token is rejected",
    )
    _ = tokens.pop(PythonObject(token), PythonObject(None))


def test_authorize_requires_identity_provider() raises:
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(client.post("/oauth/register", body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'), headers=headers^))["client_id"].string_value()
    var oauth = _oauth_store()
    _ = oauth["codes"].clear()
    _ = oauth.pop(PythonObject("authorize"), PythonObject(None))
    var resp = client.get("/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB + "&code_challenge=" + String(pkce_pair()["challenge"]))
    assert_true(resp.status == 403, "PKCE alone must not authorize an identity")
    assert_true(
        body_text(resp).startswith('{\"error\":\"access_denied\"'),
        "403 body starts verbatim: " + body_text(resp),
    )
    assert_true(Int(py=oauth["codes"].__len__()) == 0, "unauthenticated authorize must not issue a code")


def test_identity_enforcement_opt_out() raises:
    """Flipping enforcement off restores the pre-identity flow — and only then.

    The escape hatch is what makes the fail-closed default shippable, so it
    needs its own test: with enforcement off an app that has no resource-owner
    login can still complete PKCE, and the token it gets proves no identity
    (:func:`mcp_oauth_subject` stays empty).  Enforcement is restored at the
    end, or every later test in this file would run unsecured.
    """
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)
    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(client.post("/oauth/register", body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'), headers=headers^))["client_id"].string_value()
    var oauth = _oauth_store()
    _ = oauth.pop(PythonObject("authorize"), PythonObject(None))

    mcp_set_oauth_require_identity(False)
    assert_true(not mcp_oauth_require_identity(), "opt-out is observable")
    var pair = pkce_pair()
    var resp = client.get(
        "/oauth/authorize?client_id=" + cid + "&redirect_uri=" + OOB
        + "&code_challenge=" + String(pair["challenge"])
    )
    assert_true(resp.status == 200, "opt-out authorize still issues a code")
    var code = String(body_json(resp)["code"].string_value())
    var form = (
        "grant_type=authorization_code&code=" + code
        + "&client_id=" + cid
        + "&code_verifier=" + String(pair["verifier"])
        + "&redirect_uri=" + OOB
    )
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var tok = body_json(client.post("/oauth/token", body=_str_to_bytes(form), headers=form_headers^))
    var access = String(tok["access_token"].string_value())
    assert_true(mcp_oauth_check_auth("Bearer " + access), "opt-out token is accepted")
    assert_true(mcp_oauth_subject("Bearer " + access) == "", "opt-out token proves no subject")

    mcp_set_oauth_require_identity(True)
    assert_true(mcp_oauth_require_identity(), "enforcement restored")
    assert_true(
        not mcp_oauth_check_auth("Bearer " + access),
        "a subjectless token is refused once enforcement is back on",
    )
    _init_store()


def test_token_carries_the_consent() raises:
    """What the code was bound to at issue time has to survive redemption.

    Two bindings are made when the code is minted: the scope the
    authorizer was asked to approve (and did not deny) and the
    redirect_uri the code was minted for. Both used to be dropped on the
    way to the token — the scope was never recorded at all, so a token
    issued for one consent was indistinguishable from one issued for
    another, and the redirect_uri comparison was skipped whenever the
    caller left the parameter out, which is exactly the case RFC 6749
    §4.1.3 says must be checked (the authorization request always carries
    one).
    """
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var json_headers = HeaderMap()
    json_headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=json_headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = String(
        body_json(
            client.get(
                "/oauth/authorize?client_id=" + cid
                + "&redirect_uri=" + OOB
                + "&code_challenge=" + String(pair["challenge"])
                + "&code_challenge_method=S256"
                + "&scope=mcp:read"
            )
        )["code"].string_value()
    )

    # The redirect-mismatch probe burns its own code: a failed exchange
    # consumes the code now (first-attempt semantics), so sharing one
    # code across both steps would break the second.
    var code_r = String(
        body_json(
            client.get(
                "/oauth/authorize?client_id=" + cid
                + "&redirect_uri=" + OOB
                + "&code_challenge=" + String(pair["challenge"])
                + "&code_challenge_method=S256"
                + "&scope=mcp:read"
            )
        )["code"].string_value()
    )

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var without_uri = (
        "grant_type=authorization_code&code=" + code_r
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
    )
    var refused = client.post(
        "/oauth/token", body=_str_to_bytes(without_uri), headers=form_headers^
    )
    assert_true(
        refused.status == 400,
        "a redemption that does not prove the redirect_uri is refused",
    )
    assert_true(
        body_text(refused).find("redirect") != -1,
        "the error names the redirect mismatch",
    )

    var with_uri = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var granted_headers = HeaderMap()
    granted_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var granted = client.post(
        "/oauth/token", body=_str_to_bytes(with_uri), headers=granted_headers^
    )
    assert_true(granted.status == 200, "the full redemption succeeds: " + body_text(granted))
    var issued = body_json(granted)
    var scope: String
    try:
        scope = issued["scope"].string_value()
    except:
        scope = ""
    assert_true(scope == "mcp:read", "the token response carries the scope")
    var access = String(issued["access_token"].string_value())
    assert_true(
        mcp_oauth_scope("Bearer " + access) == "mcp:read",
        "and so does the token itself, not just the response",
    )
    assert_true(
        mcp_oauth_check_auth("Bearer " + access), "the token is still usable"
    )


def _sse_status(sid: String, auth: String) raises -> Int:
    """Status of one ``GET /mcp`` stream request (the SSE entry point)."""
    var h = HeaderMap()
    h.set("MCP-Session-Id", sid)
    if auth != "":
        h.set("Authorization", auth)
    var raw = Request(
        method=String("GET"),
        url="/mcp",
        body=List[UInt8](),
        version=String("HTTP/1.1"),
        peer=SocketAddr(IpAddr("127.0.0.1", False), UInt16(0)),
        expose_errors=True,
    )
    raw.headers = h^
    var req = NovaRequest(raw, Dict[String, String]())
    return mcp_handler_get(req).status


def test_sse_gate_is_the_post_gate() raises:
    """One endpoint, one identity rule.

    POST consults :func:`mcp_oauth_check_auth`; the GET stream asked
    ``mcp_oauth_subject(...) != ""`` instead. The two agree while
    enforcement is on and disagree the moment it is off: with the opt-out
    a live token that proves no subject is admitted on POST and refused
    on GET, so the escape hatch hands out a token that can never open
    the stream it was issued to authorize.
    """
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var json_headers = HeaderMap()
    json_headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=json_headers^,
        )
    )["client_id"].string_value()
    var oauth = _oauth_store()
    _ = oauth.pop(PythonObject("authorize"), PythonObject(None))
    mcp_set_oauth_require_identity(False)

    var pair = pkce_pair()
    var code = String(
        body_json(
            client.get(
                "/oauth/authorize?client_id=" + cid
                + "&redirect_uri=" + OOB
                + "&code_challenge=" + String(pair["challenge"])
            )
        )["code"].string_value()
    )
    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var access = String(
        body_json(
            client.post(
                "/oauth/token",
                body=_str_to_bytes(
                    "grant_type=authorization_code&code=" + code
                    + "&code_verifier=" + String(pair["verifier"])
                    + "&client_id=" + cid
                    + "&redirect_uri=" + OOB
                ),
                headers=form_headers^,
            )
        )["access_token"].string_value()
    )
    assert_true(
        mcp_oauth_check_auth("Bearer " + access),
        "the POST gate admits the opt-out token (control)",
    )
    assert_true(
        mcp_oauth_subject("Bearer " + access) == "",
        "and it proves no subject (control)",
    )

    mcp_set_oauth_required(True)
    var sid = _mcp_issue_session("")
    assert_true(
        _sse_status(sid, "Bearer " + access) == 200,
        "the GET stream admits exactly what the POST gate admits",
    )
    assert_true(
        _sse_status(sid, "") == 401,
        "and still refuses a caller with no token at all",
    )

    mcp_set_oauth_require_identity(True)
    mcp_set_oauth_required(False)
    _ = _mcp_sessions().clear()
    _init_store()


def test_failed_exchange_consumes_code() raises:
    """RFC 6749 §4.1.2: a code dies on its FIRST exchange attempt.

    A failed attempt (wrong verifier) used to leave the code redeemable,
    so the same code could be probed with guessed verifiers until the
    600 s TTL — a PKCE brute-force window. The code is now consumed at
    the top of the exchange, success or failure.
    """
    _init_store()
    var app = Nova()
    mount_oauth(app)
    var client = TestClient.from_app(app)

    var headers = HeaderMap()
    headers.set("Content-Type", "application/json")
    var cid = body_json(
        client.post(
            "/oauth/register",
            body=_str_to_bytes('{"redirect_uris":["' + OOB + '"]}'),
            headers=headers^,
        )
    )["client_id"].string_value()
    var pair = pkce_pair()
    var code = body_json(
        client.get(
            "/oauth/authorize?client_id=" + cid
            + "&redirect_uri=" + OOB
            + "&code_challenge=" + String(pair["challenge"])
            + "&code_challenge_method=S256"
        )
    )["code"].string_value()

    var form_headers = HeaderMap()
    form_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var wrong = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=wrong-verifier-entirely"
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var first = client.post(
        "/oauth/token", body=_str_to_bytes(wrong), headers=form_headers^
    )
    assert_true(first.status == 400, "wrong verifier → 400")
    var right = (
        "grant_type=authorization_code&code=" + code
        + "&code_verifier=" + String(pair["verifier"])
        + "&client_id=" + cid
        + "&redirect_uri=" + OOB
    )
    var second_headers = HeaderMap()
    second_headers.set("Content-Type", "application/x-www-form-urlencoded")
    var second = client.post(
        "/oauth/token", body=_str_to_bytes(right), headers=second_headers^
    )
    assert_true(
        second.status == 400,
        "code survived its failed first exchange: " + String(second.status),
    )
    assert_true(
        body_text(second).find("code not found") != -1,
        "consumed code reports 'code not found': " + body_text(second),
    )


def test_expired_token_is_evicted() raises:
    """An expired token is dropped from the store, not just refused.

    ``_oauth_token_entry`` used to return None for expired tokens but
    leave them in ``tokens`` forever — the dict grew without bound on a
    long-lived server.
    """
    _init_store()
    var now = Python.evaluate("lambda: __import__('time').time()")()
    var tokens = _oauth_store()["tokens"]
    var stale = Python.dict()
    _ = stale.__setitem__("subject", value=PythonObject("s"))
    _ = stale.__setitem__("expires_at", value=now - PythonObject(1.0))
    _ = tokens.__setitem__(PythonObject("t-stale"), value=stale)
    var fresh = Python.dict()
    _ = fresh.__setitem__("subject", value=PythonObject("s"))
    _ = fresh.__setitem__("expires_at", value=now + PythonObject(3600.0))
    _ = tokens.__setitem__(PythonObject("t-fresh"), value=fresh)

    assert_true(
        not mcp_oauth_check_auth("Bearer t-stale"),
        "expired token must be refused",
    )
    assert_true(
        _py_none(tokens.get(PythonObject("t-stale"))),
        "expired token was not evicted from the store",
    )
    assert_true(
        mcp_oauth_check_auth("Bearer t-fresh"),
        "live token still admits",
    )
    assert_true(
        not _py_none(tokens.get(PythonObject("t-fresh"))),
        "live token was evicted by mistake",
    )


def _py_none(v: PythonObject) raises -> Bool:
    return Bool(py=Python.evaluate("lambda v: v is None")(v))


def test_pkce_matches_rfc7636_vector() raises:
    """The S256 challenge must match the RFC 7636 Appendix B vector.

    Every PKCE test so far was a *self-consistent roundtrip*: the
    challenge sent to /authorize and the challenge recomputed from the
    verifier at /token were both produced by the same ``_b64url``, so
    any bug in it — a swapped alphabet tail, a dropped tail group, a
    lost remainder branch — computes the same wrong value on both sides
    and the exchange still succeeds.  The RFC vector is the external
    oracle that breaks the symmetry.

    Also pinned: the verifier's shape (43 chars, RFC 7636 unreserved
    alphabet, fresh per call) and the base64url remainder branches,
    which the fixed 32-byte inputs never exercise for rem==1.
    """
    # 1. The RFC vector, verbatim.
    var v = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    assert_true(
        pkce_challenge(v) == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
        "the S256 challenge must match RFC 7636 Appendix B",
    )

    # 2. Remainder branches, pinned against RFC 4648 values.
    var one = _b64url(_one_byte())
    assert_true(one == "-w", "a 1-byte tail encodes 2 chars: '" + one + "'")
    var two = _b64url(_two_bytes())
    assert_true(two == "-yg", "a 2-byte tail encodes 3 chars: '" + two + "'")
    var three = _b64url(_str_to_bytes("abc"))
    assert_true(three == "YWJj", "a 3-byte group encodes 4 chars")

    # 3. The verifier's shape: 43 chars, unreserved alphabet, fresh.
    var a = pkce_verifier()
    var b = pkce_verifier()
    assert_true(a.byte_length() == 43, "the verifier must be 43 chars")
    assert_true(a != b, "verifiers must be fresh per call")
    var unreserved = True
    for i in range(a.byte_length()):
        var ch = ord(a[byte=i])
        var ok = (
            (ch >= 65 and ch <= 90)
            or (ch >= 97 and ch <= 122)
            or (ch >= 48 and ch <= 57)
            or ch == 45
            or ch == 46
            or ch == 95
            or ch == 126
        )
        if not ok:
            unreserved = False
    assert_true(unreserved, "verifier chars must be RFC 7636 unreserved")


def _one_byte() raises -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0xFB)
    return out^


def _two_bytes() raises -> List[UInt8]:
    var out = List[UInt8]()
    out.append(0xFB)
    out.append(0x28)
    return out^


def main() raises:
    """Run all MCP OAuth tests."""
    test_pkce_matches_rfc7636_vector()
    test_token_carries_the_consent()
    test_sse_gate_is_the_post_gate()
    test_authorize_requires_identity_provider()
    test_identity_enforcement_opt_out()
    test_dynamic_client_registration_shape()
    test_register_defaults_without_body()
    test_exchange_code_patches_urlopen()
    test_named_registration_stores_client_name()
    test_authorize_error_bodies_and_redirect()
    test_plain_pkce_flow()
    test_code_ttl_expiry_rejects_exchange()
    test_token_ttl_reaches_expires_in()
    test_unsupported_grant_type_body()
    test_authorizer_empty_string_denies()
    test_authorizer_exception_is_access_denied()
    test_authorization_header_reaches_authorizer()
    test_authorize_oob_returns_code_and_state()
    test_full_pkce_exchange_issues_token()
    test_token_rejects_bad_verifier()
    test_code_is_single_use()
    test_failed_exchange_consumes_code()
    test_expired_token_is_evicted()
    test_authorize_rejects_unregistered_redirect()
    test_authorize_needs_registered_client()
    test_bearer_gate_header_shapes()
    print("All MCP OAuth tests passed")
