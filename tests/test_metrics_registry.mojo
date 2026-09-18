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
from std.python import Python, PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import text
from nova.observability.metrics import (
    MetricsMiddleware,
    metrics_counter,
    metrics_histogram,
    metrics_inc,
    metrics_observe,
    metrics_render,
    metrics_reset,
)
from nova.observability.registry import parse_decimal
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
        "lambda s: [s.__dict__.pop(k, None) for k in list(s.__dict__) if k.startswith('_nova_m') and k != '_nova_metrics_registry']"
    )(sys)


def _has_legacy_store() raises -> Bool:
    """Whether the old Python-backed store exists at all."""
    var sys = Python.import_module("sys")
    return Int(
        py=Python.evaluate("lambda s: int(hasattr(s, '_nova_metrics'))")(sys)
    ) == 1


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
        " s.settrace(lambda frame, event, arg: (s._nova_py_frames.append(1), None)[1]),"
        " None)[2]"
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
    check(instrumented_client.get("/hi").status == 200, "清掉 sys 上的 Python 槽之后仍然 200")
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
        body.find("nova_test_buckets_bucket{le=\"1e-3\"} 1") >= 0,
        "1e-3 原文出现在 le 里，且 0.0005 落在它里面",
    )
    check(
        body.find("nova_test_buckets_bucket{le=\"1E2\"} 2") >= 0,
        "50 比 100 小，所以两个样本都进 1E2",
    )
    check(
        body.find("nova_test_buckets_bucket{le=\"+Inf\"} 2") >= 0,
        "+Inf 永远计数",
    )
    check(
        abs(parse_decimal("1e-3") - 0.001) < 1e-9,
        "parse_decimal 读指数写法",
    )
    check(
        abs(parse_decimal("-2.5e2") + 250.0) < 1e-9,
        "parse_decimal 读负号与两位指数",
    )




def main() raises:
    print("--- Metrics over a Mojo registry ---")
    case_metrics_adds_no_python_frames()
    case_two_mounts_share_one_registry()
    case_direct_api_and_middleware_agree()
    case_histogram_boundaries_keep_their_text()
    print("")
    print("All metrics registry tests passed!")
