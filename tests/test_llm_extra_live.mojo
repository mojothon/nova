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
from std.time import sleep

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
    name: String, prefix: String, var provider: OpenAICompatProvider
) raises -> Bool:
    """Live-drive one vendor. False (and a lowercase ``skip:``) when unset.

    ``prefix`` is the env-var stem: ``DEEPSEEK`` ⇒ key from ``DEEPSEEK_API_KEY``,
    with two optional overrides for private deployments — ``<prefix>_BASE_URL``
    replaces the factory's base URL (e.g. an enterprise MaaS workspace that
    speaks the DashScope-compatible protocol behind a different host) and
    ``<prefix>_MODEL`` replaces the factory's default model (marketplace
    workspaces sell different model IDs than the vendor's public API).  When
    a base override is in play the test says so: what it then proves is the
    OpenAI-compatible protocol path, not the factory's default URL.

    ``AccessDenied.Unpurchased`` is a skip, not a failure: the endpoint is
    explicitly saying "key accepted, model not purchased in this workspace" —
    an entitlement problem on the account, not a bug in the provider.  Any
    other error (including 401, which would mean the key never reached the
    wire) propagates and turns the section red.

    Transient upstream errors (HTTP 502/503 — reseller gateways with a shared
    account pool exhaust and flap under load) get exactly **one** retry after
    a 15 s backoff, then fail loudly like anything else. Without this, every
    full-suite run is a coin flip on a flaky gateway; with it, a genuinely
    broken endpoint still fails on both attempts. Real provider bugs (4xx,
    malformed streams) never retry.
    """
    if getenv(prefix + "_API_KEY", "") == "":
        print("  skip: " + name + " (no " + prefix + "_API_KEY in env)")
        return False

    var url_note = ""
    var base = getenv(prefix + "_BASE_URL", "")
    if base != "":
        provider = OpenAICompatProvider(
            base_url=base,
            default_model=provider.default_model,
            env_var=prefix + "_API_KEY",
        )
        url_note = " [custom base_url: " + base + "]"
    var model = getenv(prefix + "_MODEL", "")
    if model != "":
        provider.default_model = model

    print(
        "  " + name + " (" + provider.default_model + "):" + url_note
    )
    var attempt = 0
    while True:
        try:
            test_non_streaming_chat(provider, name)
            test_streaming_chat(provider, name)
            break
        except e:
            if String(e).find("Unpurchased") >= 0:
                print(
                    "  skip: " + name
                    + " (key accepted, model not purchased on this account:"
                    + " enable one in the vendor console and re-run)"
                )
                return False
            var msg = String(e)
            var transient = (
                msg.find("HTTP 502") >= 0
                or msg.find("HTTP 503") >= 0
                or msg.find("temporarily unavailable") >= 0
                or msg.find("accounts exhausted") >= 0
            )
            if transient and attempt == 0:
                attempt += 1
                print(
                    "  " + name + ": transient upstream error"
                    + " — retrying once after 15 s"
                )
                sleep(15)
                continue
            raise

    return True


def main() raises:
    var ran = List[String]()
    var skipped = List[String]()

    if run_vendor("deepseek", "DEEPSEEK", deepseek_provider()):
        ran.append("deepseek")
    else:
        skipped.append("deepseek")
    if run_vendor("qwen", "DASHSCOPE", qwen_provider()):
        ran.append("qwen")
    else:
        skipped.append("qwen")
    if run_vendor("gemini", "GEMINI", gemini_provider()):
        ran.append("gemini")
    else:
        skipped.append("gemini")
    if run_vendor("mistral", "MISTRAL", mistral_provider()):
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
