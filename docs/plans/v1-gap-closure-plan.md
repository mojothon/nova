# Nova v1.0.0 缺口清除执行计划(2026-09-07)

## 背景与决策

`docs/plans/v1-release-readiness.md` 评估结论 + 用户拍板:**先消除「框架内已知限制」A 类清单,再发布 1.0.0**。本文档基于 2026-09-07 对 4 个调研子代理 + 本人对 `gen.mojo`/`room.mojo`/`app.mojo`/`async_engine.mojo`/`orm/__init__.mojo`/`grpc/__init__.mojo` 的代码级复核,给出逐项方案、改动面、依赖、档位与执行序。事实引用一律带文件证据;凡属设计判断均显式标注。

关键外部事实:flare 0.1.6 是本仓库的编译产物依赖(pixi `flare>=0.1.0,<0.2`),源码在兄弟仓库 `/home/rontom/mojo_project/flare/src/flare/`。nova 的 WS 封装在 `src/nova/ws/`(独立包,非 `nova.http`);`nova.grpc` re-export flare.grpc。

## 分项方案

### A-1. GraphQL:类型校验、片段级类型条件、自定义 directive(nova 内,纯增量)

**✅ 已落地(2026-09-07,P0-2,commit 2c35eb7)**:静态收集替换无条件展开——`GraphQLSchema._collect_group` 递归收集,fragment spread / 内联类型条件按当前对象类型决定并入或整组丢弃;schema 层校验(未知嵌套字段/scalar 子选择/未知 fragment/类型/directive 名、错位 directive 均报错短路 data null);自定义 directive `schema.directive(name, locations, handler)`(handler 返回真值即丢弃节点);export_state/from_state 同步 custom_directives。docs/graphql_http.md「校验语义」成文。本节原方案保留为设计记录。

现状(证据):
- 类型树完整:`ObjectType`/`EnumType`/`InputType` 注册 API(types.mojo:407/425/435/446/466)、`FieldDef`(types.mojo:263)已带返回类型;但执行期字段解析只做名字匹配(`get(fields_map, field_name)`,types.mojo:605;嵌套 `_filter_item`:679),名字不存在也不报校验错。
- 片段展开在 types.mojo `_expand_selections`:106,`@skip/@include` 应用在 `_directives_allow`:175-195 / `_filter_directives`:198。自定义 directive:解析器接受任意 directive 名(parser.mojo:257-273),执行只认 skip/include——其余目前静默忽略,需改为"未注册即校验错误"。
- 片段级类型条件 `... on Type`:parser 已解析(有证据:2026-09 版 Added 记录"内联片段类型条件简化:无条件并入"),但"有类型条件"时的判断是简化处理;需改为按 node 类型做条件过滤(条件类型==目标字段所在类型或其实现的接口时并入,否则跳过)。

方案(一组改动,集中于 types.mojo + parser.mojo + http.mojo):
1. 校验:执行前先走一遍"解析树 × schema"静态校验(未知字段名、未知 directive、directive 参数类型、类型条件无意义),失败返回 GraphQL 错误(带路径与位置),不进入执行。FieldDef/InputType 现有元数据足够支撑名字级与标量类型级校验。
2. 片段级类型条件:展开时以当前选择集的 object type 为判据,条件不匹配的 selection 整组跳过(与 @skip/@include 同层)。
3. 自定义 directive:新增 schema 注册 `directive(name, locations)` + 每 directive 一个编译期/运行期钩子(参数经 variables/常量解析后应用);至少覆盖字段/片段位置。skip/include 保留为内置。

改动面:parser.mojo(类型条件保留语义)、types.mojo(校验遍历 + directive 分发 + 条件过滤)、http.mojo(错误透传格式)、docstring 去"不支持"注记。新增测试 8-12 条(test_graphql.mojo / test_graphql_http.mojo 扩节)。

风险:低-中。注意把"名字匹配不校验类型"的旧注记从 `docs/graphql_http.md` 移除并在 CHANGELOG Added 记录(从"已知限制"转正为能力,属于 1.0 文档义务)。

### A-2. GraphQL:subscription 操作(经 SSE;nova 内,1.0.0 前最大项)

**✅ 已落地(2026-09-07,[Unreleased])**：解析器补 `subscription` 操作字;`GraphQLSchema.subscription(name, return_type, poller)` 注册 + `subscribe(query, op, context)` 静态收集三形;HTTP 层经 `background_stream_response` 开 SSE 轮询流(`subscription_poll_ms`/`subscription_max_ms` 调参,`queue.Full` 断连清理)。DataLoader 批执行随后落地(P2,见 A-2b)——subscription 不重执行选择集,两者互不冲突。本节原方案(轮询器自组装 payload、不做选择集重执行)与落地一致,保留下述作为设计记录。

现状(证据):解析器只认 query/mutation 操作字(parser.mojo:407/412,`subscription` 会回落 query);执行器 `execute_operation`(types.mojo:515-628)只有单次响应语义。HTTP 层薄(http.mojo:88-93 per-request context dict)。长连接推送件已具备:`nova.http.streaming.background_stream_response`(streaming.mojo:172)、SSE 模块(sync_sse_stream:197 / heartbeat_sse_response:377 / SseReplayBuffer:491)。WS 是独立服务器(nova/ws/,`run_ws_server`:42,不自带端口路由),不与 HTTP 路由集成——WS 通道成本显著高于 SSE 通道。

方案:GraphQL-over-SSE 订阅,HTTP 单入口。
1. schema 新增订阅域:注册 `subscription_resolver`(事件类型 + 初始 payload 构造)。
2. parser/types:操作字 `subscription` + 顶层选择集支持。
3. HTTP 层:检测 operationType=subscription → 返回 `text/event-stream`;事件模型走拉取:框架在后台流循环中调用用户提供的 `on_poll(ctx, since)`(返回增量事件列表,Mojo 同步模型下的务实形态),并逐条发 `event: <name>` / `data: <payload>`;支持 `SseReplayBuffer` 断线补发与心跳。
4. 文档:订阅现经 SSE;WS 通道列为后续。

改动面:types.mojo(订阅注册+执行器分支)、http.mojo(SSE 长连接路径)、streaming 复用;测试:test_graphql_http 扩 subscription 场景(TestClient 对 SSE 流的读取)。

风险:中。Mojo 同步下"订阅事件源"只能是轮询或回调线程入队(nova.ws WsRoom 队列同构可复用模式);需明确帧结束/客户端断开/超时的清理路径。订阅路径不做 DataLoader(两阶段批执行只作用于 query/mutation,见 A-2b 落地)。

### A-2b. DataLoader 批执行(**✅ 已落地 2026-09-07,[Unreleased];拍板 DS-2 进 1.0**)

现状(证据):执行器单遍解析树自上而下执行(types.mojo:515-628),resolver 签名无"暂挂/批回收"通道。真 DataLoader = 层间 batch flush + 值替换,需要执行模型改造为可两阶段——与 subscription 执行器改造同源但更大,单独推进。

**拍板(DS-2,2026-09-07)**:两阶段批执行**纳入 1.0.0**(替代原"建议 1.1"建议),执行器改造与订阅执行器统一设计,排在 async ORM(P3)之前。实施前可先落地请求级缓存助手 + 文档化批查询模式(PLAN 第一节"仍不落地"注记随拍板改写)。docs/graphql_http.md 边界段需在实施后同步转正。

**落地(2026-09-07)**:`schema.batch_loader(type, field, key_field, loader)` + 执行器层收集(`_resolve_layer_batch`,缺字段父对象收集去重 key → 一次 loader 调用 → 按 key 回填)→ 常规过滤/子选择/字段级 resolver 正交叠加;loader 抛错按整批无值(不产生执行错误),原值优先。query/mutation 生效;subscription 不重执行选择集(边界文档转正)。docs「批量装载(DataLoader,两阶段批执行)」成文;test_graphql 40→46(6 例:列表层一次调用/去重+部分覆盖/单对象/已有字段跳过/抛错缺席/缺 key 缺席),HTTP 层回归零破坏。

### A-3. WebSocket 房间:协作式广播 → 事件驱动广播(**✅ 已落地 2026-09-07,[Unreleased];拍板 DS-1 进 1.0**)

**拍板(DS-1,2026-09-07):纳入 1.0.0 前置**——flare 0.2.0 协同进 1.0(需 flare 仓库排程),nova.ws 重写随之进 1.0;原 PLAN 边界段「维持现状、不改代码」(2026-09-04 注记)随拍板改写。

现状(证据):flare.ws 1.6 模型 = 每连接一个阻塞 handler 循环(flare/ws/server.mojo:546-570),`WsServer` 不持有任何连接注册表、无 `send_to(peer)`/广播 API、无断连回调(唯一信号是 handler 在 `recv()` 时读到 0 字节抛 `NetworkError`)、无心跳。`WsConnection` 是 Movable 非 Copyable,线程不共享。nova 的 `WsRoom`(room.mojo:141-239)以 peer 地址(ip:port)为成员键、Python dict 挂 `sys._nova_ws_rooms/_queues`、靠每个 handler 主动 `drain()` 才送达——所有限制(静默对端收不到、死连接不清理、per-process)都源自 flare 连接模型。

方案:flare 0.2.0 提供连接管理面(nova 无法在窗口内绕过):
1. flare 新增:`WsServer` 持活跃连接注册表(peer → connection handle),线程安全;`send_to(peer, frame)/broadcast(payload)`;断连回调(`on_close(peer, code)`)或每连接 `is_open()` 探针 + 可选 ping/pong 心跳线程(间隔可配);h1 阻塞模型改为每连接读循环由服务器接管(事件回调 trait,与现有 `WsHandler.on_connection` 单线程共享注册表路径对齐,flare 注释已留 room registry 位:server.mojo:477-493/622-647)。
2. nova 侧:重写 `nova.ws.room`——成员注册表走 flare 新 API(真身份而非 ip:port 字符串),`broadcast` 直接推送(无需 drain),断连自动退房,心跳清理死连接。保留 Python dict 结构只作跨 handler 桥则无必要——直接持有连接句柄。per-process 边界维持(跨进程 fan-out 用 nova 既有跨进程事件总线或 Redis 桥,文档注明)。
3. 版本窗口:nova pixi 依赖 `flare` 窗口收窄/升级至 0.2 系,跑全量回归(flare 破坏面由 flare 侧 CHANGELOG 迁移指南负责,nova 只吃新 API)。

**落地(2026-09-07,flare 0.2.0 发布 + nova 重写)**:
- **flare 0.2.0(2026-09-07 发布 prefix.dev mojo-force)**:`WsHub` 并发事件驱动 WS 服务器(server.mojo:823-1480,注释明标 flare 0.2)——每 peer owner 线程 + 线程安全出站队列(`WsHubCore` 注册表 register/unregister/enqueue/drain/broadcast_wire/peer_count/connection_ids),`WsHubHandler` trait(`on_open`/`on_message`/`on_close`,经 cb_lock 串行化),`WsHubRef` 跨线程 `send_text`/`send_binary`/`close_peer`/`broadcast_text`/`broadcast_binary`;`flare.ws` 顶层导出。v1 限制:无 server-driven 心跳、`close()` 不强制活跃 peer 断开(文档化,0.2.x 候选)。
- **nova 侧**:flare 依赖窗口 `>=0.2.0,<0.3`;`nova.ws` 顶层导出 hub 四件;`WsRoom` 重写为 hub 房间——成员=hub `peer_id`(真身份,非 ip:port)、join 幂等/leave no-op/broadcast 直推(deliver-or-drop)、on_close 自动退房。**纯 Mojo**:hub 回调运行于 flare pthread,Python interop 从 Mojo pthread 调用在 Python 3.14 下崩溃(实测),故房间状态不用 `sys` dict;join/leave/broadcast 设计为回调内使用(flare 串行化回调 → 无锁),跨线程推送经线程安全 `WsHubRef`。`broadcast_to_room` 全局函数移除(纯 Mojo 无进程级状态来源)=1.0 planned breaking。docs/websockets.md 房间章重写(协作 drain → 事件驱动直推);tests/test_wsroom.mojo 重写 4/4 真连(fork-and-serve 双 peer:静默对端被直推/MEMBERCOUNT 房内人数回显/断连自动退房计数回落/房间隔离/churn 存活),零警告。

改动面:flare(server.mojo/连接模块,较大)+ nova(room.mojo 重写 ~250 行)+ run_tests 新增 WS 广播回归(真连两客户端,断连清理、心跳剔除)。

风险:中-高(跨仓库、需 flare 0.2 先行发布;破坏 flare 公开面需 flare 侧 Breaking 流程)。这是清单中唯一**不能由 nova 单方闭环**的项——须与 flare 仓库排程协同。

### A-4. 异步 ORM 扩展 SQLite / MySQL

**✅ 已落地(2026-09-07,P3)**——按拍板 DS-3「统一 API + 池化即闭环」交付:`AsyncEngine.connect(url)` 由 URL scheme 分发三后端(`postgresql://` → asyncpg 事件循环线程 + asyncpg 原生池,原路径零变化;`sqlite:///file.db` → stdlib sqlite3 于后台线程池,连接按工作线程独占、`?` 占位符原样、`:memory:` 显式拒绝;`mysql://` → mysql.connector 于同款线程池,连接按线程独占、每连接会话 ANSI_QUOTES、`?`→`%s`)。方言差异引擎内部消化:`comptime_mysql_column_defs[T]` 按后端生成 DDL 列定义(MySQL:id `BIGINT NOT NULL AUTO_INCREMENT` + 尾部 `PRIMARY KEY`,余列复用 PG 类型映射);MySQL 无 RETURNING → `async_save`/`async_delete_by_id` 在同连接经 `SELECT LAST_INSERT_ID()`/驱动受影响行数取值(单工作单元,避免两次调用落在不同工作线程读到错 id)。测试:新增 `tests/test_async_orm_sqlite.mojo`(run_tests.sh §80,本机零外部依赖常跑)6 例 + `tests/test_async_orm_mysql.mojo`(db_smoke.sh 第 3 步,docker MySQL8)4 例;PG 由既有 `test_async_orm.mojo` 回归,同步 ORM 全回归零破坏。docs/orm.md「异步 ORM」章重写为三后端矩阵 + 诚实语义(async_exec 返回值后端惯例 / 非真非阻塞 / `:memory:` 限制)。本节原方案保留为设计记录。

**拍板(DS-3,2026-09-07):统一 API + 池化即闭环**——接受「文档化统一 `async_*` 面 + 连接池/后台线程收益」为 1.0 交付语义(非真非阻塞),SQLite/MySQL 纳入 1.0 扩展(排在 DataLoader 之后)。

现状(证据):`AsyncEngine`(async_engine.mojo:206-446)仅 PG(asyncpg),自述"each async_* call blocks the caller… benefit is at the pool layer"(async_engine.mojo:41-45)——即 API 是同步阻塞调用、价值在连接池/事务内多语句,不是非阻塞。驱动矩阵:`SQLiteDriver`/`SQLiteFFIDriver`(nova.orm.sqlite / sqlite_ffi)、`PostgresDriver`、`MySQLDriver`(nova.orm.mysql)、`ConnectionPool`(nova.orm.pool)。

方案:把 AsyncEngine 泛化为 URL → 驱动分发,统一 `async_*` API:
1. PG:维持 asyncpg 路径。
2. SQLite:新增异步后端 = 后台线程池(或单后台线程 + 队列)执行 sqlite3 同步驱动,连接按线程;收益诚实标注:池化复用 + 调用线程不长期占用 flare worker 语义(仅当线程池满),对单文件库收益有限,主要价值在 API 统一与迁移(PLAN #9 的 async_* 面覆盖全库)。
3. MySQL:现有驱动若为纯同步 Python(如 PyMySQL/psycopg 系),同 SQLite 线程池方案;若选 async 驱动(asyncmy)则复用 asyncpg 的 loop-thread 模式。按现有 MySQLDriver 实现决定(实施时读 mysql.mojo 确认)。
4. 测试:pg docker 已有(db_smoke);sqlite async 可本机回归(SKIP 例外降到最小);mysql 走 docker 冒烟。

改动面:async_engine.mojo 抽象 + 每驱动适配 + __init__ re-export + 测试 6-10 条。

风险:中。诚实结论先行:SQLite"异步"的真实收益有限,本项主要诉求是 API 面完整 + 文档不再说"仅 PG"。拍板已接受「文档化统一 API + 池化」为 1.0 语义(DS-3);真非阻塞在 Mojo 同步模型下不可达(编译期),如实文档化即可,不设边界回退。

### A-5. OpenAPI:嵌套 List[struct] items 空对象

**✅ 已落地(2026-09-07,P0-1,commit 337e45b)**——走方案 2:`SchemaComponent` + `schema_component[T]()` 注册,嵌套 struct 自动 schema 从内联改为 `$ref` → `#/components/schemas/<short-name>`;`emit_openapi_json(component_schemas=...)` 对空名/重名/悬空引用 loud raise(不再静默 `{}`)。1.0 验收线达成。本节原方案保留为设计记录。

现状(证据):`struct_json_schema[T]`(gen.mojo:655-709)用 Mojo 内建 `reflect[T]`(field_names/field_types/field_count,comptime 展开),单字段 `_prop_for_field[F]`(712-721)把类型名 `reflect[F].name()` 当字符串,`_json_type_of`(724-755)文本启发式映射:含 `.` 的模块限定名(自定义 struct)返回 `{}`(753-754);List 分支(734-746)对内层 struct 同样得 `{}` 而落回默认 items `{}`。emit_openapi 的 `components` 目前只有 securitySchemes(gen.mojo:274),无 schemas 聚合点。根因是**字符串启发式 + 反射无法从 `List[X]` 解出 X 类型**做递归——Mojo 1.0 reflect 无嵌套解构。

方案(两级):
1. 勘查先行:flare 侧有 comptime spec generator(gen.mojo 自述"Unlike flare's…",第 1-13 行),若 flare 已实现递归结构反射则照搬其类型解构技巧,在本仓可解时直接内联递归(items = 内层 struct 的完整 object schema)。
2. 若 Mojo 限制确认无解(证据充分后):引入显式 schema 注册 + $ref 引用——新增 emit 端 `components/schemas` 聚合 + `register_component[T]` 注册 API;反射遇 `List[含点类型]` 时 items 输出 `{"$ref": "#/components/schemas/<短名>"}`;未注册的嵌套 struct 在 emit 时报**明确错误**(消除静默空对象),文档更新注册要求。

改动面:gen.mojo + emit 端 + 注册 API + 测试(反射单元 + emit 端到端)。1.0 验收线:**不再静默输出空对象**(要么递归展开,要么 $ref,要么显式报错)。

风险:低-中(取决于 Mojo 类型解构能力勘查结果)。

### A-6. gRPC:.proto 编译器(**拍板定 1.1**,2026-09-07;1.0 以增强文档边界)

现状(证据):`nova.grpc/__init__.mojo:79-83` 明示 "proto3 without codegen… hand-written with ProtoWriter/ProtoReader";flare.grpc 的 reflection v1alpha 属运行时反射协议,不带 .proto 文本解析器。

方案评估:纯 Mojo proto3 词法+语法+语义校验+codegen 是全新大模块(估计 3-5 个子模块、1500-3000 行 + 测试网),且 codegen 产物形态(生成 .mojo 代码?运行时描述表?)需先设计;Mojo 编译期 codegen 目前无成熟路径(无宏系统/无模板引擎生成源码进构建的官方范式)。生态早期阶段手写 wire codec + 文档约定仍是合理姿态。

1.0 前替代:把"自管默认值省略策略"从注释升级为**可复用校验件**(descriptor 描述表 + wire 往返自检 helper),并在 docs/grpc.md 固化"无 .proto 编译器"为明确设计决策(非欠账)与迁移路径。真编译器排 1.1(独立主题)。

### A-7. CI/测试外部依赖 SKIP(维持,非代码缺口)

现状(证据):db_smoke.sh / run_tests.sh 门禁对 docker PG/MySQL/redis、asyncpg 缺省 SKIP;0.13.1 全量 88 passed / 0 failed / 1 skipped。这是**测试资源约束**,不是框架功能缺口;1.0.0 发布质量不依赖本机 CI 跑 docker(有 db_smoke/冒名镜像离线路径)。

处置:维持;仅在各主题 CHANGELOG/Docs 记录。不设任何代码工作。

## 执行序与依赖拓扑

依赖关系:None 可并行,但单作者按主题串行更稳(仓库既有节奏:一版一主题 + 治理完备 + 零警告门禁)。

执行批次(2026-09-07 拍板后;已执行部分标注 ✅):
- **P0-1 ✅ 已落地**(2026-09-07,commit 337e45b):A-5 OpenAPI 嵌套 List[struct] items via SchemaComponent($ref + loud raise),test_openapi 16→19。
- **P0-2 ✅ 已落地**(2026-09-07,commit 2c35eb7):A-1 GraphQL 校验/片段条件/自定义 directive,test_graphql 40/40。
- **P1 ✅ 已落地**(2026-09-07,commit 2c35eb7):A-2 GraphQL-over-SSE subscription,test_graphql_http 12→15。
- **P2(已落地 ✅)**:A-2b DataLoader 两阶段批执行(拍板进 1.0,见 DS-2)。
- **P3(已落地 ✅)**:A-4 异步 ORM 统一 API + SQLite/MySQL 线程池后端(拍板口径=统一 API + 池化,见 DS-3;本地实测:async sqlite 6/6、async mysql 4 例 docker 冒烟、同步 ORM 全回归零破坏)。
- **P4 ✅ 已落地**(2026-09-07):A-3 WS 房间事件驱动化(flare 0.2.0 发布 + nova pixi 窗口 `>=0.2.0,<0.3` + room.mojo 纯 Mojo hub 重写 + test_wsroom 真连 4/4,详见 A-3 落地段)。
- **1.1 排期项**:A-6 .proto 编译器(拍板定 1.1,见 DS-2)。
- 恒定:A-7 维持。

每批完成后:CHANGELOG([Unreleased] Added/Breaking 对齐)、docstring 与 docs 去"限制/不支持"注记、run_tests.sh 新节、零警告门禁全绿,再进下一批。

## 1.0.0 发布门

1. P0-P4 全绿(拍板后范围:P0-1/P0-2/P1 已 ✅;DataLoader(P2)、async ORM(P3)已 ✅;flare 0.2 WS(P4)已 ✅,2026-09-07 落地)+ A-7 记录;.proto 编译器(A-6)按拍板排 1.1,不在 1.0 门内。
2. [Unreleased] 最后一轮 planned breaking(sync_sse_stream 改名)与各 Added 一并归档为 1.0.0。
3. 原 v1-release-readiness.md 三步收口(版本同步、迁移矩阵封 0.x、已知限制清单固化)照旧执行。

## 决策记录(2026-09-07 下午用户拍板,已定案)

- **DS-1(WS 房间)**:拍板选 (a)——**纳入 1.0.0 前置**。A-3 需要 flare 0.2.0 先行(跨仓库协同),1.0 时间线随 flare 0.2 排程;nova.ws 重写进 1.0,PLAN 边界段「维持现状」注记随此改写。
- **DS-2(.proto 编译器 / DataLoader)**:拍板——**DataLoader 两阶段批执行进 1.0**(A-2b 前移,排在 async ORM 之前;与订阅执行器统一设计);**.proto 编译器 1.1**(A-6 保持 1.1,1.0 以增强文档边界 + 可复用校验件发布)。
- **DS-3(异步 ORM SQLite 语义)**:拍板——按文档化**「统一 API + 池化」交付即为闭环**(A-4 纳入 1.0),不要求真非阻塞。

执行序(拍板后):P0 OpenAPI→GraphQL 校验/条件/directive(P0-1/P0-2 ✅)→ P1 subscription ✅ → DataLoader(P2 ✅)→ async ORM(P3 ✅)→ **flare 0.2 WS(P4 ✅ 2026-09-07)→ 1.0.0 发布门**。P4 为跨仓库协同项,已于 2026-09-07(flare 0.2.0 发布当日)落地。至此 P0-P4 全绿,剩余 = 发布门三步收口([Unreleased] 的 sync_sse_stream 改名 + 各 Added 归档为 1.0.0、版本同步、迁移矩阵封 0.x、1.0 已知限制固化,见 v1-release-readiness.md)。

## 参照文件

PLAN.md(缺口四类段落)、docs/graphql_http.md:67、docs/grpc.md、docs/benchmarks.md、src/nova/graphql/{parser,types,http}.mojo、src/nova/openapi/gen.mojo、src/nova/ws/{app,room}.mojo、src/nova/orm/{async_engine,__init__,mysql}.mojo、src/nova/grpc/__init__.mojo、flare 源码(/home/rontom/mojo_project/flare/src/flare/ws/server.mojo)。
