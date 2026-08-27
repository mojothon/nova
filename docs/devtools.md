# DevTools 运行时自省（`nova.devtools`）

DevTools 提供两个层面的运行时自省：数据收集层（路由列表 / 请求日志 / ORM 日志 / 中间件时间线）与 HTTP 出口（`/__nova__/*` JSON 端点）。

## 快速开始

```mojo
from nova import Nova
from nova.devtools import DevTools

var app = Nova()
var dev = DevTools()

# 1) 挂载 /__nova__/* JSON 端点
dev.register_routes(app)

# 2) 挂请求日志中间件：自动记录 method/path/status/duration
app.add_middleware(dev.install())

# 3) 可选：ORM 查询性能分析（需要 Engine）
# dev.enable_orm_profiling(engine)

# 4) 可选：日志上限（默认 256）
dev.set_max_logs(50)

app.run()
```

## HTTP 端点

| 端点 | 说明 |
|------|------|
| `GET /__nova__/status` | 高亮计数器：routes / request_logs / orm_logs / timelines 数量 + `orm_profiling_active` |
| `GET /__nova__/routes` | 已注册路由列表（method / path / handler / 分组） |
| `GET /__nova__/requests` | 最近请求日志（method / path / status / duration_ms / timestamp / middleware_chain） |
| `GET /__nova__/orm` | 最近 ORM 查询日志（SQL / params / duration / rows） |
| `GET /__nova__/middleware` | 中间件耗时聚合：按名 avg_ms / min_ms / max_ms / count |

## 中间件行为

`dev.install()` 返回的请求日志中间件对每个经过的请求计时，记录 method / path / status / duration_ms / timestamp / middleware_chain，并追加一条 devtools 时间线；超过 `set_max_logs(n)` 时裁剪最旧记录。

## 共享状态机制

中间件与端点 handler 经 `sys._nova_devtools` 槽位共享同一份 Python 对象（`install()` / `register_routes()` 幂等 `_mount_state()`），中间件 append 与端点读取两端可见。未挂载状态时访问 `/__nova__/*` 端点会得到明确错误提示。

`get_middleware_stats_json()` 聚合逻辑与端点 handler 共用模块级 `_compute_mw_stats`。测试见 `tests/test_devtools.mojo`（15 组，run_tests.sh 节 68）。
