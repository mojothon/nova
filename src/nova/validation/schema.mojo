"""
Schema — collection of ``FieldConfig`` rules that validates a JSON ``Value``.

Produces a ``ValidationResult`` that is either *ok* (validated data as a
``Dict[String, String]``) or *error* (ready-to-send 422 ``Response``).

Usage::

    var s = Schema()
    var name_f = Field.required()
    name_f.min_length(1)
    s.field("name", name_f)

    var role_f = Field.optional("user")
    role_f.enum_values(List("admin", "user", "viewer"))
    s.field("role", role_f)

    var result = s.validate(req.json())
    if not result.is_ok():
        return result.error_response()
    var data = result.unwrap()
"""

from std.collections import Dict, List
from nova.http import Response
from nova.http.problem import problem
from json.value import Value
from json.parser import loads
from json.serialize import dumps as json_dumps
from nova.validation.field import FieldConfig


struct ValidationResult(Movable):
    """Result of validating a JSON body against a ``Schema``.

    Use ``is_ok()`` to check success.  On success call ``unwrap()``
    to get the ``Dict[String, String]`` of validated field values.
    On failure call ``error_response()`` to get a 422 ``Response``.
    """

    var _valid: Bool
    var _data: Dict[String, String]
    var _errors: List[ValidationError]

    def __init__(
        out self,
        _valid: Bool,
        var _data: Dict[String, String],
        var _errors: List[ValidationError],
    ):
        self._valid = _valid
        self._data = _data^
        self._errors = _errors^

    @staticmethod
    def ok(var data: Dict[String, String]) -> Self:
        """Construct a success result with validated field data."""
        var no_errors = List[ValidationError]()
        return Self(_valid=True, _data=data^, _errors=no_errors^)

    @staticmethod
    def fail(var errors: List[ValidationError]) -> Self:
        """Construct a failure result with validation error details."""
        var no_data = Dict[String, String]()
        return Self(_valid=False, _data=no_data^, _errors=errors^)

    def is_ok(self) -> Bool:
        """``True`` when validation passed without errors."""
        return self._valid

    def unwrap(self) -> Dict[String, String]:
        """Return a **copy** of the validated data dict.

        Only call after checking ``is_ok()`` — panics on failure
        are up to the caller.
        """
        return self._data.copy()

    def error_response(self) raises -> Response:
        """Build a 422 ``Response`` from validation errors.

        RFC 9457 like every other default error body (V2-01).  The
        per-field entries keep the shape they always had — ``loc`` /
        ``msg`` / ``type`` — but move to the ``errors`` extension member
        instead of *being* the body::

            {"type":"about:blank","title":"Unprocessable Content",
             "status":422,"detail":"...","errors":[
               {"loc":["body","name"],"msg":"...","type":"..."}]}

        With exactly one error its message also lands in ``detail``, so a
        client that renders a single line has one to render.
        """
        var detail = loads("[]")
        for i in range(len(self._errors)):
            var entry = loads("{}")
            var loc_arr = self._errors[i]._loc_json()
            entry.set("loc", loc_arr)
            entry.set("msg", Value(self._errors[i].msg.copy()))
            entry.set("type", Value(self._errors[i].err_type.copy()))
            detail.append(entry)
        var p = problem(422)
        p.add_extra("errors", json_dumps(detail))
        if len(self._errors) == 1:
            p.detail = self._errors[0].msg.copy()
        return p.to_response()


struct ValidationError(Movable, Copyable):
    """A single validation failure with location, message, and type."""
    var field_name: String
    var msg: String
    var err_type: String

    def __init__(
        out self, field_name: String, msg: String, err_type: String
    ):
        self.field_name = field_name
        self.msg = msg
        self.err_type = err_type

    def _loc_json(self) raises -> Value:
        """Build the ``["body", "<field>"]`` JSON array for the ``loc`` key."""
        var arr = loads("[]")
        arr.append(Value("body"))
        arr.append(Value(self.field_name))
        return arr^


struct Schema(Movable, Copyable):
    """Collection of ``FieldConfig`` rules for validating JSON bodies.

    Build a schema by calling ``field(name, config)`` for each
    expected JSON field, then call ``validate(json_value)`` to
    check an incoming request body.
    """

    var fields: List[FieldConfig]

    def __init__(out self):
        self.fields = List[FieldConfig]()

    def field(mut self, name: String, mut fc: FieldConfig):
        """Add a field rule to the schema.

        The field's ``name`` is set here (not by ``FieldConfig``
        itself) so the same ``FieldConfig`` can be reused across
        different schemas.
        """
        fc.name = name
        self.fields.append(fc.copy())

    # ── Validation ──────────────────────────────────────────────

    def validate(self, value: Value) raises -> ValidationResult:
        """Validate ``value`` against all registered field rules.

        ``value`` must be a JSON object.  Fields present in the JSON
        but absent from the schema are **ignored** (forward‑compat).

        Args:
            value: Parsed JSON body (from ``req.json()``).

        Returns:
            ``ValidationResult.ok(...)`` with validated field
            values, or ``ValidationResult.fail(...)`` with error
            details.
        """
        if not value.is_object():
            var errors = List[ValidationError]()
            errors.append(
                ValidationError(
                    "_body",
                    "Request body must be a JSON object",
                    "type_error",
                )
            )
            return ValidationResult.fail(errors^)

        var errors = List[ValidationError]()
        var data = Dict[String, String]()

        for idx in range(len(self.fields)):
            var fc = self.fields[idx].copy()

            # ── 1. Check presence ────────────────────────────
            if not _json_key_exists(value, fc.name):
                if fc.is_required():
                    errors.append(
                        ValidationError(
                            fc.name, "field required", "missing"
                        )
                    )
                else:
                    data[fc.name] = fc.default_val()
                continue

            # ── 2. Extract raw value ─────────────────────────
            var raw: String
            try:
                var v = value[fc.name]
                if v.is_string():
                    raw = v.string_value()
                elif v.is_null():
                    if fc.is_required():
                        errors.append(
                            ValidationError(
                                fc.name, "field required", "missing"
                            )
                        )
                        continue
                    data[fc.name] = fc.default_val()
                    continue
                else:
                    # Numbers / bools → string via raw_json
                    raw = v.raw_json()
                    # Strip quotes for string fields read from numbers
                    if fc.type_name == "string" and raw.byte_length() >= 2:
                        if (raw[byte=0] == '"' and
                                raw[byte=raw.byte_length() - 1] == '"'):
                            var raw_src = String(raw)
                            raw = String(
                                raw_src[byte=1:raw_src.byte_length() - 1]
                            )
            except:
                errors.append(
                    ValidationError(
                        fc.name,
                        "invalid field — unable to read",
                        "type_error",
                    )
                )
                continue

            # ── 3. Type check ────────────────────────────────
            if fc.type_name == "string":
                pass  # already string
            elif fc.type_name == "int":
                try:
                    var v2 = value[fc.name]
                    if not v2.is_int() and not v2.is_number():
                        errors.append(
                            ValidationError(
                                fc.name, "not an int", "type_error"
                            )
                        )
                        continue
                except:
                    errors.append(
                        ValidationError(
                            fc.name, "not an int", "type_error"
                        )
                    )
                    continue
            elif fc.type_name == "float":
                try:
                    var v2 = value[fc.name]
                    if not v2.is_number():
                        errors.append(
                            ValidationError(
                                fc.name, "not a float", "type_error"
                            )
                        )
                        continue
                except:
                    errors.append(
                        ValidationError(
                            fc.name, "not a float", "type_error"
                        )
                    )
                    continue

            # ── 4. String length constraints ─────────────────
            if fc.type_name == "string":
                var byte_len = raw.byte_length()
                if fc.min_len() > 0 and byte_len < fc.min_len():
                    errors.append(
                        ValidationError(
                            fc.name,
                            "must be at least "
                            + String(fc.min_len()) + " characters",
                            "min_length",
                        )
                    )
                    continue

                if fc.max_len() > 0 and byte_len > fc.max_len():
                    errors.append(
                        ValidationError(
                            fc.name,
                            "must be at most "
                            + String(fc.max_len()) + " characters",
                            "max_length",
                        )
                    )
                    continue

                # ── 5. Enum check ────────────────────────────
                var enum_vals = fc.enum_vals()
                if len(enum_vals) > 0:
                    var found = False
                    for j in range(len(enum_vals)):
                        if raw == enum_vals[j]:
                            found = True
                            break
                    if not found:
                        errors.append(
                            ValidationError(
                                fc.name,
                                "must be one of: "
                                + _join_enum(enum_vals),
                                "enum",
                            )
                        )
                        continue

            data[fc.name] = raw

        if len(errors) > 0:
            return ValidationResult.fail(errors^)
        return ValidationResult.ok(data^)


# ── Module‑private helpers ──────────────────────────────────────


def _json_key_exists(value: Value, key: String) -> Bool:
    """Check whether ``key`` is present in the JSON object."""
    var keys = value.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _join_enum(values: List[String]) -> String:
    """Join enum values into a comma‑separated string for error messages."""
    var result = ""
    for i in range(len(values)):
        if i > 0:
            result += ", "
        result += values[i]
    return result
