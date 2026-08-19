"""
Auth controller — register, login, and current‑user endpoints.

All endpoints return JSON.  Passwords are hashed with bcrypt
(cost 12) before storage; JWT tokens use HS256 via flare's
built-in HMAC.

The JWT secret is read from the ``JWT_SECRET`` environment
variable, defaulting to ``"nova-dev-secret"`` (dev only!).

V0.2: Now uses ``parse_body[T](req)`` — compile-time typed struct
deserialization with integrated field validation, replacing the
old ``Schema.validate()`` → ``Dict`` pattern.
"""

from std.python import Python, PythonObject
from std.collections import List
from flare.http import Response
from nova.core.request import NovaRequest
from nova.http.responses import json
from json.value import Value
from json.parser import loads
from json.serialize import dumps as json_dumps
from nova.orm import Engine
from nova.security import jwt_create, jwt_verify, hash_password, verify_password
from nova.serialization.body import parse_body
from nova.di.container import di_get_engine
from app.models import User, UserRegister, UserLogin


# ── JWT config ──────────────────────────────────────────────────────


def _jwt_secret() raises -> String:
    """Read ``JWT_SECRET`` from env, with a dev‑only fallback."""
    try:
        var os_mod = Python.import_module("os")
        var env = os_mod.environ
        if Python.evaluate("lambda d: 'JWT_SECRET' in d")(env):
            return String(env["JWT_SECRET"])
        return "nova-dev-secret-change-in-production"
    except:
        return "nova-dev-secret-change-in-production"


def _token_expires_in() -> Int:
    """Return JWT expiry in seconds (default 24 h)."""
    return 86400  # 24 hours


# ── Diagnostic helper (unbuffered stderr) ──────────────────────────


def _stderr(msg: String) raises:
    """Write diagnostics to stderr with explicit flush."""
    var sys = Python.import_module("sys")
    _ = sys.stderr.write(msg)
    _ = sys.stderr.flush()


# ── JSON helpers ────────────────────────────────────────────────────


def _json_error(msg: String, status: Int) raises -> Response:
    """Return a ``{"error": msg}`` JSON response with the given status."""
    var obj = loads("{}")
    obj.set("error", Value(msg))
    return json(json_dumps(obj) + "\n", status)


def _str_to_int(s: String) raises -> Int:
    """Convert a Mojo String to Int via Python interop."""
    return Int(py=Python.int(PythonObject(s)))


# ── DB helpers ──────────────────────────────────────────────────────


def _find_user_by_email(mut engine: Engine, email: String) raises -> PythonObject:
    """Look up a user row by email. Returns Python ``None`` if not found."""
    var params = Python.list()
    _ = params.append(email)

    var table = Engine._quote_ident(User.table_name())
    var sql_py = PythonObject(
        "SELECT id, name, email, password_hash, role FROM {} WHERE email = ?"
    ).format(table)

    return engine.driver.fetch_one(String(sql_py), params)


def _find_user_by_id(mut engine: Engine, uid: Int) raises -> PythonObject:
    """Look up a user row by id. Returns Python ``None`` if not found."""
    var params = Python.list()
    _ = params.append(uid)

    var table = Engine._quote_ident(User.table_name())
    var sql_py = PythonObject(
        "SELECT id, name, email, password_hash, role FROM {} WHERE id = ?"
    ).format(table)

    return engine.driver.fetch_one(String(sql_py), params)


def _row_is_none(row: PythonObject) raises -> Bool:
    """Reliable Python None check — direct evaluate, no caching.

    Avoids ``sys._nova_is_none`` cache which can silently fail
    under Mojo 1.0b2 Python interop edge cases.
    """
    var check = Python.evaluate("lambda o: o is None")
    return Int(py=Python.int(check(row))) == 1


def _user_exists_by_email(mut engine: Engine, email: String) raises -> Bool:
    """Check whether a user with the given email exists.

    Delegates to ``_find_user_by_email`` + ``_row_is_none`` —
    both proven to work in the ``login_user`` path.  This avoids
    the ``String(PythonObject)`` conversion edge‑case that was
    silently swallowing exceptions in the previous COUNT(*)‑based
    implementation.
    """
    try:
        var row = _find_user_by_email(engine, email)
        var is_none = _row_is_none(row)
        if is_none:
            _stderr(
                "[NovaAuth] _user_exists_by_email: NOT found — email="
                + email + "\n"
            )
        else:
            _stderr(
                "[NovaAuth] _user_exists_by_email: FOUND — email="
                + email + "\n"
            )
        return not is_none
    except e:
        _stderr(
            "[NovaAuth] _user_exists_by_email EXCEPTION: "
            + String(e) + "\n"
        )
        return False


def _hash_format_label(hash_str: String) -> String:
    """Return a short label describing the hash format for diagnostics."""
    if hash_str.startswith("$nova-bcrypt$"):
        return "nova-bcrypt"
    if hash_str.startswith("$2a$") or hash_str.startswith("$2b$") or hash_str.startswith("$2y$"):
        return "legacy-bcrypt"
    if hash_str == "":
        return "empty"
    return "unknown"


# ── Handlers ────────────────────────────────────────────────────────


def register_user(req: NovaRequest) raises -> Response:
    """Register a new user account (HTTP 201).

    Expects a JSON body with:
    * ``name`` (required, min 1 char) — display name
    * ``email`` (required) — login identifier, must be unique
    * ``password`` (required, min 6 chars) — plaintext password
    * ``role`` (optional, default ``"user"``) — RBAC role

    Returns the created user's id, name, email, and role.
    Password hash is never returned.
    """
    # ── Typed struct deserialization + validation (V0.2) ────────
    var result = parse_body[UserRegister](req)
    if result.is_err():
        return result.error_response()  # 422
    var input = result.unwrap()

    # ── Outer safety net: catch any unhandled exception ──────
    try:
        # ── Check uniqueness ───────────────────────────────────
        var engine = di_get_engine(req.di)
        _stderr(
            "[NovaAuth] register_user: checking email="
            + input.email + "\n"
        )
        if _user_exists_by_email(engine, input.email):
            _stderr(
                "[NovaAuth] register_user: duplicate email="
                + input.email + "\n"
            )
            return _json_error("email already registered", 409)

        # ── Hash password ─────────────────────────────────────
        var hashed: String
        try:
            hashed = hash_password(input.password)
        except e:
            _stderr(
                "[NovaAuth] register_user: hash_password failed — "
                + String(e) + "\n"
            )
            return _json_error("Internal Server Error", 500)

        # ── Build ORM model ───────────────────────────────────
        var user = User()
        user.name = input.name
        user.email = input.email
        user.password_hash = hashed
        if input.role:
            user.role = input.role.value()
        else:
            user.role = "user"

        # ── Persist ───────────────────────────────────────────
        var new_id: Int
        try:
            var engine2 = di_get_engine(req.di)
            new_id = engine2.save[User](user)
        except e:
            var err_msg = String(e)
            if "UNIQUE constraint failed" in err_msg:
                _stderr(
                    "[NovaAuth] register_user: UNIQUE violation — "
                    + err_msg + "\n"
                )
                return _json_error("email already registered", 409)
            _stderr(
                "[NovaAuth] register_user: engine.save EXCEPTION: "
                + err_msg + "\n"
            )
            return _json_error("Internal Server Error", 500)

        # ── Build JSON response ───────────────────────────────
        var resp = loads("{}")
        resp.set("message", Value("User registered successfully"))
        resp.set("id", Value(new_id))
        resp.set("name", Value(input.name))
        resp.set("email", Value(input.email))
        if input.role:
            resp.set("role", Value(input.role.value()))
        else:
            resp.set("role", Value("user"))
        return json(json_dumps(resp) + "\n", 201)

    except e:
        _stderr(
            "[NovaAuth] register_user: UNHANDLED EXCEPTION: "
            + String(e) + "\n"
        )
        return _json_error("Internal Server Error", 500)


def login_user(req: NovaRequest) raises -> Response:
    """Authenticate a user and return a JWT token (HTTP 200).

    Expects a JSON body with:
    * ``email`` (required)
    * ``password`` (required)

    Returns a JWT token in the ``token`` field.  The client should
    include it in subsequent requests as:
    ``Authorization: Bearer <token>``.
    """
    # ── Typed struct deserialization + validation (V0.2) ────────
    var result = parse_body[UserLogin](req)
    if result.is_err():
        return result.error_response()  # 422
    var input = result.unwrap()

    try:
        var engine = di_get_engine(req.di)

        # ── Look up user ───────────────────────────────────────
        var row = _find_user_by_email(engine, input.email)
        if _row_is_none(row):
            _stderr(
                "[NovaAuth] login_user: user not found — email="
                + input.email + "\n"
            )
            return _json_error("Invalid email or password", 401)

        var user_id = String(row[0])
        _ = String(row[1])
        var user_email = String(row[2])
        var pw_hash = String(row[3])
        var user_role = String(row[4])

        # ── Verify password ────────────────────────────────────
        var verified: Bool
        try:
            verified = verify_password(input.password, pw_hash)
        except e:
            _stderr(
                "[NovaAuth] login_user: verify_password threw — "
                + String(e) + " | email=" + input.email + "\n"
            )
            return _json_error("Internal Server Error", 500)

        if not verified:
            _stderr(
                "[NovaAuth] login_user: password mismatch —"
                + " email=" + input.email
                + " hash_format=" + _hash_format_label(pw_hash)
                + " hash_len=" + String(pw_hash.byte_length()) + "\n"
            )
            return _json_error("Invalid email or password", 401)

        # ── Issue JWT ──────────────────────────────────────────
        var token: String
        try:
            var secret = _jwt_secret()
            token = jwt_create(
                secret, user_id, user_role, user_email, _token_expires_in()
            )
        except e:
            _stderr(
                "[NovaAuth] login_user: jwt_create failed — "
                + String(e) + "\n"
            )
            return _json_error("Internal Server Error", 500)

        var resp = loads("{}")
        resp.set("token", Value(token))
        resp.set("token_type", Value("Bearer"))
        resp.set("expires_in", Value(_token_expires_in()))
        return json(json_dumps(resp) + "\n", 200)

    except e:
        _stderr(
            "[NovaAuth] login_user: UNHANDLED EXCEPTION: "
            + String(e) + "\n"
        )
        return _json_error("Internal Server Error", 500)


def get_current_user(req: NovaRequest) raises -> Response:
    """Return the currently authenticated user's profile (HTTP 200).

    Requires a valid JWT Bearer token.  The ``auth_middleware``
    pre‑validates the token and injects ``user_id`` and ``role``
    into ``req.state`` — this handler just reads those values
    and fetches the full user row.
    """
    try:
        var user_id_str: String
        try:
            user_id_str = req.state["user_id"]
        except:
            return _json_error("Authentication required", 401)

        var uid = _str_to_int(user_id_str)
        var engine = di_get_engine(req.di)
        var row = _find_user_by_id(engine, uid)

        if _row_is_none(row):
            return _json_error("User not found", 404)

        var user_obj = loads("{}")
        user_obj.set("id", Value(Int(py=Python.int(row[0]))))
        user_obj.set("name", Value(String(row[1])))
        user_obj.set("email", Value(String(row[2])))
        user_obj.set("role", Value(String(row[4])))
        # password_hash is intentionally excluded
        return json(json_dumps(user_obj) + "\n", 200)

    except e:
        _stderr(
            "[NovaAuth] get_current_user: UNHANDLED EXCEPTION: "
            + String(e) + "\n"
        )
        return _json_error("Internal Server Error", 500)
