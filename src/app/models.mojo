"""
Application models — struct definitions implementing ``NovaModel``
and FastAPI-style request-body input structs.

Each ORM struct maps to a database table.  Input structs carry their
own ``Schema`` validation rules via the ``Validatable`` trait, enabling
compile-time typed ``parse_body[T](req)`` in controllers.
"""

from std.python import Python, PythonObject
from std.collections import List, Optional
from nova.orm import NovaModel
from nova.serialization.body import Validatable
from nova.validation import Schema, Field


# =========================================================================
# ORM Models
# =========================================================================


struct User(NovaModel):
    """Application user persisted to the ``users`` table.

    Fields:
        id: Auto‑increment primary key.
        name: Display name.
        email: Unique login identifier (optional for legacy users).
        password_hash: bcrypt hash of the password (optional for
            legacy users created before auth was implemented).
        role: Role for access control (``admin``, ``user``,
            ``viewer``).
    """

    var id: Int
    var name: String
    var email: String
    var password_hash: String
    var role: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""
        self.password_hash = ""
        self.role = ""

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        """Return a Python list of field values in column order.

        Columns: ``name``, ``email``, ``password_hash``, ``role``
        (``id`` is auto‑generated).
        """
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        _ = v.append(self.password_hash)
        _ = v.append(self.role)
        return v


    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        _ = v.append("password_hash")
        _ = v.append("role")
        return v

# =========================================================================
# Request-Body Input Structs (FastAPI-style — carry their own Schema)
# =========================================================================


struct UserRegister(Defaultable, Movable, Validatable, Deinitable):
    """JSON body for ``POST /api/v1/auth/register``.

    Fields are validated by ``schema()`` before compile-time
    deserialization — no hand-written ``Schema.validate()`` calls
    needed in the controller.

    ``role`` is ``Optional[String]`` because the schema marks it
    as optional; controllers default to ``"user"`` when absent.
    """

    var name: String
    var email: String
    var password: String
    var role: Optional[String]

    def __init__(out self):
        self.name = ""
        self.email = ""
        self.password = ""
        self.role = None

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("name", f)
        f = Field.required()
        f.min_length(1)
        s.field("email", f)
        f = Field.required()
        f.min_length(6)
        s.field("password", f)
        f = Field.optional("user")
        var role_enum = List[String]()
        role_enum.append("admin")
        role_enum.append("user")
        role_enum.append("viewer")
        f.enum_values(role_enum^)
        s.field("role", f)
        return s^


struct UserLogin(Defaultable, Movable, Validatable, Deinitable):
    """JSON body for ``POST /api/v1/auth/login``."""

    var email: String
    var password: String

    def __init__(out self):
        self.email = ""
        self.password = ""

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("email", f)
        f = Field.required()
        f.min_length(1)
        s.field("password", f)
        return s^


struct UserCreate(Defaultable, Movable, Validatable, Deinitable):
    """JSON body for ``POST /users`` (legacy + REST endpoint).

    ``email``, ``password``, and ``role`` are optional for backward
    compatibility with existing clients that only send ``name``.
    """

    var name: String
    var email: Optional[String]
    var password: Optional[String]
    var role: Optional[String]

    def __init__(out self):
        self.name = ""
        self.email = None
        self.password = None
        self.role = None

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("name", f)
        f = Field.optional("")
        s.field("email", f)
        f = Field.optional("")
        s.field("password", f)
        f = Field.optional("user")
        var role_enum = List[String]()
        role_enum.append("admin")
        role_enum.append("user")
        role_enum.append("viewer")
        f.enum_values(role_enum^)
        s.field("role", f)
        return s^
