"""FastAPI-style request-body parsing with compile-time typed deserialization.

Combines ``Schema.validate()`` (field-level constraints) with
``deserialize_json[T]`` (compile-time struct mapping) into a single
zero-overhead call.  Controllers receive properly typed Mojo structs
instead of string-keyed ``Dict`` lookups.

Usage::

    from nova.serialization.body import parse_body, BodyResult

    def handler(req: NovaRequest) raises -> Response:
        var result = parse_body[UserCreate](req)
        if result.is_err():
            return result.error_response()   # 422 Unprocessable Entity
        var input = result.unwrap()           # UserCreate struct
        # input.name, input.email — typed and validated
"""

from flare.http import Response
from nova.core.request import NovaRequest
from nova.validation import Schema, ValidationResult, ValidationError
from json.prelude import deserialize_value
from std.collections import List, Optional


# ---------------------------------------------------------------------------
# BodyResult — like Rust's Result<T, E>
# ---------------------------------------------------------------------------


struct BodyResult[T: Movable & Defaultable & Deinitable](Movable):
    """Either a successfully deserialized value or a 422 error response.

    Callers check ``is_ok()`` / ``is_err()`` and then unwrap on success
    or call ``error_response()`` to propagate the structured error.
    """

    var _ok: Bool
    var _value: Self.T
    """The deserialized struct (uninitialised on error)."""

    var _err: Optional[ValidationResult]
    """Validation failures.  ``error_response()`` re-materializes the
    422 JSON only when the caller requests it."""

    def __init__(out self):
        self._ok = False
        self._value = Self.T()
        self._err = Optional[ValidationResult](None)

    def _init_ok(mut self, var value: Self.T) raises:
        self._ok = True
        self._value = value^

    def _init_err(mut self, var validation_result: ValidationResult) raises:
        self._ok = False
        self._err = Optional(validation_result^)

    def is_ok(self) -> Bool:
        return self._ok

    def is_err(self) -> Bool:
        return not self._ok

    def unwrap(mut self) raises -> Self.T:
        """Return the deserialized value.  Raises if in error state."""
        if not self._ok:
            raise Error("BodyResult: unwrap() on error state")
        # Take ownership of the value (leave _value as defaulted)
        var taken = Self.T()
        _swap_t[Self.T](self._value, taken)
        self._ok = False
        return taken^

    def error_response(mut self) raises -> Response:
        """Return a 422 JSON response with structured error details."""
        var err = self._err.take()
        return err.error_response()


# ---------------------------------------------------------------------------
# Validatable — trait for structs that carry their own Schema
# ---------------------------------------------------------------------------


trait Validatable:
    """Struct that defines field-level validation rules.

    Each struct implementing this trait supplies a schema via
    the ``schema()`` static method, used by ``parse_body`` to
    validate JSON before compile-time deserialization.
    """

    def schema(self) raises -> Schema:
        """Return the ``Schema`` describing field constraints.

        Implementing structs should decorate this as ``@staticmethod``
        and ignore ``self``.
        """
        ...


# ---------------------------------------------------------------------------
# parse_body — the main entry point
# ---------------------------------------------------------------------------


def parse_body[
    T: Movable & Defaultable & Deinitable & Validatable,
    target: StaticString = "cpu",
](req: NovaRequest) raises -> BodyResult[T]:
    """Parse, validate, and deserialize a JSON request body into ``T``.

    Steps:
    1.  Parse request body → ``json.Value``.
    2.  Validate against ``T.schema()`` → 422 on failure.
    3.  Compile-time deserialization via ``deserialize_json[T]``.

    Parameters:
        T: Target struct type (must be ``Defaultable``, ``Movable``,
           and ``Validatable``).
        target: JSON parsing backend (``"cpu"`` default).

    Returns:
        ``BodyResult[T]`` — ``unwrap()`` or ``error_response()``.

    **Never throws**: the outermost ``try/except`` catches every
    possible exception — including parse errors from ``req.json()``,
    schema validation throws, and deserialization failures — and
    converts them all to 422 ``ValidationError`` responses.  This
    prevents unhandled exceptions from reaching the recovery
    middleware as 500s.
    """
    try:
        # Step 1: Parse JSON body → Value
        var json_val = req.json()

        # Step 2: Schema-based field validation
        # Construct a temporary instance to call schema() on
        var tmp = T()
        var schema = tmp.schema()
        var validation_result = schema.validate(json_val)
        if not validation_result.is_ok():
            var b = BodyResult[T]()
            b._init_err(validation_result^)
            return b^

        # Step 3: Compile-time struct deserialization.
        # Reuse the already-parsed json_val instead of re-calling
        # req.body_text() — avoids double-parse and potential body
        # consumption issues.
        #
        # Wrapped in try/catch: deserialize_value throws on missing
        # required fields or type mismatches. Schema validation (step 2)
        # catches most of these upfront, but edge cases (e.g. a required
        # field whose key passes schema validation yet triggers a
        # reflection-level throw) must be caught here and converted to
        # 422, not allowed to propagate to the recovery middleware as 500.
        try:
            var value = deserialize_value[T](json_val)
            var b = BodyResult[T]()
            b._init_ok(value^)
            return b^
        except e:
            # Build a synthetic 422 error so the caller gets a structured
            # validation failure instead of a generic 500.
            var errors = List[ValidationError]()
            errors.append(
                ValidationError(
                    "_body",
                    "deserialization failed: " + String(e),
                    "type_error",
                )
            )
            var b = BodyResult[T]()
            b._init_err(ValidationResult.fail(errors^))
            return b^
    except e:
        # Outermost safety net — catches exceptions from req.json(),
        # schema.validate(), or any other unexpected failure path.
        # Returns a 422 with a static message so that nested exception
        # formatting cannot itself throw.
        var errors = List[ValidationError]()
        errors.append(
            ValidationError(
                "_body",
                "unable to parse request body",
                "type_error",
            )
        )
        var b = BodyResult[T]()
        b._init_err(ValidationResult.fail(errors^))
        return b^


# ---------------------------------------------------------------------------
# Internal helper — swap two values of the same type
# ---------------------------------------------------------------------------


def _swap_t[T: Movable & Deinitable](mut a: T, mut b: T) raises:
    """Swap ownership of two values."""
    # Use a temporary of type T
    var tmp = b^
    b = a^
    a = tmp^


# Convenience alias
comptime BodyParser = parse_body
