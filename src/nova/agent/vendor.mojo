# ── Agent — LLM vendor presets + tool-output validation (internal) ──
# Vendor default endpoints, streamed-reply assembly and tool-output
# schema validation for the orchestration engine.
# Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).

from std.python import Python, PythonObject

from json.value import Value
from json.prelude import loads, dumps

from nova.mcp.types import JsonSchema
from json.schema import validate as schema_validate

from nova.llm.types import ChatRequest
from nova.llm.extra import OpenAICompatProvider
from nova.agent.types import _LlmReply


def _schema_error_payload(
    schema: JsonSchema, output: String, reason: String
) raises -> String:
    """Build a machine-readable tool-output schema-mismatch payload.

    Returned (instead of raw tool text) when a tool result violates its
    declared ``outputSchema``; the LLM can read ``expected_schema`` and
    ``reason`` to fix its next call.  ``tool_output`` carries the raw
    (possibly non-JSON) text so nothing is lost.
    """
    var obj = loads("{}")
    obj.set("error", Value("tool output failed schema validation"))
    obj.set("reason", Value(reason))
    obj.set("expected_schema", schema.to_value())
    obj.set("tool_output", Value(output))
    return dumps(obj)


def _validate_tool_output(text: String, schema: JsonSchema) raises -> String:
    """Validate a tool result against its declared output schema.

    Schema-less tools (``schema.is_empty()``) pass through untouched —
    the classic plain-text tool-result behavior.  When a schema is
    declared the output must parse as JSON and satisfy it; a mismatch
    yields :func:`_schema_error_payload` instead of raw text, so the LLM
    receives a fixable error rather than garbage.
    """
    if schema.is_empty():
        return text
    var doc = loads("null")
    var parse_failed = False
    try:
        doc = loads(text)
    except:
        parse_failed = True
    if parse_failed:
        return _schema_error_payload(
            schema, text, "tool output is not valid JSON"
        )
    var result = schema_validate(doc, schema.to_value())
    if result.valid:
        return text
    var errs = ""
    for i in range(len(result.errors)):
        errs += "- " + result.errors[i].path + ": " + result.errors[i].message + "\n"
    return _schema_error_payload(schema, text, errs)


struct _VendorDefaults(Movable, Copyable):
    """Preset endpoint configuration for one LLM vendor.

    Mirrors :mod:`nova.llm.extra`'s vendor factories so the agent can
    pick a provider with a single ``llm_vendor`` string.
    """
    var base_url: String
    var env_var: String
    var default_model: String

    def __init__(
        out self,
        base_url: String,
        env_var: String,
        default_model: String,
    ):
        self.base_url = base_url
        self.env_var = env_var
        self.default_model = default_model


def _vendor_defaults(vendor: String) raises -> _VendorDefaults:
    """Return the preset config for *vendor* (deepseek|qwen|gemini|mistral|ollama).

    Raises:
        Error: If *vendor* is not a known preset name.
    """
    if vendor == "deepseek":
        return _VendorDefaults(
            base_url="https://api.deepseek.com",
            env_var="DEEPSEEK_API_KEY",
            default_model="deepseek-chat",
        )
    if vendor == "qwen":
        return _VendorDefaults(
            base_url="https://dashscope.aliyuncs.com/compatible-mode/v1",
            env_var="DASHSCOPE_API_KEY",
            default_model="qwen-plus",
        )
    if vendor == "gemini":
        return _VendorDefaults(
            base_url="https://generativelanguage.googleapis.com/v1beta/openai",
            env_var="GEMINI_API_KEY",
            default_model="gemini-2.0-flash",
        )
    if vendor == "mistral":
        return _VendorDefaults(
            base_url="https://api.mistral.ai/v1",
            env_var="MISTRAL_API_KEY",
            default_model="mistral-large-latest",
        )
    if vendor == "ollama":
        return _VendorDefaults(
            base_url="http://localhost:11434/v1",
            env_var="",
            default_model="llama3.1",
        )
    raise Error(
        "Unknown llm_vendor '" + vendor
        + "' (expected deepseek|qwen|gemini|mistral|ollama)"
    )


def _stream_reply(
    provider: OpenAICompatProvider,
    request: ChatRequest,
    on_delta: PythonObject,
) raises -> _LlmReply:
    """Stream *request* through *provider*, emitting deltas to *on_delta*.

    Collects the streamed chunks from the provider, forwards every
    content delta to *on_delta* (``(delta: str) -> None``; skipped when
    it is Python ``None``), and assembles the reply — including the
    reassembled ``tool_calls`` array the provider attached to the final
    chunk.  Used by :meth:`Agent._llm_chat` for both primary and backup
    endpoints.
    """
    var chunks = provider.chat_stream(request)
    var tjs = ""
    for i in range(len(chunks)):
        var b = Python.import_module("builtins")
        var is_none = b.id(on_delta) == b.id(Python.none())
        if chunks[i].content != "" and not Bool(is_none):
            var discard = on_delta(PythonObject(chunks[i].content))
            _ = discard  # suppress unused-result warning
        if chunks[i].tool_calls_json != "":
            tjs = chunks[i].tool_calls_json
    return _LlmReply.from_stream_chunks(chunks^, tjs)
