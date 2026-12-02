"""LLM Provider abstraction — unified interface for OpenAI / Anthropic / etc.

Both built-in providers talk to their APIs natively with Flare's
``HttpClient`` (no third-party Python SDK — ``openai`` and Anthropic
wire formats are mapped by hand).  Streaming results are wrapped as
``SseChannel`` events for seamless Nova HTTP integration.

This package facade re-exports every symbol the old flat
``nova.llm.provider`` module exposed, including the private SSE
parsers that tests import directly (``_parse_openai_sse``), so
downstream imports are untouched by the architecture-debt #4 split
into ``wire`` / ``sse`` / ``openai`` / ``anthropic``.
"""

from nova.llm.provider.openai import (
    OpenAIProvider,
    chat_simple,
    chat_simple_stream,
)
from nova.llm.provider.anthropic import AnthropicProvider
from nova.llm.provider.sse import (
    ContentDeltaSseSource,
    AnthropicContentDeltaSseSource,
    _parse_openai_sse,
    _parse_anthropic_sse,
    _sse_data_payload,
    _tool_acc_new,
    _tool_acc_merge,
    _tool_acc_serialize,
    _extract_anthropic_usage,
    _usage_wire,
    _anthropic_delta_text,
)
from nova.llm.provider.wire import (
    _json_escape,
    _str_to_bytes,
)
