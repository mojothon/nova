# 可观测性 (Observability)

Nova 提供开箱即用的生产可观测性，镜像 Spring Boot Actuator + Micrometer 模式：Prometheus 兼容指标、健康检查、结构化日志、W3C 分布式追踪与零 SDK 的 OTLP 导出。

## 快速接入

`Nova` facade 一条语句同时挂载 metrics 与健康检查：

```mojo
var app = Nova()

# Prometheus 指标：GET /metrics（MetricsMiddleware 自动采集请求指标）
app.enable_metrics()

# 健康检查：GET /health（liveness）+ GET /ready（readiness）
app.health()

# 临时结构化日志
from nova.observability.logger import log_info
log_info("app booted")
```

## Metrics（Prometheus 兼容）

`nova.observability.metrics` 提供三类基本指标与文本导出：

- 计数器：`metrics_counter(name, help)` / `metrics_inc(name)`
- 仪表：`metrics_gauge(name, help)` / `metrics_set(name, value)` / `metrics_gauge_add(name, delta)`
- 直方图：`metrics_histogram(name, buckets)` / `metrics_observe(name, value)`
- 导出与重置：`metrics_render()`（Prometheus 文本格式）/ `metrics_reset()`

```mojo
from nova.observability.metrics import metrics_counter, metrics_inc

metrics_counter("http_requests_total", "Total HTTP requests")
metrics_inc("http_requests_total")
```

`MetricsMiddleware` 由 `app.enable_metrics()` 自动挂载，采集请求级指标。

## Health（liveness / readiness）

`nova.observability.health` 提供独立的存活与就绪端点：

- `liveness_handler` / `readiness_handler`：两个端点处理器（默认挂到 `/health` 与 `/ready`）
- `health_register(name, fn)`：注册自定义检查（`fn() raises -> Bool`）
- `health_register_from_bool(name, ok)`：直接注册静态布尔
- 查询类：`health_clear` / `health_check_count` / `health_has_check`
- 聚合输出：`health_status_json()` / `health_ready_json()`

```mojo
from nova.observability.health import health_register

def db_ok() raises -> Bool:
    return engine.ping()

health_register("database", db_ok)
```

## 结构化日志（NDJSON + W3C TraceContext）

`nova.observability.logger`：`log_json` / `log_debug` / `log_info` / `log_warn` / `log_error`，`log_configure_file` 轮转落盘，`LoggerConfig` 全局配置。

`nova.observability.trace`：`TraceContext` / `TraceState` / `TraceStateEntry`；`trace_parse_traceparent` / `trace_build_traceparent` / `trace_parse_tracestate` / `trace_build_tracestate`；span 生命周期 `trace_span_start` / `trace_span_end`；导出 `trace_export_ndjson` / `trace_reset`。`TraceMiddleware` 自动解析并透传 W3C `traceparent` + `tracestate` 请求头。

### Trace 采样策略

`nova.observability.sampler.TraceSampler` 提供零 SDK 采样策略，对齐 OpenTelemetry 的 `AlwaysOnSampler` / `AlwaysOffSampler` / `TraceIdRatioBasedSampler`：

```mojo
from nova.observability import TraceMiddleware, TraceSampler
from nova.observability.sampler import sampler_from_env

# 记录约 25% 的请求
var tm = TraceMiddleware(
    service_name="payments",
    sampler=TraceSampler("ratio", 0.25),
)
app.add_middleware(tm.install())

# 或从环境变量读取（NOVA_TRACE_SAMPLER / NOVA_TRACE_SAMPLER_ARG）
var tm2 = TraceMiddleware(sampler=sampler_from_env())
```

策略语义：

- `always`（默认）记录每个请求；`never` 全部丢弃；`ratio` 按 trace id 高 8 字节确定性采样——同 trace 在各服务得到一致决策，且相同 trace id 多次判定结果稳定。
- 携带有效入站 `traceparent` 的请求继承父决策：父已采样则强制采样（保持 trace 完整），父未采样不再补采。
- 未采样请求不记录 HTTP root span，但仍注入 `sampled=0` 的 `traceparent`（保留原 trace id）并回显 `tracestate`，下游可见该段未采样。

环境变量：

- `NOVA_TRACE_SAMPLER`（`always` / `never` / `ratio`，默认 `always`）
- `NOVA_TRACE_SAMPLER_ARG`（`ratio` 策略的采样率 `0.0`–`1.0`，默认 `1.0`）

## OTLP/HTTP 导出（零 SDK）

`nova.observability.otlp` 将内存 span store 序列化为标准 OTLP/HTTP+JSON `ExportTraceServiceRequest`，发送到任意标准 collector（OpenTelemetry Collector / Grafana Tempo / Jaeger v2）。依赖仅 Python 标准库（base64 / json / urllib）。

```mojo
from nova.observability.otlp import OtlpExporter, otlp_export_now

# 显式构造
var exporter = OtlpExporter(
    endpoint="http://localhost:4318/v1/traces",
    service_name="my-service",
)
exporter.export()        # 同步导出：2xx 后清空 store，失败保留可重试
exporter.export_async()  # 后台守护线程导出，不阻塞请求线程

# 环境变量默认配置
otlp_export_now()
```

环境变量：

- `NOVA_OTLP_ENDPOINT`（默认 `http://localhost:4318/v1/traces`）
- `NOVA_OTLP_SERVICE_NAME`（默认 `nova`）
- `NOVA_OTLP_TIMEOUT_S`（默认 5）

编码要点：`traceId` / `spanId` / `parentSpanId` 为 base64 字节；time 字段为字符串纳秒；`kind=2`（SERVER）；`status.code` 1=OK / 2=ERROR；未闭合 span 导出时以当前时间闭合。

## 测试

`pixi run test-observability`、`pixi run test-tracing`、`pixi run test-logfile`、`pixi run test-tracestate`、`pixi run test-otlp`（8 项：payload 结构 / error status / 空 store / parent 省略 / mock collector 200 并清空 / 连接失败保留 / async 后台导出 / 空 store 不发送）。
