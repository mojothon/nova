1. 响应模型自动序列化（Response Model）[已完成]

这是当前最大的 DX 缺口。FastAPI 的 response_model 让开发者只需返回 Pydantic model/struct，框架自动序列化为 JSON；Gin 有 c.JSON() 绑定 struct tag。Nova 目前需要手动拼接 JSON 字符串。应该实现 json_response[T](model: T) -> Response，通过 comptime reflect 遍历 struct 字段自动生成 JSON，同时支持 NovaModel 到 dict 的转换。参考：FastAPI response_model、Gin c.JSON()。

2. 内置 TestClient[已完成]

没有测试客户端意味着 CI 中 API 集成测试必须启动真实服务器进程（目前是 Python 脚本启停 nova 二进制 + HTTP 请求）。应该实现 TestClient(Nova)，复用 NovaAppHandler.serve() 路径，绕过 TCP 直接构造 Request → 拿到 Response。这是 FastAPI/Starlette 和 Express 的标配能力。参考：Starlette TestClient、Flare testing/fork_server.mojo（已有 fork-server 模式可复用）。

3. 全局异常处理体系（Error Handler）[已完成]

目前只有 Pipeline 中的 Recovery 中间件概念，没有统一的异常 → HTTP 状态码映射。应该支持 app.add_exception_handler(SomeError, handler) 注册自定义异常处理器，类似 FastAPI 的 @app.exception_handler() 和 Express 的 error-handling middleware。需要在 Nova struct 上维护 exception_handlers 注册表，在 Pipeline 中 catch 后查表分发。

4. 请求生命周期钩子（Lifecycle Hooks）[已完成]

FastAPI/Starlette 支持 before_request / after_request 事件；Express 有 app.use() 的前置/后置语义；Gin 有中间件的 c.Next() 前后钩子。Nova 目前只有全局中间件，建议在 Nova 上增加 on_startup / on_shutdown 事件（如 FastAPI 的 lifespan），以及 before_request / after_request 钩子。Flare 已有 HttpServer.drain() 用于优雅关闭，可以在此基础上封装。

5. 请求级别的 DI 作用域覆盖[已完成]

当前 DIContainer 只支持全局注册（seeded dict 在 NovaRequest._di_scope 中），但无法在请求中间件中按需覆盖。应该支持 request.di.override(SomeService, mock_instance) 模式，类似 FastAPI 的 app.dependency_overrides。这对单元测试至关重要。

第二梯队：生产就绪能力（中等优先级）
6. 内置中间件库[已完成]

README 声称有 Recovery/Logger/Timing/CORS/Auth 内置中间件，但源码中只有 Pipeline 框架 + MiddlewareHandler 包装器。需要将这些中间件实现在 src/nova/middlewares/ 下：

CORSMiddleware（参考 Express cors）
LoggerMiddleware（结构化日志，参考 Gin Logger()）
RecoveryMiddleware（panic recover → 500，参考 Gin Recovery()）
CompressionMiddleware（gzip/brotli，参考 Express compression）
RateLimitMiddleware（参考 Express express-rate-limit）
RequestIDMiddleware（X-Request-ID 追踪，参考 FastAPI）
7. 数据库连接池

当前 SQLiteDriver 和 PostgresDriver 都是单连接模式。生产环境必须支持连接池。由于 Mojo 1.0b2 的泛型限制，可以通过 Python interop 封装 sqlite3 的连接池逻辑，或为 PostgreSQL 使用 psycopg2.pool。参考：SQLAlchemy QueuePool、GORM 连接池。

8. MySQL 驱动实现

DatabaseDriver trait 已定义了完整契约，PostgresDriver 提供了 ? → %s 转换的参考实现。MySQL 驱动类似地基于 Python mysql-connector-python 或 pymysql interop，将 ? 转换为 %s，实现 begin/commit/rollback。工作量较小，主要是 SQL 方言适配。参考：GORM MySQL driver。

9. ORM 异步支持[完成:0.5.0 已落地,见下方说明]

当前所有 ORM 操作都是同步的（通过 Python sqlite3/psycopg2 阻塞调用）。在高并发场景下，这会阻塞 Flare 的 event loop。应该为 PostgreSQL 提供异步路径（通过 Python asyncpg interop），并在 Engine 上提供 async_save/async_find_all 等方法。参考：SQLAlchemy 2.0 asyncio、Encore。

**2026-08-28 修正记录**：本条实际在 **0.5.0** 已落地（commit eea35aa）——`src/nova/orm/async_engine.mojo` 导出 `AsyncEngine`（基于 Python asyncpg 的异步 PostgreSQL 引擎，独立后台 asyncio 事件循环 + 真 asyncpg 连接池，占位符翻译 `?` → `$1 $2`，提供 `execute`/`fetch`/`raw_sql`/事务与连接管理）；导出 `nova.orm.AsyncEngine`；测试 `tests/test_async_orm.mojo`（无 asyncpg 或无可达 PostgreSQL 时自动跳过，run_tests.sh 节 57）；文档 `docs/orm.md`「异步 ORM（AsyncEngine）」段。早前标 "passed, 暂时不实现" 的记录已过时，第四优先段同步更正。

10. 请求体大小限制

Express 的 body-parser 有 limit 选项防止内存溢出，Starlette 也有 max_request_size。Nova 当前从 Flare 底层读取请求体时不限制大小，攻击者可以发送超大 body 耗尽内存。应该在 NovaRequest 解析 body 时增加 max_body_size 参数。

11. 内容协商（Content Negotiation）

根据 Accept 请求头自动选择响应格式（JSON vs HTML vs plain text）。Gin 有 c.NegotiateFormat()，Express 有 res.format()。Nova 目前硬编码返回格式，应该在 Response 构建器上增加 content-negotiation 逻辑。

第三梯队：生态与运维能力（后续规划）
12. 静态文件服务

Nova 目前完全无法 serve 静态文件（HTML/CSS/JS/图片）。应该基于 Flare 的 serve_static 能力（Flare 文档中提到了 HttpServer.serve_static 和 precompute_response），封装为 app.mount("/static", StaticFiles("public/"))。参考：Starlette StaticFiles、Express express.static()。

13. 模板引擎集成

Web 应用需要服务端渲染能力。可以通过 Python interop 集成 Jinja2，封装 TemplateResponse("index.html", context)。参考：FastAPI Jinja2Templates、Express ejs。

14. HTTPS/TLS 支持[已完成]

Flare 底层已有完整的 TLS 实现（flare/tls/ 模块），但 Nova 的 _serve() 没有暴露 TLS 配置参数。应该在 Nova.run() 上增加 ssl_certfile / ssl_keyfile 参数，透传至 Flare 的 TLS acceptor。参考：FastAPI uvicorn.run(ssl_keyfile=...)。

2026-08-18 完成：Nova.run(ssl_certfile=..., ssl_keyfile=...) 全参数生效（二者必须同时设置），新增 src/nova/http/tls_server.mojo（serve_tls：TlsAcceptor 阻塞握手 + TlsStream 借位包装 owns_ctx=False + 复用 Flare 同款 _parse_http_request_bytes / serialize_response_into，wire 级与普通 HTTP 一致；HTTP/1.1 keep-alive；ALPN 仅广告 http/1.1）。配套 Flare 小改动：TcpStream.raw_fd()、TlsStream owns_ctx 参数、TlsAcceptor.ctx_addr()。端到端测试 section 53（tests/https_server.mojo + tests/test_https.py，自签证书 + Python http.client/ssl，12 项断言：GET/JSON/POST/404/keep-alive/Connection:close/明文拒收）。剩余 #15 HTTP/2 仍依赖 Flare reactor 的 STATE_TLS_HANDSHAKE 状态机（formal follow-up），继续 defer。

15. HTTP/2 支持[已完成]

Flare 内部已声称 HTTP 版本感知（HttpServer is HTTP-version-aware），但 Nova 目前只暴露 HTTP/1.1。需要调研 Flare 的 HTTP/2 支持状态并暴露对应配置。参考：Gin 通过 http.Server 自动支持 H2。

2026-08-18 完成：h2-over-TLS（ALPN）随 Nova.run(ssl_certfile=..., ssl_keyfile=...) 自动生效，无需新参数。serve_tls 的 ALPN 列表改为 ["h2", "http/1.1"]，握手后按 tls.alpn_selected() 分发：h2 连接由 Flare 的 sans-I/O Http2Connection 驱动（feed/drain/take_completed_streams/take_request/emit_response），走与 HTTP/1.1 完全相同的 handler.serve 管线；其余回落 HTTP/1.1 循环。Http2Config 显式开启 allow_huffman_decode（现代客户端如 curl/nghttp2、Python hpack、浏览器默认用 Huffman 编码 HPACK 头，Flare 保守默认拒绝）。端到端测试接入 section 53（tests/test_h2.py，Python h2 4.x 库客户端：GET/JSON/POST/404/同连接多请求/多路复用并发流）。PLAN.md 全部 31 项完成。2026-09-04 修正注记：接入真实 h2 客户端后验证 chunked/SSE 在 H2 通道实际发出多 DATA 帧（section 53 现含「多个 DATA 帧/流结束」断言，25/25 通过），原「单缓冲 DATA 帧」为未经验证的假设；h2 已入 pixi 开发依赖（原缺包致该节默认 SKIP，回归网为空）。

16. WebSocket 路由与广播

当前 WebSocket 是独立于 HTTP 路由的单独服务（run_ws_server），只有单一 handler。应该将 WS 集成到 Router 中（app.websocket("/ws/{room}")），并支持房间广播（类似 socket.io）。Flare 的 flare.ws 提供了完整的 WS 协议实现，只需在上层做路由和房间管理。参考：FastAPI @app.websocket()。

17. 自动化 API 文档增强

OpenAPI 生成已有基础（RouteDesc + emit_openapi_json），但缺少：request body 的 JSON Schema 生成（从 struct 字段类型推断）、response schema 描述、security scheme 的完整文档。应该在 OpenAPI gen 中增加 comptime schema 推导。参考：FastAPI 自动 OpenAPI。

18. 项目文档 [已完成]

当前 docs/ 几乎为空，MkDocs 配置了但没有内容。应该编写完整的架构文档、API 参考、教程和迁移指南。


第四梯队：AI Agent 原生 + 生产增强 + 开发体验（2026 新规划）

详细分析见 `docs/plans/strategy-v1.md`。

主题 A：AI Agent 原生支持（最高优先级）

19. MCP Server 原生集成
Nova 应成为首个内置 MCP 协议栈的 Web 框架。提供 `mcp_mount(mut app, "/mcp", mcp^)` 扩展挂载（`src/nova/mcp/server.mojo`，保持 app←mcp 单向依赖，替代早期 `app.mcp()` 设计），声明式 API 注册 tools/resources/prompts，内部自动处理 JSON-RPC 分发、Schema 生成（复用现有 Schema+FieldConfig 校验体系）、SSE 流式响应、MCP-Session-Id 会话管理。复用：SSE 流式（已有）、JSON 解析（已有）、路由系统（已有）。新增 `src/nova/mcp/` 模块。

20. A2A 协议支持
提供 `app.a2a("/a2a")` 注册 Agent 端点。自动生成 AgentCard（/.well-known/agent-card.json），实现 Task 生命周期管理（8 状态状态机，SQLite 持久化），SSE 流式任务更新（TaskStatusUpdateEvent + TaskArtifactUpdateEvent）。复用：路由系统、SSE 流式、ORM。新增 `src/nova/a2a/` 模块。

21. Streaming Response 增强
当前 SSE 仅支持同步 producer（`nova_sse_stream`）。需增加：异步/后台 producer 模式（handler 返回后持续推送）、NDJSON 流式响应（`application/x-ndjson`）、分块传输通用抽象（`StreamingResponse`）、背压处理。修改 `src/nova/http/sse.mojo`，新增 `src/nova/http/streaming.mojo`。

22. 统一 LLM Provider 接口
提供 `LLMProvider` trait + 内置 OpenAI/Anthropic 实现。利用 Mojo 编译优势，token 流处理零开销。与 SSE 流式响应原生集成。新增 `src/nova/ai/` 模块。

主题 B：生产运维增强（高优先级）

23. 后台任务系统
全局线程池（Python concurrent.futures）或 SQLite 任务队列。支持任务状态查询、重试策略、定时调度。新增 `src/nova/tasks/` 模块。

24. 响应缓存
HTTP 条件请求（ETag/If-None-Match、Last-Modified/If-Modified-Since）。`@cache_response(ttl_seconds=60)` 装饰器语义。可插拔缓存后端（内存/Redis）。新增 `src/nova/cache/` 模块。

25. 安全加固
CSRF 保护中间件（双提交 Cookie）、安全响应头中间件（CSP/HSTS/X-Frame-Options/X-Content-Type-Options）、输入清洗工具、LLM API Token 使用追踪。新增 `src/nova/security/` 模块。

26. 事件总线
内部 Pub/Sub 系统（同步/异步处理器、通配符匹配、命名空间隔离）。为 Agent 间协作提供基础设施。新增 `src/nova/events/` 模块。

27. API 版本管理
路由级别版本控制（Header/Query/Path 三种策略）。`app.group("/api/v1")` 与 `app.group("/api/v2")`。修改 `src/nova/routing/` 模块。

主题 C：开发者体验升级（中等优先级）

28. 热重载开发服务器
文件变更检测 + 自动重编译重启。`nova dev --reload app.mojo`。新增 `src/nova/cli/dev.mojo`。

29. 数据库迁移增强
自动迁移生成（diff schema → SQL）、迁移历史追踪（`_migrations` 表）、回滚到指定版本、种子数据加载。修改 `src/nova/orm/migration.mojo`。

30. Admin 面板 / DevTools
路由列表 + 测试界面、请求/响应日志查看器、ORM 查询分析器、中间件执行时间线。优先 JSON API（供外部 UI 消费）。新增 `src/nova/devtools/` 模块。

31. GraphQL 支持
Schema-first 开发（SDL → 类型生成）、Query/Mutation/Subscription、DataLoader 模式、内省。基于 Flare HTTP/2 + gRPC 底层能力。`src/nova/graphql/` 模块（约 1500-2000 行）。


第一优先:GPU/MAX Engine 推理集成(方向二)。这是 strategy-v1 里 Nova 差异化定位的核心——"AI-Native Web Framework",在 Mojo 进程内直接调用 MAX Engine 推理,消除 FastAPI→vLLM 的 IPC 开销。目前只有编译通过的代码路径,建议在 NVIDIA 硬件上做端到端实测(你有 GTX TITAN X + CUDA 12.2 环境),验证 max.engine 推理 + Nova SSE 流式响应的完整链路。这是把"框架品类叙事"兑现成可演示能力的关键一步。

第二优先:机械性弃用警告批量清理。虽然无语义影响,但 253 处 __getitem__ 会让每次 lint 都有噪音,掩盖真正的问题。今天已经清掉了 src 全目录,按同样模式把 Flare/JSON 的剩余清理掉,能让项目进入"零警告"的干净状态,CI 里可以加"0 弃用警告"门禁。

第三优先:生产运维收尾。README 与研究报告点名的几项:OpenTelemetry 导出(现有 W3C traceparent 只是本地追踪)、公开性能基准报告(用 117k QPS 实测数据产出可对外发布的基准)、包发布与贡献者治理(目前是单作者、无安全公告渠道)。

第四优先:异步 ORM(方向三)。~~PLAN #9 标了 "passed, 暂时不实现"~~ —— **2026-08-28 更正:该能力已在 0.5.0 落地**(`nova.orm.AsyncEngine`,asyncpg 后台事件循环 + 真连接池,节 57 测试自动跳过,详见 PLAN #9 修正记录),本条不再需要排期。若无新方向,0.9.0 起发布节奏(功能增量 → precompile 零警告 → 全量测试 → 打包验证)即为默认推进路径。

第五优先:WASM(方向五)与生态/文档(方向六)。WASM 是技术验证性质,优先级靠后;文档主要是补齐迁移指南和版本化文档。

---

# 收尾清单(0.5.0 之后)

PLAN 31/31 已完成、0.5.0 发布准备已落地后,剩余可勾选的收尾事项。勾选完成的项请在方括号内填 `x`。

## 发布执行(最后一公里)

- [ ] 实际上传 0.5.0 到 Prefix `mojo-force` channel:设置 `PREFIX_API_KEY` 后执行 `make build` → `make upload`(或 `pixi run publish`),产物来自 `output/**/*.conda`。**按用户决策 2026-08-19 跳过**(暂不公开 conda 渠道;`docs/release.md` 主渠道保持此路径待续)。本地打包已就绪:`rattler-build` 产出 `output/linux-64/nova-0.5.0-hb0f4dca_0.conda`,smoke 门禁通过。
- [x] 安装验证:在干净环境安装并跑冒烟测试(2026-08-19,本地等价验证,因不实际上传改用本地产物):全新 pixi 项目 + `pixi add output/.../nova-0.5.0-*.conda`(本地 .conda 绝对路径),解析/安装成功(含 mojo/max 传递依赖),`smoke_test.mojo` 编译运行输出 `nova smoke test: ok`。**打包验证额外收益:暴露 5 处被遗漏的弃用警告**(static.mojo 2 处 + vendored flare/http 3 处,`mojo precompile` 全包路径才可见),已全部修复,`mojo precompile nova` 现在 0 警告。
- [x] 接入 GitHub:远程仓库 `mojothon/nova`(PRIVATE)已接入——提交 `eea35aa`(feat: nova 0.5.0)推送至 main,tag `v0.5.0` 已推送,Release 已创建:https://github.com/mojothon/nova/releases/tag/v0.5.0(引用 CHANGELOG 0.5.0 段,非 draft)。源码分发渠道启用。

## 全量测试整跑

- [x] `pixi run test`(57 sections)在无 300s 限制的环境完整跑一遍,确认外部依赖测试(SKIP)与全部 section 状态,修正 CI 门禁基线。2026-08-19 完成:整跑 60 passed / 0 failed / 1 skipped,且 63 处弃用警告全部清零(src+tests 全库 0 警告)。注意:API integration section 需独占 8080 端口,若有残留服务器进程占用会被误判失败(实测单跑 60/60 通过)。

## 核心差异化能力实测(方向二,第一优先)

- [x] MAX Engine 推理 + Nova SSE 流式响应完整链路实测(2026-08-19):CPU 路径端到端可用——`llm_engine_server` 加载 Qwen2.5-0.5B(float32),`POST /v1/chat` 返回逐 token SSE 流,连接正常关闭,输出正确。GPU 路径经权威验证(process query)确认**本机不可用**:GTX TITAN X 驱动 535.309.01 的 `libcuda.so.1` 缺 `cuFuncGetParamInfo` 符号(MAX `_core` 硬依赖,驱动 550+/CUDA 12.1+ 才提供),报 `No supported "gpu" device available`。教训:`os.putenv` 不更新 Python `os.environ` 缓存,设 `NOVA_LLM_DEVICE` 必须用 shell 前缀。

## CI 门禁固化

- [x] 机械性弃用警告已全库清零(src + tests),在 CI 中加入「0 弃用警告」门禁,防止回归。已新增 `scripts/zero_warning_gate.sh` 并挂接到 `.github/workflows/ci.yml` 的 build job;本地受 300s 超时限制仅验证脚本逻辑,CI 环境无此限制。

## 技术验证与生态(低优先)

- [x] WASM 支持(方向五,技术验证性质)。**评估结论(2026-08-27):关闭**。Mojo 1.0.0 编译器无 wasm32 target;官方仅有一份 2025-09-26 提出的 feature request(modular/modular#5367),至今未排期,路线图(mojolang.org/docs/roadmap)亦无 WASM 条目。ModCon 2026(2026-08-18)宣布编译器与工具链整体开源(Apache 2.0),但开源范围不含 WASM 后端。在本机(LLVM 后端)实现自研 WASM 后端属于编译器级工程,远超"技术验证"成本,且 nova 定位为服务端 Web 框架,无浏览器端需求。若未来 Mojo 官方落地 wasm target,可重新评估。前置依赖:mojolang.org 路线图出现 WASM 条目或 modular/modular#5367 合并。
- [x] 迁移指南与版本化文档(方向六,文档补齐):`docs/migration-guide.md` 覆盖 0.1.x–0.6.x 全版本表与变更段(0.5.5 SSE 帧格式行为变更、0.6.0 Agent 栈/UTF-8 修复/CLI system(3));`docs/version.md` 维护至 0.6.0。

## 0.7.0 生产缺口闭环(2026-08-27)

依据 `research_report_nova_gap_analysis.md`(与 Sweet-Framework / bellows / mojo-http / FireClaw / mojo-template / floki 六参考项目对比)落地全部 P0/P1 缺口,六项均为纯增量新增能力:

- [x] **P0-1 阻塞 handler 线程池隔离**(`src/nova/concurrent.mojo`,导出 `nova.concurrent.run_blocking`):基于 Flare `block_in_pool` 把阻塞 syscall 移到新 pthread,`MAX_BLOCKING_POOL` 进程级并发上限与 Flare 池共享;配套 `Cancel`/`CancelCell`。测试 `tests/test_concurrent.mojo` 6 用例(run_tests.sh 节 58)。
- [x] **P0-2 跨 worker 广播总线**(`src/nova/events/bus.mojo`,导出 `nova.events.CrossProcessBus`):loopback UDP 组播,`publish()` 广播到全部 worker,后台收包线程按 `EventBus` 同款 glob 语义派发;at-most-once,适用于 WS 房间/SSE tick/缓存失效。测试 `tests/test_event_bus_cross_process.mojo` 6 用例(节 59)。
- [x] **P0-3 Cron/定时间隔调度**(`src/nova/tasks/scheduler.mojo`,导出 `nova.tasks.TaskScheduler`):`add_every(interval_ms)` + `add_cron("*/15 * * * *")` 五段 cron(`*`/`*/n`/`a,b`/`a-b`/`a-b/n`),daemon 线程 tick + 内部 `ThreadPoolExecutor`。测试 `tests/test_task_scheduler.mojo` 5 用例(节 60)。
- [x] **P1-1 SSE Last-Event-ID 断线续传**(`src/nova/http/sse.mojo` + `core/request.mojo`):`sse_event_with_id`/`sse_resume_id`(头优先、查询参数回落)/`SseReplayBuffer`(256 有界 FIFO,未知 id 全量补发);`Last-Event-ID` 头加入透传白名单。测试 `tests/test_sse_replay.mojo` 9 用例(节 61)。
- [x] **P1-2 WSGI/ASGI 网关**(`src/nova/gateway.mojo`,导出 `nova.gateway.WSGIApp`/`ASGIApp`):PEP 3333 environ + ASGI 3.0 scope/`asyncio.run`,桥回 `flare.Response`。测试 `tests/test_gateway_wsgi_asgi.mojo` 10 用例(节 62)。
- [x] **P1-3 纯 Mojo SQLite FFI 驱动**(`src/nova/orm/sqlite_ffi.mojo`,导出 `nova.orm.SQLiteFFIDriver`):零 Python 依赖直连 libsqlite3,`executemany` 纯 Mojo 绑定循环 10k 行 ~14.9ms;须 `mojo build -Xlinker -lsqlite3`(JIT 无法解析符号)。测试 `tests/test_sqlite_ffi.mojo`(节 63)。

发布门禁(2026-08-27):全量 `pixi run test` 63 sections 69 passed / 0 failed / 0 skipped;`mojo precompile src/nova/` 与 `mojo build -I src src/main.mojo` 零警告;`docs/production-toolkit.md` 已注册进 mkdocs 导航。

## 0.8.0 P2 增量(2026-08-27 起)

- [x] **P2-1 Datastar SSE 超媒体**(`src/nova/datastar.mojo`,导出 `nova.datastar`):`patch_elements` / `patch_signals` 生成 Datastar 1.0 协议 `datastar-patch-elements` / `datastar-patch-signals` SSE 事件;`PatchElements`(selector/mode 八态/namespace/View Transition)+`PatchSignals`(onlyIfMissing)结构体参数化,仅输出非默认字段,多行片段按行加键前缀;复用 flare `SseEvent`+`SseChannel`,配合 `SseReplayBuffer` 断点续传。测试 `tests/test_datastar.mojo` 10 用例(run_tests.sh 节 64)。

- [x] **P2-2 HTTP/3 (QUIC) 服务端**(`src/nova/http/http3.mojo`,导出 `nova.http.http3.H3Server`):`Nova.run(..., http3=True)` 后台 pthread 跑 flare `QuicListener` 反应器(镜像 `serve_http3` 循环:tick → 分发已完成 H3 流 → drain egress → 单调时钟推进计时器),停止标志为自有堆上 `Atomic[DType.uint8]` cell;应用 handler 经 `ArcPointer[NovaAppHandler]` 与 TCP 监听共享(`SharedNovaHandler` 包装),两传输同路由/中间件;QUIC 强制 TLS,要求 `ssl_certfile` + `ssl_keyfile`(证书须 CA 签名+带 SAN,自签证书会被 rustls 拒为 `CaUsedAsEndEntity`)。测试 `tests/h3_server.mojo` + `tests/test_h3.mojo` 5 断言(run_tests.sh 节 65)。

- [x] **P2-3 Redis 任务队列 + 死信队列**(`src/nova/tasks/redis_client.mojo` + `broker.mojo`,导出 `nova.tasks`):纯 Mojo RESP 客户端(libc socket FFI,仿 SQLiteFFI 风格,无 Python 热路径;编解码 simple/error/integer/bulk/array/nil,命令 SET/GET/LPUSH/BRPOP/LREM/DEL/EXISTS/LLEN/LRANGE/PING);`TaskBroker` 信封 JSON(id/payload/attempts/max_attempts/created_at/last_error,Python json 封装)经 LPUSH/BRPOP 实现跨进程队列,`retry_or_dlq` attempts+1、达 `max_attempts` 自动转入 `<queue>:dlq`;`QueueWorker` 消费循环(`process_once`/`run_forever`,handler `def(TaskMessage) raises thin -> Bool`,成功即确认、失败重试/进 DLQ)。显式 `close()` 生命周期(move 语义下自动析构关闭 fd 会双重关闭,探针实测 move ctor 字段赋值被编译器优化)。测试 `tests/test_redis_broker.mojo` 24 断言(run_tests.sh 节 66,独立端口 6399 + 一次性 redis-server)。

- [x] **P2-4 Redis 分布式响应缓存**(`src/nova/cache/redis_cache.mojo`,导出 `nova.cache.RedisResponseCache`;`CacheMiddleware.redis()` / `CacheConfig.redis()` 预设):复用纯 Mojo `RedisClient`(SET 带 EX TTL + 新增 KEYS 命令 + `from_fd`/`fd` 访问器),条目 JSON 序列化(Python json 封装,shape 与内存后端一致:etag/body/content_type/status/ttl/cached_at),键统一命名空间 `nova:cache:` 前缀;每个 worker 进程持一条连接(fd 停靠 `sys._nova_redis_cache_fd` 跨请求复用),Redis 本身提供共享状态 → **跨 worker/跨进程/跨主机集群级缓存**;过期由 Redis `SET EX` 服务端兜底;运维 API `invalidate_key`/`invalidate_prefix`(KEYS 通配)/`clear`/`size`/`keys`。顺带修复两处既有 bug:①缓存 miss 误判(`str(None)="None"` 长度>0 被当命中)改用 Python `is None` 判定;②`If-None-Match` 请求头未入 `NovaRequest` 拷贝列表导致条件请求 304 从未生效(现加入 `_grab_header` 列表)。测试 `tests/test_redis_cache.mojo` 8 组(roundtrip/miss/TTL 过期/失效/clear+keys/前缀隔离/fd 复用 + 中间件 HTTP 流 MISS→HIT→304→第二实例共享命中,run_tests.sh 节 67)。

P2 完成。Agent 会话 token 预算 compact 已于 0.6.0 落地 `AgentSession.compact()`。

## 0.8.0 P3 增量(2026-08-27 起)

- [x] **0.8.0 发布**(2026-08-27):5 项增量(P2-1 Datastar / P2-2 HTTP/3 / P2-3 Redis 任务队列 / P2-4 Redis 分布式缓存 / P3-1 DevTools)全量测试 68 节 74 passed 0 failed,`mojo build` 零警告,precompile 通过;打包 `nova-0.8.0-hb0f4dca_3` 已上传 mojo-force(recipe 修复:build script 直接调 mojo 而非 `pixi run`,避免 work 目录联网重建 .pixi 环境挂起);tag `v0.8.0`。

- [x] **P3-1 DevTools JSON API 挂载**(`src/nova/devtools/types.mojo` 扩展,对应 PLAN #30 Admin 面板/DevTools 的 JSON API 部分):DevTools 数据收集层(route 列表/请求日志/ORM 日志/中间件时间线)此前无 HTTP 出口,现补齐——`DevTools.register_routes(app)` 挂载 `GET /__nova__/status`(routes/request_logs/orm_logs/timelines 计数 + orm_profiling_active)/`/__nova__/routes`/`/__nova__/requests`/`/__nova__/orm`/`/__nova__/middleware`(中间件耗时聚合 avg_ms/min_ms/max_ms/count)五个 JSON 端点;`DevTools.install()` 返回请求日志中间件(`app.add_middleware(dev.install())`),每次请求记录 method/path/status/duration_ms/timestamp/middleware_chain 并写一条 devtools 时间线,按 `set_max_logs` 裁剪。共享状态经 `sys._nova_devtools` 槽位挂载(install/register_routes 幂等 `_mount_state`,Python 对象引用同一实例,中间件 append 与端点读取两端可见),未挂载访问端点 raise 提示。`get_middleware_stats_json` 聚合逻辑提取为模块级 `_compute_mw_stats` 供端点 handler 复用。测试 `tests/test_devtools.mojo` 5 组(端点挂载+404/请求日志中间件/timeline 聚合+ORM 日志/max_logs 裁剪/未挂载 404,run_tests.sh 节 68)。

## 0.9.0 P3 增量(2026-08-28 起)

- [x] **P3-2 GraphQL over HTTP 挂载层**(`src/nova/graphql/http.mojo` 新增,导出 `nova.graphql.GraphQLHandler`,对应 PLAN #31 GraphQL 支持的 HTTP 出口):GraphQL 核心类型层(类型注册/query/mutation/resolver/execute/introspection/to_sdl)此前无 HTTP 出口,现补齐——`GraphQLHandler(schema).register_routes(app)` 挂载 `POST /graphql`(JSON body `{query, operationName, variables}` → 200 `{"data":...}` / 400 错误,支持 `application/graphql` 内容类型)与 `GET /graphql?query=...`(introspection 与工具类查询)。schema 经 `GraphQLSchema.export_state()` / `from_state()` 快照为 Python dict 挂到 `sys._nova_graphql` 槽位——路由 handler 是 thin 闭包无法捕获 schema,Mojo 1.0 无模块级可变全局,沿用 P3-1 DevTools 的 sys 槽位模式;快照持有 Python 集合活引用,恢复的 schema 与原 schema 同步(变更后状态实时可见)。错误处理:非法 JSON → 400、缺 query → 400、未知字段 → 200 带 `errors`。测试 `tests/test_graphql_http.mojo` 9 用例(query/operationName/GET/variables/mutation/400s/introspection/errors/状态同步,run_tests.sh 节 69);文档 `docs/graphql_http.md` 已注册 mkdocs 导航。

- [x] **P3-3 OTLP SDK 版本号单一来源修复**(`src/nova/observability/otlp.mojo`):`_sdk_version()` 硬编码 `"0.4.1"` 与根目录 VERSION(0.8.0)脱节,违反 README 版本单一来源约定,导致 `telemetry.sdk.version`/scope version 资源属性报告错误版本。改为读 VERSION 文件(镜像 main.mojo `_framework_version` 模式),缺失 fallback `"0.8.0"`;`main.mojo` fallback 常量 `"0.4.0"` → `"0.8.0"`。测试新增 `telemetry.sdk.version` 存在且等于 `_sdk_version()` 断言(8/8 全绿)。

## 需要补充完善的点.
一、功能做了但语义被裁剪(最值得补)

- GraphQL 只算"半成品"。执行引擎自己注明"skips directives/variables"(types.mojo),变量引用一律解析成 None(parser.mojo:222),fragment spread 与 directive 被解析后丢弃,整个模块搜不到 Subscription——HTTP 层只覆盖 query/mutation/introspection,strategy 里规划的 Subscription 与 DataLoader 从未落地。这是目前协议面最大的剪裁。
  - **2026-09-04 部分闭环**：variables 注入($引用在解析期为标记、执行期按 context["variables"] 深度替换,缺失解析为 None)、具名 fragment(`fragment F on Type{}` 收集+`...F` 展开,环保护)与内联 fragment(`... on Type{}` 无条件并入,类型条件不作判断——文档注明)、内置 @skip/@include(if 支持变量/字面量,作用于字段与 fragment 展开整组)、嵌套字段 args 透传 type-level resolver(原被强置空 dict)。HTTP 层原已透传 variables。parser/types.mojo docstring 的 "skips directives/variables" 注记已移除。测试 test_graphql.mojo 30/30、test_graphql_http.mojo 10/10;文档 docs/graphql_http.md「查询语言支持」新增。
  - **2026-09-07 subscription 闭环**:解析器补 `subscription` 操作字;`GraphQLSchema.subscription(name, return_type, poller)` 注册根订阅字段(poller 轮询驱动、cursor 可续增量),`GraphQLSchema.subscribe()` 静态收集(变量/类型条件/directive/校验;单根字段与匿名多操作限制),HTTP 层经 `background_stream_response` 开 SSE 轮询流——逐轮 `event: <field>/data: <json>`、收尾 `complete`、poller 抛错发 `error` 帧;`GraphQLHandler(subscription_poll_ms=1000, subscription_max_ms=0)` 调参,`queue.Full` 断连清理(≤0.5s 退线程)。轮询器自组装 payload,不重执行选择集;test_graphql_http 12→15,docs/graphql_http.md「Subscription(SSE 轮询流)」成文。
  - **仍不落地(后续大项,非裁剪遗留)**:DataLoader 批执行——需执行器两阶段批执行改造(与订阅执行器统一设计),超出「语义补齐」粒度,保持为已知限制(见 v1-gap-closure-plan A-2b)。
  - **2026-09-07 拍板:DataLoader 两阶段批执行纳入 1.0**(见 v1-gap-closure-plan DS-2)——排 P2 待实施(async ORM 之前),执行器改造与订阅执行器统一设计;本注记原「仍不落地/1.1 建议」口径随拍板改写。
  - **2026-09-07 已落地(P2)**:`schema.batch_loader(type, field, key_field, loader)`——执行器层收集 + 一次 loader 调用 + 按 key 回填(缺字段父对象才装载,原值优先,loader 抛错按整批无值),query/mutation 生效(subscription 不重执行选择集,边界见 docs);test_graphql 40→46 全绿 + HTTP 层回归零破坏。

- HTTP/2 流式响应受限。PLAN #15 完成时自注"SSE/chunked 在 H2 上为单缓冲 DATA 帧",即 H2 通道上流式能力不可用;而 H2 端到端测试又因缺 h2 包默认 SKIP,回归保护也是空的。
  - **2026-09-04 澄清+回归补网**：h2/hpack 已入 pixi 开发依赖,section 53 H2 e2e 不再 SKIP(本地实测 25/25,含 chunked/SSE「多个 DATA 帧+流结束」断言)——「单缓冲 DATA 帧」是不实假设,流式在 H2 上可用,PLAN #15 注记已修正。H2 传输本体在 Flare 层,Nova 无改动。

- WebSocket 房间是协作式广播。WsRoom 的 Limitations 写得直白:消息要等对端自己 recv() 后 drain() 才投递(静默对端永远收不到)、死连接不自动清理、房间状态 per-process 不跨 worker/不分布式,文档建议重实时 fan-out 直接上外部 pub/sub。
  - **结论(保留为边界,不改代码)**:根因是 flare.ws 连接模型——单连接单 handler、Nova 拿不到其它连接的写权,drain 后投递是该模型下唯一安全路径;flame 是外部依赖,改连接语义需 fork flare。当前文档指引(重实时走外部 pub/sub)即正确姿势,维持现状。
  - **2026-09-07 拍板覆盖(DS-1):WS 房间事件驱动化纳入 1.0.0 前置**——flare 0.2 协同(nova 侧重写 + flare 0.2 升级 + 回归),原「维持现状」边界注记随拍板改写;待 flare 0.2 排程后实施(见 v1-gap-closure-plan A-3/P4)。

- background_sse_stream 名不副实——它是 nova_sse_stream 的同步别名,真正后台路径在 http/streaming.mojo,两处 docstring 互相承认这一点;这是会咬人的 API 陷阱,改语义或改名即可。
  - **2026-09-04 已改名**：`background_sse_stream` → `sync_sse_stream`(破坏性改名,随 0.14.0 发布;改名理由+真后台路径指引写入 sse.mojo/streaming.mojo docstring 与迁移指南)。

二、完善性欠账(已有雏形,离"生产级"差半步)

OpenAPI 生成器是手写字符串拼接,servers URL 硬编码 http://127.0.0.1:8080、全局 security 硬编码一个 bearerAuth,无法表达 per-route 的多 scheme(apiKey/cookie);request/response 的 JSON Schema 依赖 RouteDesc 手工携带,自动反射不支持嵌套 List[struct];swagger_ui_html 与 /openapi.json 约定存在但不自动托管,没有开箱即用的 /docs。
  - **2026-09-07 P0-1 已闭环**:嵌套 List[struct] items 经 `SchemaComponent` 自动 `$ref`(不再输出空对象,缺失/重名 loud raise)——commit 337e45b,test_openapi 16→19(servers 可配/多 security scheme//docs 自动托管等其余项属 [Unreleased] 既有增量,见 CHANGELOG)。

异步 ORM 只覆盖 PostgreSQL(asyncpg 后台 loop),SQLite(FFI 直连)与 MySQL 没有异步路径。
  - **2026-09-07 拍板(DS-3):统一 API + 池化即闭环**——SQLite/MySQL 异步路径纳入 1.0(P3 待实施,非真非阻塞语义如实文档化),见 v1-gap-closure-plan A-4。
  - **2026-09-07 已落地(P3)**:`AsyncEngine.connect(url)` 按 URL scheme 分发三后端——`postgresql://`=asyncpg 事件循环线程 + asyncpg 原生池(原路径零变化);`sqlite:///file.db`=stdlib sqlite3 于后台线程池(连接按工作线程独占、`?` 原样、`:memory:` 显式拒绝);`mysql://`=mysql.connector 于同款线程池(每连接会话 ANSI_QUOTES、`?`→`%s`)。同一 `async_*` API 全后端可用:DDL 列定义按后端生成(`comptime_mysql_column_defs`),MySQL 无 RETURNING → `async_save`/`async_delete_by_id` 同连接经 LAST_INSERT_ID/受影响行数取值。新增 `tests/test_async_orm_sqlite.mojo`(run_tests.sh §80,本机零外部依赖常跑)6 例 + `tests/test_async_orm_mysql.mojo`(db_smoke.sh 第 3 步,docker MySQL8)4 例;PG 路径由既有 test_async_orm 回归,同步 ORM 全回归零破坏。docs/orm.md「异步 ORM」章重写为三后端矩阵 + 诚实语义。

DevTools 是纯 JSON API(设计如此),没有内建 HTML 调试面板,也没有把请求日志、ORM 剖析可视化。
  - **2026-09-04 已落地**：`register_routes()` 增挂 `GET /__nova__/` 自包含 HTML 面板(`nova.devtools.panel` 子模块,内联 CSS/JS 无 CDN,前端 fetch 五 JSON 端点渲染,计数卡 + 四表 + 2s 轮询;受限 CSP + 渲染值前端转义防存储型 XSS)。数据面零改动,`test_devtools.mojo` 15→16。

三、生态边界(有意移出内核,不是 bug,但要心里有数)

OAuth2 服务端已外置 nova_oauth,多租户只留扩展点 + nova_starter 参考模式;WASM 因 Mojo 官方无 target 已正式关闭。gRPC 原缺框架级 API,已于 **2026-09-07 回吸**:`src/nova/grpc/__init__.mojo` 以单一窗口收回 `flare.grpc` 全公开面(窗口规则同 `nova.http`,应用不再直接 import flare.*),并固定多方法/多服务组合姿势(单 `GrpcService` handler 按 ctx.path 分派,服务=组合 struct 字段,health/reflection 与业务服务同权挂同端口,未知方法 UNIMPLEMENTED);无 .proto 编译器,消息用手写 wire codec 表达。落地:`docs/grpc.md` + mkdocs nav;首个真实回归网(Flare gRPC 生态此前零使用零测试)——`tests/grpc_echo_server.mojo`(组合 Echo+Health)+ `tests/test_grpc.mojo`(真实 h2c 环回 7/7)由 run_tests.sh §79 编排。CHANGELOG [Unreleased] Added/Tests 成文。

四、治理与验证欠账

内部自测 31k/117k QPS 但没有第三方复现的公开基准(TechEmpower 没跑过);单作者、无安全公告渠道;一批能力测试默认 SKIP(asyncpg、redis、PG/MySQL docker),CI 在无外部依赖环境里这些路径没有回归网。h2 已于 2026-09-04 转为真实回归(H2 e2e 25/25,不再 SKIP)。
  - **2026-09-04 补齐 async/PG/MySQL 真库回归 + 暗 PASS 洞**：①`asyncpg>=0.31,<0.32` 固定进 pixi.toml `[pypi-dependencies]`(此前仅靠运行时 pip 兜底,env 无 asyncpg 时 async 段会静默空跑);②`scripts/db_smoke.sh` 驱动安装链补 asyncpg 探测/兜底,async 套件段新增显式 `SKIP:` 出口——此前 test_async_orm 在无 asyncpg/PG 时打印 SKIP 且 exit 0,db_smoke 只看退出码会把「空跑」当 PASS(暗 PASS 洞,已闭合);③本机实测:AsyncEngine 套件 5/5(连 nova-db-smoke compose PG,离线冒名本地 postgres:15/mysql:5.7 镜像)+ PG/MySQL sync driver smoke PASS(db_smoke 全链 exit 0);节 57 在有系统 PG 的本机亦真跑(设计意图:可达即真跑,不可达 SKIP);④test_async_orm 354 行 `try body doesn't raise` 警告注记:编译器对 Python.import_module 的误报(缺模块实测会 raise,独立探针 2026-09-04),SKIP probe 语义可靠,勿改。**2026-09-07 治理三问闭环**：①**TechEmpower 第三方基准**——TFB 已于 2026-03-24 官方停运(GitHub issue #10932,仓库归档只读、不再接受 PR、无继任者;子代理调研确认旧 benchmark_config.json/新 config.toml 迁移与 dockerfile 约定均成历史),外部榜单提交通道关闭 → 转型交付 **`deploy/bench-repro/` 可复现基准包**(pixi.toml/Dockerfile/bench_app.mojo 三件自包含,镜像仅装 pixi 并从**已发布** mojo/nova 包构建,`run_repro.sh` 一键 build→serve→`wrk -t8 -c400 -d10s`×3 取中位数;供应链逐行可审计、零源码树依赖),docs/benchmarks.md「第三方可复现基准」成文;当前内核基线(0.13.1 裸热路径,与 0.11.1 带中间件链方法学不同):4 workers **339,097** QPS / 1 worker **92,690** QPS(2026-09-07 本机采集)。若未来出现活跃继任者/复刻榜单,以该目录为 Mojo 槽位构建来源重开外部提交通道(README 边界段记录)。②**安全公告渠道(流程决策,非代码)**——评估:SECURITY.md 已有私有漏洞报告(GitHub Private vulnerability reporting + 邮箱)与 24h 确认/7d 评估承诺,docs/support.md 已承诺安全 PATCH 即时发布;采纳 GitHub Security Advisory 为公告载体(与 PATCH release/CHANGELOG 同步),现有文档已覆盖流程,无需新代码;可选待办:补 SECURITY_ADVISORY 发布模板。③**CI 节 77 docker smoke SKIP**——维持按设计(需 docker 容器与外部镜像;CI 无 docker 服务环境按 SKIP 出口,离线 runner 以本地冒名镜像可复现,见 db_smoke.sh 头注释),不追代码。