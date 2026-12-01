from std.collections import List
from std.python import Python, PythonObject

from json.prelude import loads, dumps, Value
from json.reflection import JsonDeserializable
from json.schema import validate as schema_validate

from json.schema import ValidationError
from nova.llm.types import Message, ChatRequest, ChatResponse, StreamChunk
from nova.llm.provider import OpenAIProvider
from nova.llm.extra import ChatProvider, chat_structured
from nova.llm.structured import (
    JsonSchema,
    render_response_format,
    extract_schema,
    build_self_correct_message,
    build_invalid_json_message,
)


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def assert_equal[T: Equatable](actual: T, expected: T, msg: String = "") raises:
    if actual != expected:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


struct Person(JsonDeserializable, Movable):
    """Typed target for structured-output tests."""

    var name: String
    var age: Int

    def __init__(out self, name: String, age: Int):
        self.name = name
        self.age = age

    @staticmethod
    def from_json_value(json: Value) raises -> Self:
        return Self(
            name=json["name"].string_value(),
            age=Int(json["age"].int_value()),
        )


struct MockProvider(ChatProvider, Movable):
    """A scripted ChatProvider: returns canned content strings in order.

    The response queue lives in a Python list so ``chat`` (whose ``self``
    is immutable per the trait) can consume it without mutating Mojo state.
    """

    var responses: PythonObject
    var _py_len: PythonObject

    def __init__(out self, contents: List[String]) raises:
        var py_list = Python.list()
        for i in range(len(contents)):
            _ = py_list.append(PythonObject(contents[i]))
        self.responses = py_list
        self._py_len = Python.evaluate("lambda l: len(l)")

    def chat(self, request: ChatRequest) raises -> ChatResponse:
        var n = Int(py=self._py_len(self.responses))
        if n == 0:
            return ChatResponse(content="{}", model="test-model")
        var content = String(self.responses.pop(PythonObject(0)))
        return ChatResponse(
            content=content, model="test-model", finish_reason="stop"
        )

    def chat_stream(self, request: ChatRequest) raises -> List[StreamChunk]:
        return List[StreamChunk]()


def test_schema_advanced_facets() raises:
    """The 8 advanced facets had no direct witness.

    Each one round-trips the schema JSON through loads/set/dumps —
    a mutant setting the wrong key (minItems -> maxItems,
    exclusiveMinimum -> minimum) silently sends a weaker schema to
    the provider.  Member-level presence AND absence of the
    sibling key is the contract.
    """
    var b = JsonSchema.integer().exclusive_minimum(0.0).exclusive_maximum(101.0)
    var v = loads(b.to_json())
    assert_equal(
        dumps(v["exclusiveMinimum"]),
        "0.0",
        "the exclusive minimum is set: " + b.to_json(),
    )
    assert_equal(
        dumps(v["exclusiveMaximum"]), "101.0", "the exclusive maximum is set"
    )
    assert_true(
        b.to_json().find('"minimum"') == -1, "no non-exclusive sibling leaks in"
    )

    var arr = (
        JsonSchema.array(JsonSchema.string())
        .min_items(2)
        .max_items(9)
        .unique_items()
    )
    var av = loads(arr.to_json())
    assert_equal(Int(av["minItems"].int_value()), 2, "minItems is 2")
    assert_equal(Int(av["maxItems"].int_value()), 9, "maxItems is 9")
    assert_true(av["uniqueItems"].is_bool(), "uniqueItems is present")

    var open_obj = JsonSchema.object("O").additional_properties()
    var closed_obj = JsonSchema.object("C").additional_properties(False)
    assert_true(
        loads(open_obj.to_json())["additionalProperties"].is_bool(),
        "additionalProperties is present (default)",
    )
    var closed_doc = closed_obj.to_json()
    assert_true(
        closed_doc.find('"additionalProperties":false') >= 0,
        "allow=False forbids extra keys: " + closed_doc,
    )

    # anyOf / allOf wrap their members as a JSON array
    var members = List[JsonSchema]()
    members.append(JsonSchema.string())
    members.append(JsonSchema.integer())
    var any = JsonSchema.any_of(members)
    var anyv = loads(any.to_json())
    assert_true(anyv["anyOf"].is_array(), "anyOf is an array")
    assert_equal(
        len(anyv["anyOf"].array_items()), 2, "anyOf carries both members"
    )
    assert_equal(
        anyv["anyOf"][0]["type"].string_value(),
        "string",
        "the first member survives the round-trip",
    )
    var all = JsonSchema.all_of(members)
    var allv = loads(all.to_json())
    assert_true(allv["allOf"].is_array(), "allOf is an array")
    assert_true(
        any.to_json().find('"allOf"') == -1, "anyOf does not leak an allOf key"
    )
    print("[OK] test_schema_advanced_facets")


def person_schema() raises -> JsonSchema:
    """Person: {name: str, age: int}."""
    return (
        JsonSchema.object("Person")
        .prop("name", JsonSchema.string().min_length(1))
        .prop("age", JsonSchema.integer().minimum(0.0))
    )


def make_request() raises -> ChatRequest:
    var msgs = List[Message]()
    msgs.append(Message.user("Extract the person from the text."))
    return ChatRequest(model="test-model", messages=msgs)


# ══════════════════════════════════════════════════════════════════════════════
# JsonSchema builder
# ══════════════════════════════════════════════════════════════════════════════


def test_schema_object() raises:
    var s = (
        JsonSchema.object("Person")
        .prop("name", JsonSchema.string().min_length(1))
        .prop("age", JsonSchema.integer().minimum(0.0))
    )
    var v = loads(s.to_json())
    assert_true(v.is_object())
    assert_equal(v["type"].string_value(), "object")
    assert_equal(v["title"].string_value(), "Person")
    assert_true(s.to_json().find('"name"') >= 0)
    assert_true(s.to_json().find('"minLength"') >= 0)
    assert_true(s.to_json().find('"minimum"') >= 0)
    var props = v["properties"]
    assert_true(props.is_object())
    assert_equal(props["name"]["type"].string_value(), "string")
    assert_equal(props["age"]["type"].string_value(), "integer")


def test_schema_array_and_enum() raises:
    var tags = List[String]()
    tags.append("low")
    tags.append("high")
    var s = (
        JsonSchema.object("Result")
        .prop("tags", JsonSchema.array(JsonSchema.string()))
        .prop("level", JsonSchema.enum(tags))
    )
    var v = loads(s.to_json())
    var props = v["properties"]
    assert_equal(props["tags"]["type"].string_value(), "array")
    assert_equal(props["tags"]["items"]["type"].string_value(), "string")
    assert_equal(props["level"]["enum"].array_count(), 2)
    var required = v["required"]
    assert_equal(required.array_count(), 2)


def test_schema_constraints() raises:
    var s = (
        JsonSchema.string()
        .title("Code")
        .min_length(2)
        .max_length(8)
        .pattern("^[a-z]+$")
    )
    var v = loads(s.to_json())
    assert_equal(Int(v["minLength"].int_value()), 2)
    assert_equal(Int(v["maxLength"].int_value()), 8)
    assert_equal(v["pattern"].string_value(), "^[a-z]+$")
    var n = JsonSchema.number().minimum(1.0).maximum(5.0)
    var nv = loads(n.to_json())
    assert_equal(nv["minimum"].float_value(), 1.0)
    assert_equal(nv["maximum"].float_value(), 5.0)


def test_schema_to_response_format() raises:
    var s = JsonSchema.object("P").prop("name", JsonSchema.string())
    var rf = s.to_response_format()
    var v = loads(rf)
    assert_equal(v["type"].string_value(), "json_schema")
    assert_equal(v["json_schema"]["title"].string_value(), "P")


def test_schema_validation_passes() raises:
    var s = person_schema()
    var doc = loads('{"name":"Alice","age":30}')
    var sv = loads(s.to_json())
    var result = schema_validate(doc, sv)
    assert_true(result.valid)


# ══════════════════════════════════════════════════════════════════════════════
# render_response_format / extract_schema
# ══════════════════════════════════════════════════════════════════════════════


def test_render_response_format() raises:
    assert_equal(render_response_format(""), "")
    assert_equal(
        render_response_format("json_object"), '{"type":"json_object"}'
    )
    assert_equal(
        render_response_format("json_schema"), '{"type":"json_schema"}'
    )
    var bare = '{"type":"object","properties":{}}'
    var wrapped = render_response_format(bare)
    var v = loads(wrapped)
    assert_equal(v["type"].string_value(), "json_schema")
    assert_equal(v["json_schema"]["type"].string_value(), "object")
    # A full response_format object passes through unchanged.
    var full = '{"type":"json_schema","json_schema":{"type":"object"}}'
    assert_equal(render_response_format(full), full)


def test_extract_schema() raises:
    assert_equal(extract_schema(""), "")
    assert_equal(extract_schema("json_object"), "")
    assert_equal(extract_schema("json_schema"), "")
    var bare = '{"type":"object","properties":{}}'
    assert_equal(extract_schema(bare), bare)
    var full = (
        '{"type":"json_schema","json_schema":{"type":"object","title":"T"}}'
    )
    var extracted = extract_schema(full)
    var v = loads(extracted)
    assert_equal(v["type"].string_value(), "object")
    assert_equal(v["title"].string_value(), "T")


# ══════════════════════════════════════════════════════════════════════════════
# Self-correction messages
# ══════════════════════════════════════════════════════════════════════════════


def test_self_correct_message() raises:
    var s = person_schema()
    var doc = loads('{"name":123,"age":-5}')
    var sv = loads(s.to_json())
    var result = schema_validate(doc, sv)
    assert_true(not result.valid)
    var msg = build_self_correct_message(result.errors, s.to_json())
    assert_equal(msg.role, "user")
    assert_true(msg.content.find("Schema") >= 0)
    assert_true(msg.content.find('"name"') >= 0 or msg.content.find("age") >= 0)


def test_self_correct_empty_errors() raises:
    """No validation errors -> no "Validation errors:" section.

    The len(errors) > 0 guard appends the error list only when it is
    non-empty; flipping it to >= 0 (always true) would ship a bare
    "Validation errors:" header with nothing under it — a confusing
    instruction for the model on the retry round.
    """
    var s = person_schema()
    var msg = build_self_correct_message(List[ValidationError](), s.to_json())
    assert_true(
        msg.content.find("Validation errors") < 0,
        "empty errors list omits the validation-errors section: " + msg.content,
    )
    assert_true(msg.content.find("Schema") >= 0, "the schema is still attached")


def test_invalid_json_message() raises:
    var msg = build_invalid_json_message()
    assert_equal(msg.role, "user")
    assert_true(msg.content.find("valid JSON") >= 0)


# ══════════════════════════════════════════════════════════════════════════════
# chat_structured — retry-and-self-correct loop
# ══════════════════════════════════════════════════════════════════════════════


def test_chat_structured_first_try() raises:
    var contents = List[String]()
    contents.append('{"name":"Alice","age":30}')
    var provider = MockProvider(contents)
    var result = chat_structured[Person, MockProvider](
        provider, make_request(), person_schema()
    )
    assert_equal(result.attempts, 1)
    assert_equal(result.value.name, "Alice")
    assert_equal(result.value.age, 30)


def test_chat_structured_self_corrects() raises:
    var contents = List[String]()
    contents.append('{"name":123,"age":-5}')  # violates schema
    contents.append('{"name":"Bob","age":42}')
    var provider = MockProvider(contents)
    var result = chat_structured[Person, MockProvider](
        provider, make_request(), person_schema()
    )
    assert_equal(result.attempts, 2)
    assert_equal(result.value.name, "Bob")
    assert_equal(result.value.age, 42)


def test_chat_structured_retries_until_success() raises:
    var contents = List[String]()
    contents.append('{"name":1}')  # not a string
    contents.append('{"name":"C",32}')  # invalid JSON
    contents.append('{"name":"Carol","age":33}')
    var provider = MockProvider(contents)
    var result = chat_structured[Person, MockProvider](
        provider, make_request(), person_schema()
    )
    assert_equal(result.attempts, 3)
    assert_equal(result.value.name, "Carol")


def test_chat_structured_raises_after_exhaustion() raises:
    var contents = List[String]()
    for _ in range(4):
        contents.append('{"bad": true}')
    var provider = MockProvider(contents)
    var caught = False
    try:
        var result = chat_structured[Person, MockProvider](
            provider, make_request(), person_schema(), max_retries=3
        )
    except:
        caught = True
    assert_true(caught)


# ══════════════════════════════════════════════════════════════════════════════
# Wire payload mapping — response_format renders into build_payload
# ══════════════════════════════════════════════════════════════════════════════


def test_openai_payload_contains_response_format() raises:
    var req = make_request()
    req.response_format = (
        JsonSchema.object("P")
        .prop("name", JsonSchema.string())
        .to_response_format()
    )
    var payload = OpenAIProvider.build_payload(req, "gpt-4o", False)
    assert_true(payload.find('"response_format"') >= 0)
    assert_true(payload.find('"json_schema"') >= 0)


def test_openai_payload_omits_response_format_when_empty() raises:
    var payload = OpenAIProvider.build_payload(make_request(), "gpt-4o", False)
    assert_true(payload.find('"response_format"') < 0)


def main() raises:
    test_schema_advanced_facets()
    test_schema_object()
    test_schema_array_and_enum()
    test_schema_constraints()
    test_schema_to_response_format()
    test_schema_validation_passes()
    test_render_response_format()
    test_extract_schema()
    test_self_correct_message()
    test_self_correct_empty_errors()
    test_invalid_json_message()
    test_chat_structured_first_try()
    test_chat_structured_self_corrects()
    test_chat_structured_retries_until_success()
    test_chat_structured_raises_after_exhaustion()
    test_openai_payload_contains_response_format()
    test_openai_payload_omits_response_format_when_empty()
    print("test_llm_structured: all checks passed")
