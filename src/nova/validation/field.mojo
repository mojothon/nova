"""
Field descriptor for request-body validation.

Provides ``FieldConfig`` — a builder that describes the validation
rules for a single JSON field.  Combine several ``FieldConfig``
instances inside a ``Schema`` and call ``Schema.validate`` to check
an incoming JSON body.

Because Mojo 1.0b2 does not allow ``ImplicitlyCopyable`` on structs
that contain ``List``, builder methods mutate ``self`` in place and
return nothing.  Use intermediate variables for chaining::

    var f = Field.required()
    f.min_length(1)
    f.max_length(128)
    f.enum_values(values)
"""

from std.collections import List


struct FieldConfig(Copyable, Movable):
    """Validation rules for one JSON field.

    Builder methods mutate ``self`` in place.  Factory methods
    (``required``, ``optional``) return a new ``Self`` ready for
    further configuration.

    Internal fields use a ``_`` prefix to avoid name clashes with
    the public builder methods of the same name (``required`` /
    ``min_length`` / ``max_length`` / ``enum_values``).
    """

    var name: String
    var type_name: String
    var _required: Bool
    var _min_len: Int
    var _max_len: Int
    var _default: String
    var _enum_vals: List[String]

    # ── Constructors ────────────────────────────────────────────

    def __init__(out self):
        """Create an optional string field with no constraints."""
        self.name = ""
        self.type_name = "string"
        self._required = False
        self._min_len = 0
        self._max_len = 0
        self._default = ""
        self._enum_vals = List[String]()

    @staticmethod
    def required() -> Self:
        """Create a required field with no default.

        Follow up with builder calls on the returned value::

            var f = Field.required()
            f.min_length(1)
        """
        var f = Self()
        f._required = True
        return f^

    @staticmethod
    def optional(default: String = "") -> Self:
        """Create an optional field with *default* as fallback."""
        var f = Self()
        f._required = False
        f._default = default
        return f^

    # ── Builder methods (mutate in place — no chaining) ─────────

    def min_length(mut self, n: Int):
        """Require string values to be at least *n* characters."""
        self._min_len = n

    def max_length(mut self, n: Int):
        """Require string values to be at most *n* characters."""
        self._max_len = n

    def enum_values(mut self, var values: List[String]):
        """Restrict the field to one of the given string values."""
        self._enum_vals = values^

    def of_type(mut self, type_name: String):
        """Override the expected JSON type (default ``"string"``).

        Accepted type names: ``"string"``, ``"int"``, ``"float"``,
        ``"bool"``.
        """
        self.type_name = type_name

    # ── Read accessors (used by Schema during validation) ───────

    def is_required(self) -> Bool:
        return self._required

    def min_len(self) -> Int:
        return self._min_len

    def max_len(self) -> Int:
        return self._max_len

    def default_val(self) -> String:
        return self._default

    def enum_vals(self) -> List[String]:
        """Return a **copy** of the allowed-values list."""
        return self._enum_vals.copy()
