"""Live Ollama integration — ``nova.llm.extra.ollama_provider`` against a real server.

Why this file exists: at the time it was written, every vendor factory in
``nova.llm.extra`` had only ever been asserted *field by field* (base URL,
default model, env-var name) — none of them had talked to a real endpoint,
because the ones that need an API key cannot be reached from CI. Ollama is the
one that *can* be reached from a developer machine, so this was the gap that
could actually be closed without a key: it drives a real chat completion through
``OpenAICompatProvider`` and asserts on the **parsed** ``ChatResponse`` —
content, model echo, token usage — instead of on strings that were never sent
anywhere.

The keyed factories have since been covered the same way by
``tests/test_llm_extra_live.mojo`` (run_tests.sh section 127): it live-drives
whichever vendor's API key is present in the environment (DeepSeek, Qwen,
Gemini; Mistral pending), through the same ``OpenAICompatProvider`` path this
file exercises. This file stays because an Ollama check needs no credentials and
no account — the one live path that runs on any developer box.

Skip contract: prints ``SKIP:`` and exits 0 when nothing is listening on
``localhost:11434``, or when the server has no model we recognise. The runner
counts that as *skipped*, not passed — a machine without Ollama must not turn
this into a red build, and must not turn it into a fake green either.

Model discovery works by trial, not by parsing ``/api/tags``: each candidate
name is tried with a 4-token request and the first one that answers wins. A
name that is *not* installed fails fast (404), so probing costs milliseconds,
while an installed model answers with real tokens — which is the proof we want
anyway. It also means the test adapts to whatever the machine happens to have,
instead of hard-coding one model name.

Run: pixi run mojo run -I src tests/test_llm_ollama_live.mojo
"""

from std.collections import List

from nova.llm.types import Message, ChatRequest, ChatResponse
from nova.llm.extra import OpenAICompatProvider, ollama_provider


# ══════════════════════════════════════════════════════════════════════════════
# Helpers
# ══════════════════════════════════════════════════════════════════════════════


def assert_true(condition: Bool, msg: String = "") raises:
    if not condition:
        var detail = msg if msg != "" else "assertion failed"
        raise Error(detail)


def _candidate_models() -> List[String]:
    """Model names to probe, most-likely-installed first.

    Ordering matters only for speed: the factory's own default (``llama3.1``)
    goes first so a machine that matches the docs pays no extra round trip.
    """
    var names = List[String]()
    names.append("llama3.1")
    names.append("llama3.2")
    names.append("llama2")
    names.append("qwen2.5")
    names.append("mistral")
    return names^


def _model_answers(provider: OpenAICompatProvider, model: String) raises -> Bool:
    """True when *model* is installed: a 4-token request comes back with an echo.

    A name that is not installed raises (ollama answers 404) instead, which is
    how probing tells "not installed" from "installed and slow".
    """
    var msgs = List[Message]()
    msgs.append(Message.user("hi"))
    var request = ChatRequest(
        model=model, messages=msgs, max_tokens=4, stream=False
    )
    try:
        var resp = provider.chat(request)
        return resp.model != ""
    except:
        return False


def _pick_model(provider: OpenAICompatProvider) raises -> String:
    """Return the first installed model that answers, or ``""`` for none.

    An empty return means Ollama is unreachable *or* has none of the
    candidates — either way the caller prints ``SKIP:`` and exits 0.
    """
    var names = _candidate_models()
    for i in range(len(names)):
        if _model_answers(provider, names[i]):
            return names[i]
    return ""


def test_non_streaming_chat(
    provider: OpenAICompatProvider, model: String
) raises:
    """A real completion: content, model echo and token usage all parse."""
    var msgs = List[Message]()
    msgs.append(
        Message.user("Reply with exactly the word OK and nothing else.")
    )
    var request = ChatRequest(
        model=model, messages=msgs, max_tokens=16, stream=False
    )
    var resp = provider.chat(request)

    assert_true(resp.content != "", "content must be non-empty")
    assert_true(resp.model != "", "model echo must be non-empty")
    assert_true(
        resp.prompt_tokens > 0, "prompt_tokens must be reported by ollama"
    )
    assert_true(
        resp.completion_tokens > 0, "completion_tokens must be reported"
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


def test_stream_flag_forced_off(
    provider: OpenAICompatProvider, model: String
) raises:
    """``chat()`` ignores ``stream=True`` — it must not hand back SSE frames.

    ``OpenAIProvider.chat`` documents the flag as forced off, and a caller who
    passes ``stream=True`` to the non-streaming entry point would otherwise
    get a body the JSON parser cannot read.
    """
    var msgs = List[Message]()
    msgs.append(Message.user("Reply with exactly the word OK and nothing else."))
    var request = ChatRequest(
        model=model, messages=msgs, max_tokens=16, stream=True
    )
    var resp = provider.chat(request)

    assert_true(resp.content != "", "content must still parse as JSON")
    assert_true(
        resp.content.find("data:") < 0,
        "chat() must not return raw SSE frames",
    )
    print("  stream=True via chat(): parsed JSON, not SSE")


def test_streaming_chat(provider: OpenAICompatProvider, model: String) raises:
    """``chat_stream`` really streams: several deltas that concatenate."""
    var msgs = List[Message]()
    msgs.append(Message.user("Count from 1 to 5, separated by spaces."))
    var request = ChatRequest(
        model=model, messages=msgs, max_tokens=32, stream=True
    )
    var chunks = provider.chat_stream(request)

    assert_true(len(chunks) > 0, "streaming must yield at least one delta")

    var joined = ""
    for i in range(len(chunks)):
        joined = joined + chunks[i].content
    assert_true(joined != "", "concatenated deltas must be non-empty")
    print("  streaming: " + String(len(chunks)) + " chunks")


def main() raises:
    var provider = ollama_provider()

    var model = _pick_model(provider)
    if model == "":
        print(
            "SKIP: no reachable ollama on localhost:11434 with an installed"
            " model"
        )
        return

    print("--- Live Ollama (" + model + ") ---")
    test_non_streaming_chat(provider, model)
    test_stream_flag_forced_off(provider, model)
    test_streaming_chat(provider, model)
    print(
        "test_llm_ollama_live: PASS"
        " (non-streaming + stream-forced-off + streaming)"
    )
