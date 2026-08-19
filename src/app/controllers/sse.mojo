"""SSE demo controllers — showcase server-sent events in Nova.

Routes:
- ``GET /api/v1/sse/typing`` — LLM-style typing effect
- ``GET /api/v1/sse/metrics`` — bounded metrics stream
- ``GET /api/v1/sse/clock`` — named events (clock ticks)
"""

from flare.http import Response
from flare.http.sse import SseChannel, SseEvent, stream_sse_response
from nova.core.request import NovaRequest
from nova.http.responses import json
from nova.http.sse import simulate_llm_tokens


def typing_demo(req: NovaRequest) raises -> Response:
    """Simulate an LLM streaming response via SSE.

    Splits a demo text into token-sized chunks and sends each as
    a separate ``SseEvent``. The client sees a typing effect —
    perfect for demonstrating LLM integration patterns.

    To try it (browser console):

        var es = new EventSource("/api/v1/sse/typing");
        es.onmessage = (e) => console.log(e.data);
        es.addEventListener("done", (e) => console.log("DONE:", e.data));
    """
    var ch = SseChannel()

    # Demo text simulating LLM output
    var text = String(
        "Nova is a high-performance web framework written in Mojo. "
        + "It delivers FastAPI-style ergonomics with C-level throughput — "
        + "benchmarking at 23,000+ requests per second on a single process. "
        + "Built on Flare's epoll reactor, Nova supports REST APIs, "
        + "WebSockets, Server-Sent Events, and file uploads out of the box."
    )

    var tokens = simulate_llm_tokens(text)
    for i in range(len(tokens)):
        var token = tokens[i]
        ch.push(SseEvent.message(token))

    # Send a named "done" event to signal completion
    ch.push(SseEvent.named("done", '{"status": "complete", "tokens": '
        + String(len(tokens)) + '}'))
    ch.close()

    return stream_sse_response(ch^)


def metrics_demo(req: NovaRequest) raises -> Response:
    """Stream a bounded set of server metrics every second (5 samples).

    Returns exactly 5 events with simulated metrics data, then closes.

    Client usage:

        var es = new EventSource("/api/v1/sse/metrics");
        es.onmessage = (e) => {
            var m = JSON.parse(e.data);
            console.log("QPS:", m.qps, "Memory:", m.memory_mb);
        };
    """
    var ch = SseChannel()

    var sample_data = List[String]()
    sample_data.append('{"qps": 11661, "memory_mb": 42.3, "uptime_s": 10}')
    sample_data.append('{"qps": 12500, "memory_mb": 43.1, "uptime_s": 20}')
    sample_data.append('{"qps": 11980, "memory_mb": 44.5, "uptime_s": 30}')
    sample_data.append('{"qps": 13100, "memory_mb": 45.2, "uptime_s": 40}')
    sample_data.append('{"qps": 12840, "memory_mb": 46.0, "uptime_s": 50}')

    for i in range(len(sample_data)):
        ch.push(SseEvent.message(sample_data[i]))

    ch.push(SseEvent.named(
        "summary",
        '{"avg_qps": 12616, "peak_memory_mb": 46.0}',
    ))
    ch.close()

    return stream_sse_response(ch^)


def clock_demo(req: NovaRequest) raises -> Response:
    """Stream named clock-tick events (demonstrates ``event:`` field).

    Sends 3 ticks as named events ("tick", "tock", "tick") then closes.
    Demonstrates the named-event SSE pattern for heterogeneous streams.

    Client usage:

        var es = new EventSource("/api/v1/sse/clock");
        es.addEventListener("tick", (e) => console.log("TICK:", e.data));
        es.addEventListener("tock", (e) => console.log("TOCK:", e.data));
        es.addEventListener("done", (e) => console.log("DONE"));
    """
    var ch = SseChannel()

    # Tick-tock sequence
    ch.push(SseEvent.named("tick", "1"))
    ch.push(SseEvent.named("tock", "2"))
    ch.push(SseEvent.named("tick", "3"))
    ch.push(SseEvent.named("done", '{"ticks": 3}'))
    ch.close()

    return stream_sse_response(ch^)
