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

**指标存在哪里**：一个进程一份 Mojo 注册表（`nova.observability.registry`），它的地址挂在 `sys` 上，
`install()` 时读一次、之后随中间件自己的配置走 —— 所以**请求路径一次 CPython 都不碰**（挂载 metrics
不会让请求多进一个 Python 帧，这条由 `tests/test_metrics_registry.mojo` 第 1 节钉住）。

两点由此而来：① 指标是**进程级**状态而不是配置：同进程两个 app 挂 metrics 会累加到同一份；②
`metrics_cache_hotpath()` 现在是空操作（早先它缓存热路径的 Python lambda），留着只为兼容。桶边界按
**文本**保存与回显：注册 `"1e-3"`，`/metrics` 里出现的就是 `le="1e-3"`。

### 默认指标清单

Nova 预置 10 个指标，按层划分：

| 指标 | 类型 | 来源 | 说明 |
|---|---|---|---|
| `nova_http_requests_total` | counter | `enable_metrics()` | 累计 HTTP 请求数 |
| `nova_http_active_connections` | gauge | `enable_metrics()` | 当前并发连接数 |
| `nova_http_request_duration_seconds` | histogram | `enable_metrics()` | 请求延迟（Prometheus 默认桶） |
| `nova_agent_turns_total` | counter | agent 引擎 | Agent 回合数 |
| `nova_agent_llm_calls_total` | counter | agent 引擎 | LLM 往返次数 |
| `nova_agent_tool_calls_total` | counter | agent 引擎 | 工具调用次数 |
| `nova_agent_fallbacks_total` | counter | agent 引擎 | 备份 LLM 端点故障切换次数 |
| `nova_agent_tokens_total` | counter | agent 引擎 | 累计 token 消耗 |
| `nova_agent_llm_duration_seconds` | histogram | agent 引擎 | LLM 往返延迟 |
| `nova_agent_tool_duration_seconds` | histogram | agent 引擎 | 工具调用延迟 |

### 运维参考资产（Grafana 面板 + Prometheus 告警）

仓库随附两件可直接落地的参考资产（`docs/observability-assets/`）：

- `nova-grafana-dashboard.json`：Grafana 默认面板（uid `nova-overview`），覆盖 HTTP 层（RPS / 活跃连接 / 延迟 p50-p99）与 Agent 层（回合 / LLM / 工具调用 / token / 故障切换 / 延迟 p95）。导入后在模板变量中选择 Prometheus 数据源即可。
- `prometheus-alerts.yml`：Prometheus 告警规则，含 6 条默认告警（HTTP 层 3 条：`NovaHighLatencyP95` / `NovaActiveConnectionsHigh` / `NovaRequestRateDrop`；Agent 层 3 条：`NovaAgentFallbackSpike` / `NovaAgentLLMLatencyP95` / `NovaAgentTokenBurst`）。阈值均为可调默认值，按自身 SLO 修改。

面板 PromQL 与告警表达式直接引用上表指标名，无需额外埋点。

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

导出成功（2xx）后只丢弃**这次发走的那部分**：留下本次快照最后一条 span 的 id，下一次读 store 时按
`native_drain_upto` 丢弃到该 id —— 同步 `export()` 走同一套交接（早先它整表清空，会把 POST 期间新
记录的 span 无声丢掉）。多个后台导出可以重叠，标记以**列表累积**而不是单槽位覆盖：先开始的导出可能
后完成，单槽位会让「已发走」的进度倒退，下一轮就会把同一批 span 再发一次（后端出现重复 span）。
store 为空时 `export_async()` 不起线程、不发请求（该路径常按请求调用，空 payload 也是一次往返）。

## 测试

`pixi run test-observability`、`pixi run test-tracing`、`pixi run test-logfile`、`pixi run test-tracestate`、`pixi run test-otlp`（11 项：payload 结构 / error status / 空 store / parent 省略 / mock collector 200 后按快照 drain / 连接失败保留 / async 后台导出 / 空 store 不发送 / 空 store 异步也不发送 / 两个重叠导出的 drain 不倒退 / 同步导出按快照 drain）。
