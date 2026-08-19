"""
User controller — CRUD handlers backed by the Nova ORM.

All database access goes through ``Engine`` (parameterised queries,
zero SQL injection risk).  JSON parsing and serialization use the
native Mojo ``json`` package — no Python ``json`` module cross‑calls.

V0.2: Now uses ``parse_body[UserCreate](req)`` — compile-time typed
struct deserialization with integrated field validation, replacing
the old ``Schema.validate()`` → ``Dict`` pattern.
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
from nova.security import hash_password
from nova.serialization.body import parse_body
from nova.di.container import di_get_engine
from app.models import User, UserCreate


# ── JSON helpers ────────────────────────────────────────────────────


def _json_opt(data: Value, key: String, default: String) raises -> String:
    """Get an optional string field from a JSON object."""
    try:
        var v = data[key]
        if v.is_string():
            return v.string_value()
        return v.raw_json()
    except:
        return default


def _json_error(msg: String, status: Int) raises -> Response:
    """Return a ``{"error": msg}`` JSON response with the given status."""
    var obj = loads("{}")
    obj.set("error", Value(msg))
    return json(json_dumps(obj) + "\n", status)


def _is_py_none(obj: PythonObject) raises -> Bool:
    """Check whether a PythonObject is Python ``None``."""
    var check = Python.evaluate("lambda o: o is None")
    var py_bool = check(obj)
    var py_int = Python.int(py_bool)
    return Int(py=py_int) == 1


def _str_to_int(s: String) raises -> Int:
    """Convert a Mojo String to Int via Python interop."""
    return Int(py=Python.int(PythonObject(s)))


# ── Handlers ────────────────────────────────────────────────────────


def create_user(req: NovaRequest) raises -> Response:
    """Create a user row and return it as JSON (HTTP 201).

    Reads ``name``, ``email``, ``password``, and ``role`` from the
    JSON request body.  ``email`` and ``password`` are optional
    (for backward compat with existing clients).  ``role`` defaults
    to ``"user"``.

    Invalid or missing fields return 422 with structured error
    details (powered by ``parse_body[UserCreate]``).
    """
    # ── Typed struct deserialization + validation (V0.2) ────────
    var result = parse_body[UserCreate](req)
    if result.is_err():
        return result.error_response()  # 422
    var input = result.unwrap()

    # Build model and persist through the ORM (shared engine).
    var user = User()
    user.name = input.name
    # email, password, role are Optional[String] — default when missing
    if input.email:
        user.email = input.email.value()
    else:
        user.email = ""
    if input.role:
        user.role = input.role.value()
    else:
        user.role = "user"
    if input.password:
        var pw_str = input.password.value()
        if pw_str != "":
            user.password_hash = hash_password(pw_str)
    # else: password_hash stays "" (legacy, password-less user)

    var engine = di_get_engine(req.di)
    var new_id = engine.save[User](user)

    # Build JSON response with native Mojo serializer.
    var resp = loads("{}")
    resp.set("message", Value("User created"))
    resp.set("id", Value(new_id))
    resp.set("name", Value(input.name))
    if input.email:
        resp.set("email", Value(input.email.value()))
    else:
        resp.set("email", Value(""))
    if input.role:
        resp.set("role", Value(input.role.value()))
    else:
        resp.set("role", Value("user"))
    return json(json_dumps(resp) + "\n", 201)


def batch_create_users(req: NovaRequest) raises -> Response:
    """Create multiple users from a JSON array via batch INSERT.

    Expects a JSON array of ``{name, email?, password?, role}`` objects.
    The entire handler body is wrapped in a try/except so unhandled
    exceptions (e.g. database deadlock, serialization failure) return
    500 instead of crashing the server.
    """
    try:
        var BATCH_MAX: Int = 100
        var data = loads(req.body_text())

        if not data.is_array():
            return _json_error("Request body must be a JSON array", 400)

        var entry_count = data.array_count()
        if entry_count > BATCH_MAX:
            return _json_error(
                "Batch size exceeds limit of " + String(BATCH_MAX), 400
            )

        if entry_count == 0:
            return _json_error(
                "Empty batch — provide at least one user", 400
            )

        var py_list = Python.list()
        for i in range(entry_count):
            var entry = data[i]
            var name = _json_opt(entry, "name", "Unknown")
            var email = _json_opt(entry, "email", "")
            var plain_pw = _json_opt(entry, "password", "")
            var role = _json_opt(entry, "role", "user")

            var pw_hash = ""
            if plain_pw != "":
                pw_hash = hash_password(plain_pw)

            var py_row = Python.list()
            _ = py_row.append(PythonObject(name))
            _ = py_row.append(PythonObject(email))
            _ = py_row.append(PythonObject(pw_hash))
            _ = py_row.append(PythonObject(role))
            _ = py_list.append(py_row)

        var engine = di_get_engine(req.di)
        _ = engine.driver.executemany(
            String(
                "INSERT INTO users (name, email, password_hash, role)"
                " VALUES (?, ?, ?, ?)"
            ),
            py_list,
        )

        var resp = loads("{}")
        resp.set("message", Value("Users created"))
        resp.set("count", Value(entry_count))
        return json(json_dumps(resp) + "\n", 201)
    except e:
        return _json_error("Internal server error", 500)


def get_users(req: NovaRequest) raises -> Response:
    """List users as a JSON array, with pagination.

    Query params:
    * ``limit``  — rows per page (default 100, max 1000)
    * ``offset`` — rows to skip (default 0)
    """
    var DEFAULT_LIMIT: Int = 100
    var MAX_LIMIT: Int = 1000

    var raw_limit = req.query("limit")
    var raw_offset = req.query("offset")

    var limit = DEFAULT_LIMIT
    if raw_limit != "":
        try:
            limit = _str_to_int(raw_limit)
        except e:
            return _json_error("Invalid limit — must be an integer", 400)

    if limit < 1 or limit > MAX_LIMIT:
        return _json_error(
            "limit must be between 1 and " + String(MAX_LIMIT), 400
        )

    var offset: Int = 0
    if raw_offset != "":
        try:
            offset = _str_to_int(raw_offset)
        except e:
            return _json_error("Invalid offset — must be an integer", 400)

    if offset < 0:
        return _json_error("offset must be >= 0", 400)

    var engine = di_get_engine(req.di)

    var params = Python.list()
    _ = params.append(limit)
    _ = params.append(offset)

    var table = Engine._quote_ident(User.table_name())
    var sql_py = PythonObject(
        "SELECT id, name, email, role FROM {} ORDER BY id LIMIT ? OFFSET ?"
    ).format(table)

    var rows = engine.driver.fetch_all(String(sql_py), params)

    var users_array = loads("[]")
    for i in range(len(rows)):
        var row = rows[i]
        var user_obj = loads("{}")
        user_obj.set("id", Value(Int(py=Python.int(row[0]))))
        user_obj.set("name", Value(String(row[1])))
        user_obj.set("email", Value(String(row[2])))
        user_obj.set("role", Value(String(row[3])))
        users_array.append(user_obj)

    var total = engine.count[User]()

    var result = loads("{}")
    result.set("users", users_array)
    result.set("total", Value(total))
    result.set("limit", Value(limit))
    result.set("offset", Value(offset))
    return json(json_dumps(result) + "\n")


def get_user_by_id(req: NovaRequest) raises -> Response:
    """Return a single user by ID (404 if not found)."""
    var uid: Int
    try:
        uid = _str_to_int(req.param("id"))
    except e:
        return _json_error("Invalid user ID — must be an integer", 400)

    var engine = di_get_engine(req.di)

    var params = Python.list()
    _ = params.append(uid)
    var table = Engine._quote_ident(User.table_name())
    var sql_py = PythonObject(
        "SELECT id, name, email, role FROM {} WHERE id = ?"
    ).format(table)

    var row = engine.driver.fetch_one(String(sql_py), params)

    if _is_py_none(row):
        return _json_error("User not found", 404)

    var py_user = loads("{}")
    py_user.set("id", Value(Int(py=Python.int(row[0]))))
    py_user.set("name", Value(String(row[1])))
    py_user.set("email", Value(String(row[2])))
    py_user.set("role", Value(String(row[3])))
    return json(json_dumps(py_user) + "\n")


def crash_test(req: NovaRequest) raises -> Response:
    """Intentional crash handler for error‑path testing."""
    raise Error("Database connection timeout!")
