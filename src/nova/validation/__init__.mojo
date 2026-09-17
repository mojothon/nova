"""
Nova request‑body validation — FastAPI‑style field validation for Mojo.

Exports ``FieldConfig`` (aliased as ``Field``), ``Schema``,
``ValidationResult``, and ``ValidationError``.

Usage::

    from nova.validation import Schema, Field

    var s = Schema()
    var name_f = Field.required()
    name_f.min_length(1)
    s.field("name", name_f)

    var role_f = Field.optional("user")
    var roles = List[String]()
    roles.append("admin")
    roles.append("user")
    roles.append("viewer")
    role_f.enum_values(roles^)
    s.field("role", role_f)

    def handler(req: NovaRequest) raises -> Response:
        var result = s.validate(req.json())
        if not result.is_ok():
            return result.error_response()        # 422 JSON
        var data = result.unwrap()
        # data["name"], data["role"] guaranteed present
"""

from nova.validation.field import FieldConfig
from nova.validation.schema import (
    Schema,
    ValidationResult,
    ValidationError,
)

# Convenience alias — callers write ``Field.required()`` instead of
# ``FieldConfig.required()``.
comptime Field = FieldConfig
