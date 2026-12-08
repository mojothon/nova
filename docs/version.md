# 版本记录 (Version History)

当前版本：**5.0.2**（2026-12-08）。版本号单一来源为根目录 `VERSION` 文件；`pixi.toml` 的 `version` 字段、README 徽章与文档同步维护。

| 版本 | 日期 | 里程碑 |
|------|------|--------|
| **5.0.2** | 2026-12-08 | **PATCH**：固化 404–410 轮的出站 HTTP/1.1 客户端协议修复——池路径重定向跟随、gzip/deflate/brotli 透明解压、1xx/204/304 无体判定、重复响应头保留、1xx 中间响应跳过 + 101 升级、全量红与旧语法清欠。全量 268 OK/0 FAIL；gates --full 13 道；干净环境安装冒烟含三解码器与 Python interop。范围注记：从当前 main 打包，含 5.0.1 后全部提交（详见 CHANGELOG 段首）。 |
| **5.0.1** | 2026-10-12（2026-11-06 重发 `_1`） | **PATCH**：把「新人第一次安装就踩」的两处收掉 —— ① 发行包 run pin 的 mojo 上界收到 `<1.1`（官方通道有 1.1.0 final，而 5.0.x 是 1.0.0 预编译，解到 1.1.0 装完编译不过）；② per-client 限流桶表 64 → 1024 槽；外加裸 `assert` 门禁（Mojo 1.0 起 assert 编译为空操作）。**2026-11-06 build `_1` 重发**：上界改为 `mojo >=1.2.0,<2` / `json >=0.2.1,<0.3` / `flare >=0.4.2,<0.5`（json 0.2.1 的 run pin 要求 mojo 1.2，旧 pin 与之冲突 ⇒ 解算必炸），同时修 CLI 横幅一直自报上一个版本号（`nova.version` 副本漂移，已纳入版本同步门禁） |
| **5.0.0** | 2026-10-08 | **MAJOR**——主线是「把 Python 从热路径里请出去」：① cache 条目搬离 CPython（`ResponseCache` 每请求命中 99 µs → 1.0 µs，并解锁 `python_free`），`get()` 删除、读走纯 Mojo 的 `lookup()`，导出类型 `CacheEntry` 删除；② trace span 住处改进程内 mmap（每 span 87 µs → 2.0 µs，带 `TraceMiddleware` 的请求 36 ms → 0.6 ms）；③ GraphQL 分词、SSE / A2A / MCP 每帧读取、健康检查、Gateway 每请求字典等十余处接触面收窄，全站棘轮降至 250 处；④ `StreamChunk.from_openai_chunk` 整帧 4.065 → 0.837 µs（−79%）；另修四处缺陷：`PooledTransport` 连接池「不复用」确认为错误观测（一直在复用，错的是测量）、`app.run()` 与缓存/追踪同处一个编译单元时的 `mmap` 符号冲突、`_arena()` 把「地址被占用」当就绪导致每 span 写进宿主内存、`PyList_Size` 声明宽度。含两条 Breaking，迁移见 docs/migration-guide.md |
| **4.1.3** | 2026-09-28 | **PATCH**：上行 stall 有了答复 —— `Content-Length` 承诺的请求体没发完时，等待到期回 `408 Request Timeout` + `Connection: close`（此前只由空闲计时器无声收走，nova 的窗口是 120 s，客户端一个状态码都拿不到）。判定刻意窄：等请求头、keep-alive 停放仍是无声关闭。修在 flare 0.3.1（依赖收紧到 `>=0.3.1,<0.4`），nova 显式写出 `read_body_timeout_ms=30_000`。另修一处：CLI 的启动横幅与 `--help` 一直自称 `v0.3.0`（落后 11 个 MINOR），改为读 `nova.version`。两面各有钉子（`test_wire_protocol` 翻转 + `test_cli_unit` 新增）。不含任何 Breaking |
| **4.1.2** | 2026-09-25 | PATCH：`Nova.run` 替带 worker 标记的进程自己打开 `SO_REUSEPORT`（原先只有自带 demo 能多进程跑，第三方 app 的第 2 个 worker 直接 `AddressInUse`）；`nova serve --workers N` 的子进程改用 `NOVA_WORKER=1` 标记。bench 同轮对照：串行车道 1→4 workers 3,612 → 7,636 QPS（2.11×），python lane 18,104 → 25,589（1.41×） | **MAJOR**——V2-17 剩下的那一半：任务队列默认可靠。`TaskBroker` 的 `reliable` 默认由 `False` 翻成 `True`，`enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` 同名改走 reserve → ack，worker 中途被杀不再丢任务；代价是 handler 必须幂等（at-least-once）、`pending()` 不再因「被取走」归零（在飞的任务看 `inflight()`）、两条路径键空间不共用（升级前先排空）；退回旧行为传 `reliable=False`。同批修掉 `QueueWorker` 在可靠 broker 上不 ack 的坑（任务会被重投或卡在 in-flight）；迁移见 docs/migration-guide.md |
| **3.3.0** | 2026-09-24 | MINOR：HTTPS 的并发派发（V2-18）—— `ssl_concurrent=True` 让已建立的连接交给线程，慢 peer 不再拖住后面的客户端（raw lane 实测 2,938 → 127,426 QPS；同一探针在串行服务器上要 11.6s，并发下 212ms）；默认关闭，且只放行全 raw 路由的 app（普通路由会进 Python ⇒ 线程里挂死，故显式拒绝）；不含任何 Breaking |
| **3.2.0** | 2026-09-24 | MINOR：任务队列的可靠路径可按 broker 选 —— `TaskBroker(reliable=True)` 让 `enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` **同名**改走 reserve → ack，调用方一行不改、任务不再因 worker 中途被杀而永久消失；默认仍是 `False`（把默认翻成可靠是 V2-17 剩下的行为变更，留给下一个 MAJOR）；不含任何 Breaking |
| **3.1.0** | 2026-09-23 | MINOR：跨进程扇出的三块拼图补齐——事件总线的 Redis 后端（`nova.events.RedisBus`）、SSE 重放缓冲的跨 worker 镜像（`SseJournalFanOut`）、**WS 房间第一次能跨 worker 扇出**（`nova.ws.WsRoomBus`，依赖上游 flare 0.3 新增的 `WsHubHandler.on_tick`），外加任务队列的可靠 reserve → ack 路径（`TaskBroker.enqueue_reliable` 等，V2-17 的加法半边）；依赖窗口 `flare >=0.3.0,<0.4`；不含任何 Breaking |
| **3.0.0** | 2026-09-23 | **MAJOR**——V2-15：四条安全默认值翻转（会话 cookie 的 `Secure`、`production()` 的 CSP、CSRF token 的常量时间比较、JWT 的 `nbf`），四条退出开关留在原地（`secure=False` / `csp=""` / `constant_time = False` / `verify_nbf=False`）；迁移见 docs/migration-guide.md |
| **2.1.0** | 2026-09-23 | MINOR：V2-10 的判据从「推断」改成「声明」（路由可声明 `python_free=True`），V2-03 的文档半边（`req.scope` 成为第一选择）；不含任何 Breaking |
| **2.0.0** | 2026-09-22 | **1.0.0 冻结以来的第一个 MAJOR**——三条 🟥 收口：默认错误形状改为 RFC 9457 problem+json（V2-01，`Nova.use_legacy_error_bodies()` 为回退）、A2A task 存储脱 dict 进 `TaskTable` 且 `get_task()` 返回 `Task`（V2-13）、graphql resolver 有显式返回契约且 errors 元素统一为对象（V2-14）；迁移见 docs/migration-guide.md |
| **1.1.0** | 2026-09-22 | MINOR：2.0 同批的非破坏性部分先行（Changed 24 / Added 44 / Performance 7 / Fixed 24 / Tests 13），严格向后兼容；11 条 Breaking 留给 2.0 |
| **1.0.0** | 2026-09-07 | **首个稳定版**——0.x 阶段收口：SSE API 改名（`background_sse_stream` → `sync_sse_stream`）、WS 房间事件驱动 hub 模型（`WsRoom` over flare 0.2，旧协作 API 移除）、GraphQL 语义补齐（DataLoader / 变量 / 片段 / 校验 / 自定义 directive / subscription）、OpenAPI 生成器补全 + `/docs` 自动托管、DevTools HTML 面板、gRPC 生态回吸（`nova.grpc`）、异步 ORM 三后端统一 API（`AsyncEngine`，PG/SQLite/MySQL）；两处破坏性变更收口后 API 冻结，自此仅 MAJOR 破坏 |
| **0.13.1** | 2026-09-04 | 分发包运行依赖补齐（bcrypt/jinja2 进 conda run-deps，修复 0.13.0 回归：干净环境内置 hash/模板能力 ModuleNotFoundError→500）+ rattler Overdepending 静态误报结论 + 文档代码块编译门禁收口；纯 PATCH 修复无破坏性变更 |
| **0.13.0** | 2026-09-03 | ORM 按列类型读取层（`nova.orm.TypedRow[T]`：typed getter + from_row + typed_rows）、TestClient 内置 cookie 会话保持、迁移 ADD COLUMN 类型保真（B 层遗留收口）、架构债务 #4 五个最大文件拆分收官（900+ 行清零）、A 层「应用就绪」验证资产（worker 生命周期 e2e + PG/MySQL docker 冒烟）+ GPU/MAX 推理路径验证、MCP 池化代理挂起修复（flare ≥0.1.6）；纯新增 + 修复 + 治理，无破坏性变更 |
| **0.12.0** | 2026-08-31 | 内核轨四项收官：任务执行历史持久化（`nova.tasks.history`，Redis-backed + 状态查询 API）、i18n 管线（`nova.i18n` opt-in 独立包，locale 协商 + 模板本地化）、trace 采样策略配置（`nova.observability.sampler`，对齐 OTel 三采样器）、数据库迁移工具增强（`nova.orm.migration_scripts`，autogenerate 可逆迁移 + versions 目录组织，对齐 Alembic）；纯新增无破坏性变更 |
| **0.11.1** | 2026-08-31 | HTTP/3 GIL 修复：H3 pthread 请求处理期间 `PyGILState_Ensure/Release`（CPython 3.14 freelist 崩溃），构建须 `-Xlinker -lpython3.14`；全量测试 79 passed / 0 failed |
| **0.11.0** | 2026-08-31 | AI Agent 栈补齐（MCP Sampling / McpClient SSE 通知订阅 / A2A 跨进程 e2e / 标准发现端点 / 提示词方法）+ 服务端会话（`nova.session`，签名 Cookie + memory/Redis 双后端）+ 支持政策与 SBOM |
| **0.10.0** | 2026-08-28 | 生产加固四件套（可信代理 / 请求体默认 10 MiB / nosniff 安全默认 / 优雅关闭排空）、架构债务 #1-#6 清理、评价报告建议 #6/#7 |
| **0.9.0** | 2026-08-28 | GraphQL over HTTP 挂载层（POST/GET /graphql）、OTLP SDK 版本号单一来源修复 |
| **0.8.0** | 2026-08-27 | Datastar SSE 超媒体、HTTP/3 (QUIC) 服务端、Redis 任务队列 + 死信队列、Redis 分布式响应缓存、DevTools 运行时自省（/__nova__/* JSON 端点） |
| **0.7.0** | 2026-08-27 | 生产缺口闭环：阻塞 handler 线程池隔离、跨 worker 事件广播、Cron 调度、SSE 断点续传、WSGI/ASGI 网关、纯 Mojo SQLite FFI |
| **0.6.0** | 2026-08-26 | Agent 栈 P0/P1/P2 全线闭环（SSE 流式 + HITL、会话、流水线、多智能体）、全链路 UTF-8 修复、CLI 走 libc system(3) |
| **0.5.0** | 2026-08-19 | OTLP 可观测性导出、异步 ORM（AsyncEngine）、公开性能基准、贡献者治理资产、GitHub Releases 接入 |
| 0.4.1 | 2026-08-18 | 117,614 QPS 性能里程碑、版本号单一来源 |
| 0.4.0 | 2026-08-18 | 治理化基线：SemVer 2.0.0、CI 门禁、生产部署资产 |
| 0.3.0 | 2026-08 | 多 Worker 进程模型、SO_REUSEPORT 内核级分发 |
| 0.2.x | - | ORM、GraphQL、WebSocket、原生序列化 |
| 0.1.x | - | 核心路由树、洋葱中间件、SQLite 集成 |

版本策略与兼容性承诺见 [README 版本段](https://github.com/mojothon/nova/blob/main/README.md)；完整变更明细见 [CHANGELOG.md](https://github.com/mojothon/nova/blob/main/CHANGELOG.md)。
