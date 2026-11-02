"""Agent engine — module-level metrics and timestamp helpers.

Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).
Contains the four module-level free functions that originally lived at
the top of ``agent.mojo``: the HITL approval prefix, the two
millisecond-timestamp helpers and the idempotent metric registration.

Imported by ``agent.mojo`` (which re-exports ``approval_prefix``) and by
the engine submodules (``engine_tools`` / ``engine_loop``).
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.observability.metrics import (
    metrics_counter,
    metrics_histogram,
)


# Human-in-the-loop: when an approval resolver answers "wait", the engine
# pauses and raises ``Error(approval_prefix() + <tool-call JSON>)`` so the
# caller (e.g. the HTTP layer) can route the pending tool call to a human.


def approval_prefix() -> String:
    """Prefix marking a human-in-the-loop pause payload in ``Error`` text.

    The payload after the prefix is a JSON object ``{name, arguments,
    id}`` describing the tool call that paused the run.
    """
    return "NOVA_APPROVAL_REQUIRED:"


def _wall_clock_ms() raises -> Int:
    """Epoch milliseconds (wall clock) via Python's ``time`` module.

    Used for audit timestamps; the audit trail timestamps every tool call
    even when the agent is later rebuilt per-request.
    """
    var t = Float64(py=Python.float(Python.import_module("time").time()))
    return Int(t * 1000.0)


def _register_agent_metrics() raises:
    """Register the agent's built-in metrics (idempotent).

    Called on every instrumented entry point; ``metrics_counter`` /
    ``metrics_histogram`` are no-ops once the name exists, so this is
    cheap enough to call unconditionally.
    """
    metrics_counter(
        "nova_agent_turns_total", "Agent loop turns executed."
    )
    metrics_counter(
        "nova_agent_llm_calls_total", "LLM round trips issued by the agent."
    )
    metrics_counter(
        "nova_agent_tool_calls_total", "Tool invocations issued by the agent."
    )
    metrics_counter(
        "nova_agent_fallbacks_total", "Failover to the backup LLM endpoint."
    )
    metrics_counter(
        "nova_agent_tokens_total", "Tokens consumed by the agent across LLM calls."
    )
    metrics_histogram(
        "nova_agent_llm_duration_seconds", "LLM round-trip latency.", List[String]()
    )
    metrics_histogram(
        "nova_agent_tool_duration_seconds", "Tool-call latency.", List[String]()
    )


def _monotonic_ms() raises -> Int:
    """Monotonic milliseconds for tool-call duration measurement.

    Unlike the wall clock, ``time.monotonic`` is immune to NTP/clock
    adjustments, so durations stay meaningful across a long agent run.
    """
    var t = Float64(py=Python.float(Python.import_module("time").monotonic()))
    return Int(t * 1000.0)
