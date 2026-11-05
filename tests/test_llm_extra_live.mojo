"""Live vendor factories — DeepSeek / Qwen / Gemini / Mistral against real endpoints.

Why this file exists: the four keyed factories in ``nova.llm.extra``
(``deepseek_provider`` / ``qwen_provider`` / ``gemini_provider`` /
``mistral_provider``) were asserted *field by field* only — base URL, default
model, env-var name — and none had ever talked to its real endpoint. This file
closes that: when a vendor's key is present in the environment, it drives a
real chat completion through that vendor's factory defaults and asserts on the
**parsed** ``ChatResponse`` — content, model echo, token usage — plus a real
streaming call.

Skip contract: per vendor, a missing key prints ``skip:`` (lowercase — the
runner only counts the all-skipped case) and moves on. The section prints the
runner-visible ``SKIP:`` **only** when every vendor was skipped, so a machine
with one key still counts as a live run, not a skip. There is deliberately no
model discovery here (unlike the Ollama live test): the whole point is to
verify each factory's *documented default* against its vendor, so a retired
default model must fail loudly, not be routed around.

Run: pixi run mojo run -I src tests/test_llm_extra_live.mojo
"""

from std.os import getenv

from nova.llm.types import Message, ChatRequest
from nova.llm.extra import (
    OpenAICompatProvider,
    deepseek_provider,
    qwen_provider,
    gemini_provider,
    mistral_provider,
)


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def test_non_streaming_chat(
    provider: OpenAICompatProvider, vendor: String
) raises:
    """A real completion through the factory defaults: parse + usage."""
    var msgs = List[Message]()
    msgs.append(
        Message.user("Reply with exactly the word OK and nothing else.")
    )
    var request = ChatRequest(messages=msgs, max_tokens=16, stream=False)
    var resp = provider.chat(request)

    assert_true(resp.content != "", vendor + ": content must be non-empty")
    assert_true(
        resp.content.find("data:") < 0,
        vendor + ": chat() must return parsed JSON, not SSE frames",
    )
    assert_true(
        resp.model != "", vendor + ": model echo must be non-empty"
    )
    assert_true(
        resp.prompt_tokens > 0, vendor + ": prompt_tokens must be reported"
    )
    assert_true(
        resp.completion_tokens > 0,
        vendor + ": completion_tokens must be reported",
    )
    print(
        "  non-streaming: content=["
        + resp.content
        + "] model=["
        + resp.model
        + "]"
    )
    print(
        "  usage: prompt="
        + String(resp.prompt_tokens)
        + " completion="
        + String(resp.completion_tokens)
    )


def test_streaming_chat(
    provider: OpenAICompatProvider, vendor: String
) raises:
    """``chat_stream`` really streams: deltas that concatenate."""
    var msgs = List[Message]()
    msgs.append(
        Message.user("Reply with exactly the word OK and nothing else.")
    )
    var request = ChatRequest(messages=msgs, max_tokens=16, stream=True)
    var chunks = provider.chat_stream(request)

    assert_true(
        len(chunks) > 0, vendor + ": streaming must yield at least one delta"
    )
    var joined = ""
    for i in range(len(chunks)):
        joined = joined + chunks[i].content
    assert_true(
        joined != "", vendor + ": concatenated deltas must be non-empty"
    )
    print(
        "  streaming: " + String(len(chunks)) + " chunks, joined=[" + joined
        + "]"
    )


def run_vendor(
    name: String, env_var: String, provider: OpenAICompatProvider
) raises -> Bool:
    """Live-drive one vendor. False (and a lowercase ``skip:``) when unset."""
    if getenv(env_var, "") == "":
        print("  skip: " + name + " (no " + env_var + " in env)")
        return False

    print("  " + name + " (" + provider.default_model + "):")
    test_non_streaming_chat(provider, name)
    test_streaming_chat(provider, name)
    return True


def main() raises:
    var ran = List[String]()
    var skipped = List[String]()

    if run_vendor("deepseek", "DEEPSEEK_API_KEY", deepseek_provider()):
        ran.append("deepseek")
    else:
        skipped.append("deepseek")
    if run_vendor("qwen", "DASHSCOPE_API_KEY", qwen_provider()):
        ran.append("qwen")
    else:
        skipped.append("qwen")
    if run_vendor("gemini", "GEMINI_API_KEY", gemini_provider()):
        ran.append("gemini")
    else:
        skipped.append("gemini")
    if run_vendor("mistral", "MISTRAL_API_KEY", mistral_provider()):
        ran.append("mistral")
    else:
        skipped.append("mistral")

    var ran_names = ""
    for i in range(len(ran)):
        ran_names += (", " if i > 0 else "") + ran[i]
    var skipped_names = ""
    for i in range(len(skipped)):
        skipped_names += (", " if i > 0 else "") + skipped[i]

    if len(ran) == 0:
        print("SKIP: no vendor API key in env (" + skipped_names + ")")
        return

    print(
        "test_llm_extra_live: PASS (live: " + ran_names
        + "; skipped: " + skipped_names + ")"
    )
