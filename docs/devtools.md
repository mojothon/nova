# DevTools 运行时自省（`nova.devtools`）

DevTools 提供两个层面的运行时自省：数据收集层（路由列表 / 请求日志 / ORM 日志 / 中间件时间线）与 HTTP 出口（`/__nova__/` HTML 面板 + `/__nova__/*` JSON 端点）。

## 快速开始

```mojo
from nova import Nova
from nova.devtools import DevTools

var app = Nova()
var dev = DevTools()

# 1) 挂载 /__nova__/* 端点（HTML 面板 + JSON）
dev.register_routes(app)

# 2) 挂请求日志中间件：自动记录 method/path/status/duration
app.add_middleware(dev.install())

# 3) 可选：ORM 查询性能分析（需要 Engine）
# dev.enable_orm_profiling(engine)

# 4) 可选：日志上限（默认 1000）
dev.set_max_logs(50)

app.run()
```

浏览器打开 `http://localhost:8080/__nova__/` 即见调试面板。

## HTTP 端点

| 端点 | 说明 |
|------|------|
| `GET /__nova__/` | 自包含 HTML 调试面板（见下节） |
| `GET /__nova__/status` | 高亮计数器：routes / request_logs / orm_logs / timelines 数量 + `orm_profiling_active` |
| `GET /__nova__/routes` | 已注册路由列表（method / path / handler / 分组） |
| `GET /__nova__/requests` | 最近请求日志（method / path / status / duration_ms / timestamp / middleware_chain） |
| `GET /__nova__/orm` | 最近 ORM 查询日志（SQL / params / duration / rows） |
| `GET /__nova__/middleware` | 中间件耗时聚合：按名 avg_ms / min_ms / max_ms / count |

## HTML 调试面板

`GET /__nova__/` 返回单文件 HTML 面板（内联 CSS/JS，无外部 CDN 依赖，离线/内网可用）：顶部四张计数卡（routes / requests / orm / timelines + ORM profiling 状态徽章），下方 Requests / Routes / ORM Queries / Middleware 四张表格。浏览器直接 fetch 上述 JSON 端点渲染，默认每 2s 自动刷新（可关），也可手动刷新。

面板面向调试环境设计，带两道防线：响应携带 `Content-Security-Policy`（仅同源 fetch 与内联 script/style，禁 object/base 外链），且所有渲染值（请求 path、SQL、params 等可被应用日志污染的内容）经前端 HTML 转义——未转义渲染等同存储型 XSS 汇点。注意 `/__nova__/*` 属调试端点，生产部署应确保其不可达（见[部署指南](deployment.md)）。

## 中间件行为

`dev.install()` 返回的请求日志中间件对每个经过的请求计时，记录 method / path / status / duration_ms / timestamp / middleware_chain，并追加一条 devtools 时间线；超过 `set_max_logs(n)` 时裁剪最旧记录。

## 共享状态机制

中间件与端点 handler 经 `sys._nova_devtools` 槽位共享同一份 Python 对象（`install()` / `register_routes()` 幂等 `_mount_state()`），中间件 append 与端点读取两端可见。未挂载状态时访问 `/__nova__/*` 端点会得到明确错误提示。

`get_middleware_stats_json()` 聚合逻辑与端点 handler 共用模块级 `_compute_mw_stats`。

**改配置要在挂载之后也生效**：`set_max_logs(n)` / `clear_logs()` / `enable_orm_profiling()` /
`disable_orm_profiling()` 改动的是中间件每次请求都要读的那份挂载状态，所以它们会重新发布该状态
（幂等 `_mount_state`），否则中间件会继续往旧列表里写（`clear_logs` 换掉列表 = 写入孤儿列表，
日志照记却不再可见）、继续用旧上限裁剪、或让 `/__nova__/status` 的 profiling 徽章停在旧值上。
只挂在实例上、从没 `install()` 过的 DevTools 不会被这些调用意外发布到 `sys` 上。

测试见 `tests/test_devtools.mojo`（17 组，run_tests.sh 节 41/68）。
