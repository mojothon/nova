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
from nova.llm.extra import (
    OpenAICompatProvider,
    deepseek_provider,
    gemini_provider,
    mistral_provider,
    ollama_provider,
    qwen_provider,
)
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

    A *projection* of :mod:`nova.llm.extra`'s factory fields (see
    :func:`_vendor_defaults`) — the agent can pick a provider with a
    single ``llm_vendor`` string without keeping a second copy of the
    presets.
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


def _defaults_from_provider(p: OpenAICompatProvider) -> _VendorDefaults:
    """Project a provider's preset fields onto the agent's config struct."""
    return _VendorDefaults(
        base_url=p.base_url,
        env_var=p.env_var,
        default_model=p.default_model,
    )


def _vendor_defaults(vendor: String) raises -> _VendorDefaults:
    """Return the preset config for *vendor* (deepseek|qwen|gemini|mistral|ollama).

    The presets are **read from** :mod:`nova.llm.extra`'s factories, not
    copied: this function used to hold a second literal table (its own
    docstring said "mirrors nova.llm.extra"), which drifts the moment the
    factory changes.  One table, one source — asserted by
    ``test_vendor_defaults_match_llm_extra``.

    Raises:
        Error: If *vendor* is not a known preset name.
    """
    if vendor == "deepseek":
        return _defaults_from_provider(deepseek_provider())
    if vendor == "qwen":
        return _defaults_from_provider(qwen_provider())
    if vendor == "gemini":
        return _defaults_from_provider(gemini_provider())
    if vendor == "mistral":
        return _defaults_from_provider(mistral_provider())
    if vendor == "ollama":
        return _defaults_from_provider(ollama_provider())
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
    # Probe once, not per chunk: this used to call ``Python.import_module``
    # and compare ``id()``s inside the loop, i.e. hundreds of Python
    # round-trips per streamed reply just to learn whether a callback was
    # supplied.  Same answer, computed once before the loop.
    var builtins = Python.import_module("builtins")
    var no_on_delta = Bool(builtins.id(on_delta) == builtins.id(Python.none()))
    for i in range(len(chunks)):
        if chunks[i].content != "" and not no_on_delta:
            var discard = on_delta(PythonObject(chunks[i].content))
            _ = discard  # suppress unused-result warning
        if chunks[i].tool_calls_json != "":
            tjs = chunks[i].tool_calls_json
    return _LlmReply.from_stream_chunks(chunks, tjs)
