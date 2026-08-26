"""LLM (Large Language Model) provider abstraction for Nova.

Provides a unified interface for OpenAI, Anthropic, and compatible
chat completion APIs with streaming support natively integrated into
Nova's SSE response system.

Quick start::

    from nova.llm import OpenAIProvider, Message, ChatRequest

    var client = OpenAIProvider(api_key="sk-...")
    var msgs = List[Message]()
    msgs.append(Message.system("Be concise"))
    msgs.append(Message.user("What is Nova?"))

    var resp = client.chat(ChatRequest(model="gpt-4o", messages=msgs))
    print(resp.content)

For streaming to Nova SSE::

    def handler(req) raises -> Response:
        var ch = provider.chat_to_sse(build_request(req))
        return stream_sse_response(ch^)
"""

from nova.llm.types import (
    Message,
    ChatRequest,
    ChatResponse,
    StreamChunk,
)

from nova.llm.provider import (
    OpenAIProvider,
    AnthropicProvider,
    chat_simple,
    chat_simple_stream,
)

from nova.llm.structured import (
    JsonSchema,
    render_response_format,
    extract_schema,
    build_self_correct_message,
    build_invalid_json_message,
)

from nova.llm.extra import (
    ChatProvider,
    Fallbackable,
    OpenAICompatProvider,
    deepseek_provider,
    qwen_provider,
    gemini_provider,
    mistral_provider,
    ollama_provider,
    estimate_tokens,
    estimate_request_tokens,
    ModelPricing,
    default_pricing,
    CostEntry,
    CostLedger,
    FallbackProvider,
    StructuredResult,
    chat_structured,
)

from nova.llm.max_engine import MaxEngineProvider
