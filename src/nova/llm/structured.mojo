"""Structured output for LLM chat — JSON Schema builder, ``response_format``
rendering, and typed decode with automatic retry-and-self-correct.

This is the P0 building block that closes the ``structured/typed output``
gap in nova's agent story.  Three pieces work together:

1. :class:`JsonSchema` — a fluent JSON Schema (draft-07 subset) builder.
   Chain calls to describe the shape you want the model to produce::

       var schema = (
           JsonSchema.object("Person")
           .prop("name", JsonSchema.string().min_length(1))
           .prop("age", JsonSchema.integer().minimum(0.0))
           .to_json()
       )

2. :func:`render_response_format` — turns a ``ChatRequest.response_format``
   value into the exact OpenAI wire fragment
   (``{"type":"json_schema","json_schema":{...}}`` or
   ``{"type":"json_object"}``).

3. :func:`chat_structured` (in :mod:`nova.llm.extra`) — sends a chat request
   with the schema attached, validates the raw completion against the schema,
   and on failure appends a self-correction user message (schema + validation
   errors) before retrying, up to ``max_retries`` times.  The first response
   that validates is decoded into a typed ``T`` via ``T.from_json_value``.

Example (typed decode)::

    from nova.llm import OpenAIProvider, ChatRequest, Message, JsonSchema
    from nova.llm.extra import chat_structured
    from std.collections import List
    from json.reflection import JsonDeserializable
    from json.value import Value

    struct Person(JsonDeserializable, Movable):
        var name: String
        var age: Int
        @staticmethod
        def from_json_value(val: Value) raises -> Self:
            return Self(name=val["name"].string_value(), age=Int(val["age"].int_value()))

    var schema = JsonSchema.object("Person") \\
        .prop("name", JsonSchema.string().min_length(1)) \\
        .prop("age", JsonSchema.integer().minimum(0.0))
    var msgs = List[Message]()
    msgs.append(Message.user("Extract the person from the email."))
    var client = OpenAIProvider(api_key="sk-...")
    var person = chat_structured[Person, OpenAIProvider](client, ChatRequest(model="gpt-4o", messages=msgs), schema)
    print(person.value.name, person.value.age)
"""

from std.collections import List
from json.prelude import loads, dumps, Value
from json.schema import ValidationError
from nova.llm.types import Message


def _schema_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


# ══════════════════════════════════════════════════════════════════════════════
# JsonSchema — fluent JSON Schema (draft-07 subset) builder
# ══════════════════════════════════════════════════════════════════════════════


struct JsonSchema(Movable, Copyable, ImplicitlyCopyable):
    """A JSON Schema document built with a fluent chain API.

    Every builder method returns a new :class:`JsonSchema` with the field
    applied, so calls compose left-to-right::

        JsonSchema.object("Person")
            .prop("name", JsonSchema.string().min_length(1))
            .prop("age", JsonSchema.integer().minimum(0.0))

    Supported facets cover the draft-07 subset used for structured LLM
    output: ``type``, ``properties``/``required`` (objects),
    ``items`` (arrays), ``minLength``/``maxLength``/``pattern`` (strings),
    ``minimum``/``maximum`` (numbers), ``enum``, ``description``.
    """

    var _json: String

    def __init__(out self, _json: String = "{}"):
        self._json = _json

    # ── constructors ──────────────────────────────────────────────────────

    @staticmethod
    def from_json(text: String) raises -> Self:
        """Parse an existing JSON Schema document string."""
        var v = loads(text)
        if not v.is_object():
            raise Error("JsonSchema.from_json expects a JSON object schema")
        return Self(_json=text)

    @staticmethod
    def object(title: String = "") raises -> Self:
        """An object schema (optionally titled)."""
        var v = loads("{}")
        v.set("type", Value("object"))
        if title != "":
            v.set("title", Value(title))
        return Self(_json=dumps(v))

    @staticmethod
    def array(items: JsonSchema) raises -> Self:
        """An array schema whose items match *items*."""
        var v = loads("{}")
        v.set("type", Value("array"))
        v.set("items", loads(items.to_json()))
        return Self(_json=dumps(v))

    @staticmethod
    def string() raises -> Self:
        var v = loads("{}")
        v.set("type", Value("string"))
        return Self(_json=dumps(v))

    @staticmethod
    def integer() raises -> Self:
        var v = loads("{}")
        v.set("type", Value("integer"))
        return Self(_json=dumps(v))

    @staticmethod
    def number() raises -> Self:
        var v = loads("{}")
        v.set("type", Value("number"))
        return Self(_json=dumps(v))

    @staticmethod
    def boolean() raises -> Self:
        var v = loads("{}")
        v.set("type", Value("boolean"))
        return Self(_json=dumps(v))

    @staticmethod
    def null() raises -> Self:
        var v = loads("{}")
        v.set("type", Value("null"))
        return Self(_json=dumps(v))

    @staticmethod
    def enum(values: List[String]) raises -> Self:
        """A string enum schema with the given allowed values."""
        var v = loads("{}")
        v.set("type", Value("string"))
        var arr = loads("[]")
        for i in range(len(values)):
            arr.append(Value(values[i]))
        v.set("enum", arr)
        return Self(_json=dumps(v))

    @staticmethod
    def any_of(schemas: List[JsonSchema]) raises -> Self:
        """A schema that accepts any of *schemas* (``anyOf``)."""
        var v = loads("{}")
        var arr = loads("[]")
        for i in range(len(schemas)):
            arr.append(loads(schemas[i].to_json()))
        v.set("anyOf", arr)
        return Self(_json=dumps(v))

    @staticmethod
    def all_of(schemas: List[JsonSchema]) raises -> Self:
        """A schema that requires all of *schemas* (``allOf``)."""
        var v = loads("{}")
        var arr = loads("[]")
        for i in range(len(schemas)):
            arr.append(loads(schemas[i].to_json()))
        v.set("allOf", arr)
        return Self(_json=dumps(v))

    # ── object facets ─────────────────────────────────────────────────────

    def prop(
        self, name: String, schema: JsonSchema, required: Bool = True
    ) raises -> Self:
        """Add a property to an object schema.

        Args:
            name: Property name.
            schema: Property's value schema.
            required: Whether the property is required (added to
                ``required`` array).  Default True.
        """
        var v = loads(self._json)
        var props = loads("{}")
        if _schema_has(v, "properties"):
            props = v["properties"]
        props.set(name, loads(schema.to_json()))
        v.set("properties", props)
        if required:
            var req = loads("[]")
            if _schema_has(v, "required"):
                req = v["required"]
            req.append(Value(name))
            v.set("required", req)
        return Self(_json=dumps(v))

    def additional_properties(self, allow: Bool = True) raises -> Self:
        """Set ``additionalProperties`` (default True = allow extra keys)."""
        var v = loads(self._json)
        v.set("additionalProperties", Value(allow))
        return Self(_json=dumps(v))

    # ── string facets ─────────────────────────────────────────────────────

    def min_length(self, n: Int) raises -> Self:
        var v = loads(self._json)
        v.set("minLength", Value(n))
        return Self(_json=dumps(v))

    def max_length(self, n: Int) raises -> Self:
        var v = loads(self._json)
        v.set("maxLength", Value(n))
        return Self(_json=dumps(v))

    def pattern(self, pattern: String) raises -> Self:
        var v = loads(self._json)
        v.set("pattern", Value(pattern))
        return Self(_json=dumps(v))

    # ── numeric facets ────────────────────────────────────────────────────

    def minimum(self, n: Float64) raises -> Self:
        var v = loads(self._json)
        v.set("minimum", Value(n))
        return Self(_json=dumps(v))

    def maximum(self, n: Float64) raises -> Self:
        var v = loads(self._json)
        v.set("maximum", Value(n))
        return Self(_json=dumps(v))

    def exclusive_minimum(self, n: Float64) raises -> Self:
        var v = loads(self._json)
        v.set("exclusiveMinimum", Value(n))
        return Self(_json=dumps(v))

    def exclusive_maximum(self, n: Float64) raises -> Self:
        var v = loads(self._json)
        v.set("exclusiveMaximum", Value(n))
        return Self(_json=dumps(v))

    # ── array facets ──────────────────────────────────────────────────────

    def min_items(self, n: Int) raises -> Self:
        var v = loads(self._json)
        v.set("minItems", Value(n))
        return Self(_json=dumps(v))

    def max_items(self, n: Int) raises -> Self:
        var v = loads(self._json)
        v.set("maxItems", Value(n))
        return Self(_json=dumps(v))

    def unique_items(self, unique: Bool = True) raises -> Self:
        var v = loads(self._json)
        v.set("uniqueItems", Value(unique))
        return Self(_json=dumps(v))

    # ── misc ──────────────────────────────────────────────────────────────

    def description(self, text: String) raises -> Self:
        var v = loads(self._json)
        v.set("description", Value(text))
        return Self(_json=dumps(v))

    def title(self, text: String) raises -> Self:
        var v = loads(self._json)
        v.set("title", Value(text))
        return Self(_json=dumps(v))

    # ── output ────────────────────────────────────────────────────────────

    def to_json(self) -> String:
        """Return the schema as a JSON string."""
        return self._json

    def to_value(self) raises -> Value:
        """Return the schema as a parsed ``Value``."""
        return loads(self._json)

    def to_response_format(self) raises -> String:
        """Render as a full OpenAI ``response_format`` object.

        Returns ``{"type":"json_schema","json_schema":<schema>}`` which is the
        exact value for ``ChatRequest.response_format``.
        """
        var v = loads("{}")
        v.set("type", Value("json_schema"))
        v.set("json_schema", loads(self._json))
        return dumps(v)


# ══════════════════════════════════════════════════════════════════════════════
# render_response_format — wire fragment rendering
# ══════════════════════════════════════════════════════════════════════════════


def render_response_format(rf: String) raises -> String:
    """Render a ``ChatRequest.response_format`` value for the OpenAI payload.

    Accepted forms:

    - ``""`` (empty) → returns ``""``; caller omits the field.
    - ``"json_object"`` → ``{"type":"json_object"}``.
    - ``"json_schema"`` → ``{"type":"json_schema"}`` (schema-less strict mode).
    - A bare JSON Schema ``{...}`` → wrapped:
      ``{"type":"json_schema","json_schema":<schema>}``.
    - A full response_format object → passed through unchanged.  A top-level
      ``"type"`` key whose value is a response_format kind (``json_object``,
      ``json_schema``, ``text``) marks the wrapper; JSON-Schema ``type``
      values (``object``, ``array``, ...) are treated as a bare schema.

    Raises:
        Error: On an unrecognized value (not empty, not the two keywords,
            not a JSON object).
    """
    if rf == "":
        return ""
    if rf == "json_object":
        return '{"type":"json_object"}'
    if rf == "json_schema":
        return '{"type":"json_schema"}'
    if not rf.startswith("{"):
        raise Error(
            "response_format must be 'json_object', 'json_schema', a JSON "
            "Schema object, or a full response_format object; got: " + rf
        )
    var v = loads(rf)
    if v.is_object() and _schema_has(v, "type"):
        var tv = v["type"]
        if tv.is_string():
            var t = tv.string_value()
            if t == "json_object" or t == "json_schema" or t == "text":
                # Full response_format object — pass through.
                return rf
    # Bare JSON Schema — wrap it.
    return '{"type":"json_schema","json_schema":' + rf + "}"


def extract_schema(rf: String) raises -> String:
    """Return the bare JSON Schema from a ``response_format`` value.

    The Anthropic provider has no native ``response_format``; it forces
    structured output through a ``tool_use`` call whose ``input_schema``
    must be a bare schema.  This helper pulls that schema out of the same
    five accepted forms as :func:`render_response_format`:

    - ``""`` / ``"json_object"`` / ``"json_schema"`` → ``""`` (no schema to
      force; the caller falls back to a system-prompt hint).
    - A bare JSON Schema ``{...}`` → returned unchanged.
    - A full response_format object → its ``json_schema`` member.  A
      top-level ``"type"`` key whose value is a response_format kind
      (``json_object``, ``json_schema``, ``text``) marks the wrapper;
      JSON-Schema ``type`` values are treated as a bare schema.

    Raises:
        Error: On an unrecognized value (not empty, not a keyword, not a
            JSON object).
    """
    if rf == "" or rf == "json_object" or rf == "json_schema":
        return ""
    if not rf.startswith("{"):
        raise Error(
            "response_format must be 'json_object', 'json_schema', a JSON "
            "Schema object, or a full response_format object; got: " + rf
        )
    var v = loads(rf)
    if v.is_object() and _schema_has(v, "type"):
        var tv = v["type"]
        if tv.is_string():
            var t = tv.string_value()
            if t == "json_object" or t == "json_schema" or t == "text":
                # Full response_format object — pull the schema member.
                if _schema_has(v, "json_schema"):
                    return dumps(v["json_schema"])
                return ""
    # Bare JSON Schema — use as-is.
    return rf


# ══════════════════════════════════════════════════════════════════════════════
# Self-correction message construction
# ══════════════════════════════════════════════════════════════════════════════


def build_self_correct_message(
    errors: List[ValidationError], schema_json: String
) raises -> Message:
    """Build a user message asking the model to fix its structured output.

    The message contains the schema and every validation error so the model
    can correct its previous attempt.  Used by :func:`chat_structured` after
    a schema validation failure.

    Args:
        errors: Validation errors from the failed attempt.
        schema_json: The JSON Schema the model must satisfy.

    Returns:
        A ``Message.user`` ready to append to the conversation.
    """
    var body = String(
        "Your previous response did not match the required JSON Schema. "
        "Fix the errors and reply with ONLY a single JSON object that "
        "satisfies the schema.\n\nSchema:\n" + schema_json
    )
    if len(errors) > 0:
        body += "\n\nValidation errors:"
        for i in range(len(errors)):
            body += "\n- " + errors[i].path + ": " + errors[i].message
    return Message.user(body)


def build_invalid_json_message() raises -> Message:
    """Build a user message for a completion that was not valid JSON."""
    return Message.user(
        "Your previous response was not valid JSON. Reply with ONLY a single "
        "JSON object that satisfies the requested schema."
    )
