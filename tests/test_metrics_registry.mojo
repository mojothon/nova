"""Metrics over a Mojo registry: what ``nova.observability.metrics`` claims now.

Three claims, all of the quietly-rotting kind:

1. **The request path needs no Python.**  It used to read its metric entries
   off ``sys`` and update them through cached lambdas, so mounting metrics
   put ~6-68 CPython bridge calls on every request — and none of that can
   run on a thread without the GIL (the HTTP/3 lanes).  The entries now live
   in a Mojo cell whose address travels in the middleware's config, so
   scrubbing every ``sys`` attribute the old hot path leaned on must not
   change a single count.
2. **Metrics stay process-wide.**  Two mounts in one process share one
   registry: they are accumulated state, not settings.
3. **Bucket boundaries survive as text.**  They arrive as strings and go back
   out inside ``le="…"``, so ``1e-3`` must come back as ``1e-3`` — and must
   still compare correctly, which is why the registry has its own decimal
   parser instead of Python's ``float()``.

Run with::

    pixi run mojo run -I src tests/test_metrics_registry.mojo
"""

from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject

from nova.http.http3 import _flag_load, _flag_store, _thread_join, _thread_spawn

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.agent.metrics import (
    _monotonic_ms,
    _register_agent_metrics,
    _wall_clock_ms,
    approval_prefix,
)
from nova.observability.metrics import (
    MetricsMiddleware,
    metrics_counter,
    metrics_gauge,
    metrics_histogram,
    metrics_inc,
    metrics_observe,
    metrics_render,
    metrics_reset,
)
from nova.observability.registry import (
    MetricsRegistry,
    parse_decimal,
    registry_alloc,
    registry_from_config,
    registry_global,
    registry_raw,
)
from nova.testing.check import check
from nova.testing.client import TestClient, body_text


def ok(req: NovaRequest) raises -> Response:
    """A route that does no metric work of its own."""
    return text("ok")


def counting(req: NovaRequest) raises -> Response:
    """A route that bumps a counter through the direct API."""
    metrics_inc("nova_test_direct_api")
    return text("bumped")


def _sys_without_metrics_state() raises:
    """Drop every ``sys`` attribute the request path used to lean on.

    Before this test existed, ``/hi`` through the metrics middleware read
    ``sys._nova_metrics`` plus six lambdas cached on ``sys`` (``_nova_m_ent_req``,
    ``_nova_m_obs_fast``, …).  Removing them mid-flight is what proves none of
    them is load-bearing any more: on the old path the next request would
    either raise or silently stop counting.
    """
    var sys = Python.import_module("sys")
    _ = Python.evaluate(
        "lambda s: [s.__dict__.pop(k, None) for k in list(s.__dict__) if"
        " k.startswith('_nova_m') and k != '_nova_metrics_registry']"
    )(sys)


def _has_legacy_store() raises -> Bool:
    """Whether the old Python-backed store exists at all."""
    var sys = Python.import_module("sys")
    return (
        Int(
            py=Python.evaluate("lambda s: int(hasattr(s, '_nova_metrics'))")(
                sys
            )
        )
        == 1
    )


def _request_frames(mut client: TestClient, path: String) raises -> Int:
    """Python frames created by one request through *client*.

    ``sys.settrace`` sees every Python frame entered while it is armed, which
    is precisely what the old hot path was made of.  The arithmetic that reads
    the count afterwards is Python too, so the number carries a constant
    overhead — which is why this helper is only ever used to compare an app
    against another app, never against zero.
    """
    var sys = Python.import_module("sys")
    _ = Python.evaluate(
        "lambda s: (s.__dict__.__setitem__('_nova_py_frames', []),"
        " s.settrace(lambda frame, event, arg: (s._nova_py_frames.append(1),"
        " None)[1]), None)[2]"
    )(sys)
    var resp = client.get(path)
    var seen = Int(py=Python.evaluate("lambda s: len(s._nova_py_frames)")(sys))
    _ = Python.evaluate("lambda s: s.settrace(None)")(sys)
    check(resp.status == 200, "开 tracer 期间的请求仍然 200")
    return seen


def case_metrics_adds_no_python_frames() raises:
    """Mounting metrics costs zero extra Python frames per request.

    This is the claim the rewrite is for: the old request path read its metric
    entries off ``sys`` and updated them through cached lambdas (~6-68 bridge
    calls), none of which can run on a thread that does not own the GIL — the
    HTTP/3 lanes.  Comparing against the same app without the middleware keeps
    the tripwire honest if anything else on the path changes.
    """
    metrics_reset()
    var plain = Nova()
    plain.get("/hi", ok)
    var instrumented = Nova()
    instrumented.enable_metrics("/metrics")
    instrumented.get("/hi", ok)

    var plain_client = TestClient.from_app(plain)
    var instrumented_client = TestClient.from_app(instrumented)
    var before = _request_frames(plain_client, "/hi")
    check(not _has_legacy_store(), "旧的 sys._nova_metrics 从未被创建")
    var after = _request_frames(instrumented_client, "/hi")
    check(
        after == before,
        "挂上 metrics 不多进一帧 Python（"
        + String(before)
        + " → "
        + String(after)
        + "）",
    )

    # None of the ``sys`` slots the old path leaned on exists to be leaned on.
    _sys_without_metrics_state()
    check(
        instrumented_client.get("/hi").status == 200,
        "清掉 sys 上的 Python 槽之后仍然 200",
    )
    check(instrumented_client.get("/hi").status == 200, "再来一发仍然 200")

    var body = metrics_render()
    check(
        body.find("nova_http_requests_total 3") >= 0,
        "三次请求都进了同一个 Mojo 单元（期望 3）",
    )
    check(
        body.find("nova_http_active_connections 0.0") >= 0,
        "活跃连接进出相抵（期望 0.0）",
    )


def case_two_mounts_share_one_registry() raises:
    """Metrics are process state: two installs count into the same cell."""
    metrics_reset()
    var first = Nova()
    first.enable_metrics("/metrics")
    first.get("/hi", ok)
    var second = Nova()
    second.enable_metrics("/metrics")
    second.get("/hi", ok)

    var client_first = TestClient.from_app(first)
    var client_second = TestClient.from_app(second)
    check(client_first.get("/hi").status == 200, "第一个 app 的 /hi")
    check(client_second.get("/hi").status == 200, "第二个 app 的 /hi")

    var body = metrics_render()
    check(
        body.find("nova_http_requests_total 2") >= 0,
        "两次安装共享一份注册表（期望 2，不是各算一次）",
    )


def case_direct_api_and_middleware_agree() raises:
    """The handler's ``metrics_inc`` lands next to the middleware's."""
    metrics_reset()
    metrics_counter("nova_test_direct_api", "Bumped from a route")
    var app = Nova()
    app.enable_metrics("/metrics")
    app.get("/hi", counting)

    var client = TestClient.from_app(app)
    check(client.get("/hi").status == 200, "GET /hi → 200")
    var body = metrics_render()
    check(body.find("nova_test_direct_api 1") >= 0, "处理器直接 increments")
    check(
        body.find("nova_http_requests_total 1") >= 0,
        "中间件同时计数：两条 API 是同一份状态",
    )


def case_histogram_boundaries_keep_their_text() raises:
    """Boundaries go out exactly as they came in — exponents included."""
    metrics_reset()
    var buckets = List[String]()
    buckets.append("1e-3")
    buckets.append("1E2")
    metrics_histogram("nova_test_buckets", "Boundary text round-trip", buckets)
    metrics_observe("nova_test_buckets", 0.0005)
    metrics_observe("nova_test_buckets", 50.0)

    var body = metrics_render()
    check(
        body.find('nova_test_buckets_bucket{le="1e-3"} 1') >= 0,
        "1e-3 原文出现在 le 里，且 0.0005 落在它里面",
    )
    check(
        body.find('nova_test_buckets_bucket{le="1E2"} 2') >= 0,
        "50 比 100 小，所以两个样本都进 1E2",
    )
    check(
        body.find('nova_test_buckets_bucket{le="+Inf"} 2') >= 0,
        "+Inf 永远计数",
    )
    # the exposition header lines carry the HELP/TYPE comments verbatim
    check(body.find("# HELP nova_test_buckets ") >= 0,
        "the HELP comment names the metric",
    )
    check(body.find("# TYPE nova_test_buckets histogram") >= 0,
        "the TYPE comment names the kind",
    )
    check(
        abs(parse_decimal("1e-3") - 0.001) < 1e-9,
        "parse_decimal 读指数写法",
    )
    check(
        abs(parse_decimal("-2.5e2") + 250.0) < 1e-9,
        "parse_decimal 读负号与两位指数",
    )


comptime _ThreadArg = Pointer[UInt8, MutUntrackedOrigin]


def _metrics_thread(arg: _ThreadArg) -> _ThreadArg:
    """Read [registry, gate, iterations, reader, success] from the context."""
    var ctx = arg.unsafe_bitcast[UInt64]()
    var reg = Pointer[MetricsRegistry, MutUntrackedOrigin](
        unsafe_from_address=Int(ctx[unsafe_offset=0])
    )
    while not _flag_load(Int(ctx[unsafe_offset=1])):
        pass
    try:
        for _ in range(Int(ctx[unsafe_offset=2])):
            if ctx[unsafe_offset=3] != 0:
                var snapshot = reg[].render()
                var count = _sample(snapshot, "thread_latency_count")
                check(
                    _sample(snapshot, 'thread_latency_bucket{le="+Inf"}')
                    == count,
                    "scrape observes matching histogram count and +Inf",
                )
                check(
                    _sample(snapshot, "thread_latency_sum") == count * 0.5,
                    "scrape observes matching histogram count and sum",
                )
            else:
                reg[].inc("thread_total", 1)
                reg[].gauge_add("thread_balance", 1.0)
                reg[].observe("thread_latency", 0.5)
                reg[].gauge_add("thread_balance", -1.0)
        ctx[unsafe_offset=4] = 1
    except e:
        ctx[unsafe_offset=4] = 0
    var zero = 0
    return _ThreadArg(unsafe_from_address=zero)


def _sample(body: String, name: String) raises -> Float64:
    """Read an exact sample name rather than matching a numeric prefix."""
    var prefix = name + " "
    for line in body.split("\n"):
        var text_line = String(line)
        if text_line.startswith(prefix):
            return parse_decimal(String(text_line.removeprefix(prefix)))
    raise Error("Missing sample: " + name)


def case_threads_share_registry() raises:
    """Eight writers and a scraper share a registry without Python or GIL."""
    comptime writers = 8
    comptime iterations = 10000
    var reg = registry_alloc()
    var buckets: List[String] = ["0.5", "1"]
    reg[].set_buckets("thread_latency", buckets^)
    var gate = unsafe_alloc[UInt8](1)
    gate.unsafe_write(UInt8(0))
    var contexts = List[UInt64]()
    var tids = List[UInt64]()
    try:
        for i in range(writers + 1):
            var ctx = unsafe_alloc[UInt64](5)
            ctx[unsafe_offset=0] = UInt64(Int(reg))
            ctx[unsafe_offset=1] = UInt64(Int(gate))
            ctx[unsafe_offset=2] = UInt64(iterations if i < writers else 1000)
            ctx[unsafe_offset=3] = UInt64(0 if i < writers else 1)
            ctx[unsafe_offset=4] = 0
            contexts.append(UInt64(Int(ctx)))
            tids.append(
                _thread_spawn(_metrics_thread, ctx.unsafe_bitcast[UInt8]())
            )
    except e:
        _flag_store(Int(gate), True)
        for tid in tids:
            _thread_join(tid)
        for address in contexts:
            Pointer[UInt64, MutUntrackedOrigin](
                unsafe_from_address=Int(address)
            ).unsafe_free()
        gate.unsafe_free()
        raise Error(String(e))
    _flag_store(Int(gate), True)
    for tid in tids:
        _thread_join(tid)
    var succeeded = True
    for address in contexts:
        var ctx = Pointer[UInt64, MutUntrackedOrigin](
            unsafe_from_address=Int(address)
        )
        succeeded = succeeded and ctx[unsafe_offset=4] == 1
        ctx.unsafe_free()
    gate.unsafe_free()
    check(succeeded, "all nine native threads completed their operations")
    var body = reg[].render()
    var expected = Float64(writers * iterations)
    check(
        _sample(body, "thread_total") == expected,
        "concurrent first registration and increments lose no counts",
    )
    check(
        _sample(body, "thread_balance") == 0.0,
        "concurrent gauge increments and decrements balance",
    )
    check(
        _sample(body, "thread_latency_count") == expected,
        "histogram count is exact",
    )
    check(
        _sample(body, "thread_latency_sum") == expected * 0.5,
        "histogram sum is exact",
    )
    check(
        _sample(body, 'thread_latency_bucket{le="0.5"}') == expected,
        "inclusive boundary count is exact",
    )
    check(
        _sample(body, 'thread_latency_bucket{le="1"}') == expected,
        "upper bucket count is exact",
    )
    check(
        _sample(body, 'thread_latency_bucket{le="+Inf"}') == expected,
        "infinite bucket count is exact",
    )
    reg[].reset()
    reg[].inc("after_reset", 1)
    check(
        _sample(reg[].render(), "after_reset") == 1.0,
        "registry remains usable after reset",
    )
    print("Native metrics concurrency: 8 x 10000 writes + 1000 scrapes passed")


def case_agent_metrics_register_their_seven_names() raises:
    """``_register_agent_metrics`` names every dashboard metric, and a
    second call is a no-op.

    The names are a contract with the dashboards that scrape them — a
    rename silently blanks a panel.  And the prefix check pins
    ``approval_prefix`` exactly: the HITL routing matches the string
    the *caller* imports, so a dynamic ``find`` on both sides would
    agree on any garbage — the anchor has to be spelled out.
    """
    metrics_reset()
    _register_agent_metrics()
    _register_agent_metrics()  # idempotent: must not raise or duplicate
    var body = metrics_render()
    var names = List[String]()
    names.append("nova_agent_turns_total")
    names.append("nova_agent_llm_calls_total")
    names.append("nova_agent_tool_calls_total")
    names.append("nova_agent_fallbacks_total")
    names.append("nova_agent_tokens_total")
    names.append("nova_agent_llm_duration_seconds")
    names.append("nova_agent_tool_duration_seconds")
    for i in range(len(names)):
        var n = names[i]
        check(body.find(n) >= 0, "the agent registers " + n)
        # The value line ("name 0") must appear exactly once — a second
        # registration would add a duplicate slot, not an error.
        check(
            body.find(n + " 0", body.find(n + " 0") + 1) < 0,
            n + " has exactly one slot (registration is idempotent)",
        )

    check(
        approval_prefix() == "NOVA_APPROVAL_REQUIRED:",
        "the pause prefix is spelled exactly, got " + approval_prefix(),
    )
    check(
        approval_prefix().find(":") == approval_prefix().byte_length() - 1,
        "the prefix ends with a colon (payload follows)",
    )

    # Wall timestamp is epoch milliseconds in this decade; the
    # monotonic read is boot-relative and therefore far smaller.
    var wall = _wall_clock_ms()
    check(
        1_600_000_000_000 <= wall and wall <= 1_900_000_000_000,
        "the audit timestamp is epoch milliseconds, got " + String(wall),
    )
    var mono = _monotonic_ms()
    check(mono >= 0, "the monotonic clock never goes backwards")
    check(
        mono < wall,
        "boot-relative time sits below the epoch, got "
        + String(mono)
        + " vs "
        + String(wall),
    )

    # A real lapse must show in milliseconds: seconds-as-milliseconds
    # truncates a 30ms sleep to 0.
    var py_sleep = Python.evaluate("lambda: __import__('time').sleep(0.03)")
    var ma = _monotonic_ms()
    _ = py_sleep()
    var mb = _monotonic_ms()
    check(
        mb - ma >= 20,
        "30ms of real time shows in the tool-clock, got " + String(mb - ma),
    )


def boom(req: NovaRequest) raises -> Response:
    """A route that raises — the middleware's error path must bookkeep."""
    raise Error("intentional")


def case_excluded_path_and_error_path_bookkeeping() raises:
    """``/metrics`` never counts itself, and a failing handler settles up.

    The metrics endpoint is excluded to avoid a feedback loop: scraping
    ``/metrics`` must not bump ``requests_total`` (otherwise every scrape
    inflates the very counter it reads).  And the error branch mirrors
    the success branch — a handler that raises still observes its
    latency, releases the active-connection gauge (or the gauge leaks
    one unit per failing request under load), and counts the request.
    """
    metrics_reset()
    var app = Nova()
    app.enable_metrics("/metrics")
    app.get("/hi", ok)
    app.get("/boom", boom)

    var client = TestClient.from_app(app)
    check(client.get("/hi").status == 200, "/hi 通过")
    check(
        client.get("/metrics").status == 200,
        "/metrics 端点自己可用",
    )

    var body1 = metrics_render()
    check(
        _sample(body1, "nova_http_requests_total") == 1.0,
        "/metrics 不计入 requests_total(否则每次抓取自抬)",
    )
    check(
        _sample(body1, "nova_http_active_connections") == 0.0,
        "被排除的路径也不占活跃连接",
    )

    var resp = client.get("/boom")
    check(resp.status != 200, "抛错的 handler 不会 200")

    var body2 = metrics_render()
    check(
        _sample(body2, "nova_http_requests_total") == 2.0,
        "失败的请求也计数(错误分支与成功分支对账)",
    )
    check(
        _sample(body2, "nova_http_active_connections") == 0.0,
        "失败的请求也释放活跃连接(泄漏守卫)",
    )
    check(
        _sample(body2, "nova_http_request_duration_seconds_count") == 2.0,
        "成功与失败都进延迟直方图",
    )
    metrics_reset()


def case_le_equality_type_wins_reset_and_bare_hist() raises:
    """``le`` is less-or-equal; the first type wins; re-register clears.

    Prometheus ``le`` means "less than **or equal**" — an observation
    exactly on the boundary must land in that finite bucket, and a
    strict ``<`` silently drops it.  The first registration fixes a
    metric's type (the existing entry wins), so a later ``gauge``
    registration on an inc'd name cannot rewrite its ``# TYPE`` line —
    and the counter keeps its integral rendering.  Re-registering a
    histogram clears its bucket counts (documented ``metrics_histogram``
    behavior).  And observing an *unregistered* histogram degrades to
    the lone ``+Inf`` slot rather than nothing.
    """
    metrics_reset()

    # 1. An observation exactly on the boundary counts (le, not lt).
    var buckets = List[String]()
    buckets.append("1")
    metrics_histogram("nova_test_le", "le equality", buckets)
    metrics_observe("nova_test_le", 1.0)
    var body = metrics_render()
    check(
        body.find('nova_test_le_bucket{le="1"} 1') >= 0,
        "value == bound lands in the finite bucket (le is <=)",
    )
    check(
        body.find('nova_test_le_bucket{le="+Inf"} 1') >= 0,
        "and the +Inf slot counts it too",
    )

    # 2. Re-registering clears the bucket counts.
    metrics_histogram("nova_test_le", "re-registered", buckets)
    body = metrics_render()
    check(
        body.find('nova_test_le_bucket{le="1"} 0') >= 0,
        "re-registering the histogram zeroes its bucket counts",
    )
    check(
        body.find('nova_test_le_bucket{le="+Inf"} 0') >= 0,
        "including the +Inf slot",
    )

    # 3. The existing entry wins: a later gauge registration does not
    #    rewrite a counter's type, and the value stays integral.
    metrics_inc("nova_test_kind", 5)
    metrics_gauge("nova_test_kind", "a latecomer gauge")
    body = metrics_render()
    check(
        body.count("# TYPE nova_test_kind ") == 1,
        "one metric, one TYPE line (the existing entry wins)",
    )
    check(
        body.find("# TYPE nova_test_kind counter") >= 0,
        "the first registered type is kept",
    )
    check(
        body.find("nova_test_kind 5\n") >= 0,
        "an integral counter renders without a decimal point",
    )
    check(
        body.find("nova_test_kind 5.0") < 0,
        "and never as a float",
    )

    # 4. Observing an unregistered histogram gets the lone +Inf slot.
    metrics_observe("nova_test_bare", 2.5)
    body = metrics_render()
    check(
        body.count("nova_test_bare_bucket") == 1,
        "an unregistered histogram has exactly one bucket line",
    )
    check(
        body.find('nova_test_bare_bucket{le="+Inf"} 1') >= 0,
        "the +Inf slot is the one that exists",
    )
    check(
        body.find("nova_test_bare_sum 2.5") >= 0,
        "the sum is kept",
    )
    check(
        body.find("nova_test_bare_count 1") >= 0,
        "and the count",
    )
    metrics_reset()


def case_global_registry_is_a_true_singleton() raises:
    """``registry_global`` had no direct witness.

    The middleware resolves it once per install, so the integration
    suites only ever prove that ONE resolution works.  The contract is
    the one the docstring states — "one cell per process, found through
    its address on sys" — and its failure modes are silent: a wrong
    slot write means every resolution re-allocates, and a wrong slot
    read means the pointer is rebuilt from garbage (which may or may
    not segfault, depending on where the address lands).
    """
    var a = registry_global()
    var b = registry_global()
    check(Int(a) == Int(b), "the global is a singleton: same address twice")

    # The slot carries only an integer; the round-trip must land on a
    # WORKING registry, not merely a non-crashing pointer.
    a[].inc("unit_global_singleton_ctr", 1)
    b[].inc("unit_global_singleton_ctr", 2)
    check(
        "unit_global_singleton_ctr 3" in b[].render(),
        "both handles record into the same store",
    )

    # The raw handle roundtrip: MetricsConfig carries the registry as
    # raw bytes because configs.mojo imports no nova module — the
    # bitcast pair is the only thing that makes that legal.
    var raw = registry_raw(a)
    var back = registry_from_config(raw)
    check(Int(back) == Int(a), "the raw handle roundtrips to the same cell")
    back[].inc("unit_global_singleton_ctr", 1)
    check(
        "unit_global_singleton_ctr 4" in a[].render(),
        "the rebuilt handle is live, not a copy",
    )
    print("[OK] case_global_registry_is_a_true_singleton")


def case_histogram_with_no_observations_renders_zero_inf() raises:
    """A registered histogram with zero observations renders.

    The +Inf bucket line reads ``counts[len-1]`` behind an empty
    guard; with no observation the counts list is EMPTY, so the
    ``n_counts > 0`` guard is the only thing between the renderer
    and an out-of-bounds read. The rendered text must be "0".
    """
    metrics_reset()
    var buckets = List[String]()
    buckets.append("1")
    buckets.append("2")
    metrics_histogram("nova_test_empty", "never observed", buckets)
    var body = metrics_render()
    check(
        body.find('nova_test_empty_bucket{le="+Inf"} 0') >= 0,
        "the +Inf bucket of an unobserved histogram is 0",
    )
    check(
        body.find('nova_test_empty_count 0') >= 0,
        "and the count is 0",
    )

def case_handler_serves_rendered_body() raises:
    """GET /metrics serves the rendered text as the response body.

    Kills the empty-string short-circuit flip in _string_to_bytes: inverting
    it makes a non-empty render return an empty byte list, so the endpoint
    answers 200 with an empty body while metrics_render() still looks fine
    in tests that bypass the handler.
    """
    var app = Nova()
    app.enable_metrics("/metrics")
    app.get("/hi", ok)
    var client = TestClient.from_app(app)
    metrics_reset()
    # /metrics itself is excluded from self-collection, so warm the
    # counter with a business-path request first.
    _ = client.get("/hi")
    var resp = client.get("/metrics")
    var text = body_text(resp)
    check(
        resp.status == 200 and text.byte_length() > 0,
        "/metrics serves a non-empty body: status="
        + String(resp.status) + " bytes=" + String(text.byte_length()),
    )
    check(
        text.find("nova_http_requests_total") >= 0,
        "the body carries the request counter: " + text,
    )


def main() raises:
    print("--- Metrics over a Mojo registry ---")
    case_histogram_with_no_observations_renders_zero_inf()
    case_global_registry_is_a_true_singleton()
    case_threads_share_registry()
    case_metrics_adds_no_python_frames()
    case_two_mounts_share_one_registry()
    case_direct_api_and_middleware_agree()
    case_histogram_boundaries_keep_their_text()
    case_le_equality_type_wins_reset_and_bare_hist()
    case_excluded_path_and_error_path_bookkeeping()
    case_agent_metrics_register_their_seven_names()
    case_handler_serves_rendered_body()
    print("")
    print("All metrics registry tests passed!")
