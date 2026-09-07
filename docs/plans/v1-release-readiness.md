# Nova v1.0.0 就绪度与成熟度评估(2026-09-07)

## Executive Summary

对三个问题的直接回答:①Nova 的功能缺口已收敛——31/31 规划能力与 0.7-0.9 生产闭环全部落地;2026-09-07 拍板把剩余大项(DataLoader 两阶段批执行、异步 ORM 统一 API+池化、WS 房间事件驱动化经 flare 0.2 协同)全部纳入 1.0.0 范围排期实施——其中 DataLoader(两阶段批执行,test_graphql 40→46)与 async ORM(统一 API + SQLite/MySQL 线程池后端,async sqlite 6/6 本机常跑 + async mysql 4 例 docker 冒烟)均已随当日 [Unreleased] 落地,flare 0.2 WS 协同(P4)亦于当日闭环(flare 0.2.0 发布 + nova room.mojo 纯 Mojo hub 重写 + test_wsroom 真连 4/4);仅 .proto 编译器与生态/语言层限制留 1.1/边界(GraphQL subscription、OpenAPI 嵌套 $ref、自定义 directive/校验均已随 [Unreleased] 落地,不再属缺口);②可以用于 web application 开发——这是当前 Mojo 生态中唯一具备完整服务端能力集(HTTP/1.1+H2+H3、TLS、WebSocket、SSE、ORM+迁移、任务、缓存、会话、安全、GraphQL、gRPC、MCP/A2A/LLM、OpenAPI+/docs、TestClient)的框架,0.13.1 全量测试 88 passed / 0 failed / 1 skipped、零弃用警告门禁、Mojo 1.0.0 已正式发布并全面开源(Apache 2.0);③可以推进到 v1.0.0——连续五个发布版本(0.11.0→0.13.1)零破坏性变更、support.md 已预写 1.0 承诺(仅 MAJOR 破坏、API 与行为双承诺、冻结面=顶层导出),建议把 [Unreleased] 中最后一轮计划内破坏性变更(background_sse_stream → sync_sse_stream 改名)作为 1.0.0 的收口一并发布,之后正式激活 1.0 语义化承诺;1.0.0 发布门 = P0-P4 全绿(见 docs/plans/v1-gap-closure-plan.md 决策记录)。

## 一、当前版本状态(截至 2026-09-07)

当前正式版本 0.13.1(2026-09-04 发布),运行于 Mojo 1.0.0 final(2026-08-11 发布)。[Unreleased] 已积攒下一版全部变更:一轮计划内破坏性改名(sync_sse_stream)、GraphQL 语义补齐、OpenAPI 生成器补全(servers 可配/多 security scheme//docs 自动托管)、DevTools HTML 面板、gRPC 生态边界回吸(nova.grpc)+ 对应测试扩网与治理记录。发布纪律成熟:全量测试(0.13.1 实测 88 passed / 0 failed / 1 skipped)、零弃用警告门禁、双层性能门禁(绝对 5000 QPS + 相对基线 30% 硬失败)、mkdocs build、分发包 run-deps(bcrypt/jinja2)闭环,均为 CI 强制(来源:docs/support.md)。

## 二、剩余缺口清单(三类分层)

### A. 框架内已知限制(文档自述;分为"接受边界"与"后续大项")

| 项 | 状态(2026-09-07 拍板后) | 出处 |
| --- | --- | --- |
| GraphQL:自定义 directive、schema 层类型校验、片段级类型条件判断 | **✅ 已闭环(P0-2,commit 2c35eb7)**——静态收集 + schema 层校验 + `schema.directive()` 自定义钩子,test_graphql 40/40;「不支持」注记已随 docs/graphql_http.md「校验语义」转正 | docs/graphql_http.md「查询语言支持」「校验语义」 |
| OpenAPI schema 反射:嵌套 List[struct] items 输出空对象 | **✅ 已闭环(P0-1,commit 337e45b)**——`SchemaComponent` + 嵌套 struct 自动 `$ref`→components/schemas,空名/重名/悬空引用 loud raise(不再静默 `{}`),test_openapi 16→19 | docs/openapi.md;[Unreleased] Added/OpenAPI |
| GraphQL:DataLoader 批执行 | **✅ 已闭环(P2,2026-09-07)**——`schema.batch_loader` 两阶段批执行落地(层收集 → 一次 loader → 按 key 回填),test_graphql 40→46;subscription 不重执行选择集(边界转正) | PLAN A-2b/DS-2;docs/graphql_http.md「批量装载」 |
| WebSocket 房间 = 协作式广播 | **✅ 已闭环(P4,2026-09-07)**——flare 0.2.0 发布(并发事件驱动 WsHub + WsHubRef 跨线程推送),nova pixi 窗口 `>=0.2.0,<0.3`,room.mojo 重写为纯 Mojo hub 房间(peer_id 成员、broadcast 直推无 drain、on_close 自动退房),旧协作 API + `broadcast_to_room` 移除;test_wsroom 真连 4/4;「维持现状」边界结论已改写 | PLAN 第一节;A-3/DS-1 |
| 异步 ORM 仅覆盖 PostgreSQL(asyncpg 后台 loop) | **✅ 已闭环(P3,2026-09-07)**——`AsyncEngine.connect(url)` 统一 API + 三后端:`postgresql://`=asyncpg 事件循环池(原路径),`sqlite:///file.db`=stdlib sqlite3 后台线程池(连接按线程独占,`:memory:` 显式拒绝),`mysql://`=mysql.connector 线程池(ANSI_QUOTES,无 RETURNING → 同连接 LAST_INSERT_ID);test_async_orm_sqlite 6/6 本机常跑 + test_async_orm_mysql 4 例 docker 冒烟;非真非阻塞语义在 docs/orm.md 如实成文 | A-4/DS-3;docs/orm.md「异步 ORM」 |
| gRPC:无 .proto 编译器,protobuf 消息用手写 wire codec(ProtoWriter/ProtoReader) | 拍板 DS-2:**排 1.1**;1.0 以增强文档边界 + 可复用校验件发布 | A-6/DS-2;docs/grpc.md |
| 部分能力测试需外部依赖(docker PG/MySQL/redis、asyncpg),CI 无外部依赖环境按 SKIP 出口 | 设计如此,有 db_smoke/冒名镜像离线路径 | PLAN 治理;db_smoke.sh 头注释 |

### B. 有意外置、由生态包承载(选型时知晓,非内核缺陷)

OAuth2 服务端(nova_oauth)、SaaS 多租户参考模式(nova_starter,含 tenant_middleware 安全契约)、完整业务样板与 LLM/Agent 演示(nova-demo)。内核只保留扩展点(中间件链/req.di/sys 槽位/独立包窗口)。

### C. Mojo 语言与生态层(非 Nova 可解,但影响生产选型判断)

官方 std 面向 HPC/AI,对 web 应用严重薄弱:无 HTTP/网络/socket/TLS/JSON/数据库模块,异步仅低层原语(asyncrt),模式匹配与 union 仍在路线图——Nova 正是这一缺口的唯一系统化补齐者。工具链 2026-08-18 全面开源(Apache 2.0 + LLVM 例外),商用无障碍;但编译器外部贡献流程 2026 年内才开放、conda 包生态早期(须 pin 编译器版本)、Windows 原生支持历史上缺失(需对 1.0 现状单独核实)、"Mojo 用于生产 web 服务"的公开先例 2026-09 仍极稀缺。Mojo 无 wasm target ⇒ Nova WASM 方向已正式关闭。外部背景来源:Modular 博客(2026-08-11/08-18)、mojolang.org std 文档、Lightbug HTTP/mojo.httpx 社区项目 README、friday-go Mojo 1.0 深度解析(2026-08-18)。

## 三、能否用于 web application 开发:可以

可用能力面(0.13.1 全可用,均有真实回归网):HTTP/1.1 + H2-over-TLS + HTTP/3(QUIC)、TLS/自签、多 worker SO_REUSEPORT(单 worker 92,690 / 4 worker 339,097 QPS,0.13.1 裸热路径基线,2026-09-07 采集)、WebSocket、SSE(含 Last-Event-ID 断线续传)与 Datastar 超媒体、静态文件、Jinja2 模板、会话(签名 Cookie+内存/Redis)、安全(CSRF/hash/headers/JWT)、ORM(SQLite FFI 纯 Mojo / PG / MySQL + TypedRow + 迁移 diff)、异步 PG 引擎、任务(队列/cron/历史/Redis broker + DLQ)、缓存(内存/Redis 跨进程分布式)、GraphQL(查询语言补齐态)、gRPC(业务+health 组合)、MCP server/client、A2A、LLM provider(MAX 本地 + 远程 API)、OpenAPI 生成 + 自动托管 /docs、内置中间件体系与全局异常处理、请求级 DI 覆盖、TestClient、阻塞 handler 线程池隔离、跨 worker 事件总线、WSGI/ASGI 网关、i18n、observability(OTLP/metrics)、DevTools HTML 调试面板、CLI 脚手架。

生产使用的事实边界(如实告知):框架热路径与三层生态应用(nova-demo/nova_oauth/nova_starter)是已验证形态;编译产物跨机运行需显式导出 CONDA_PREFIX/MODULAR_HOME/LD_LIBRARY_PATH/PYTHONHOME,或走 docker 分发(deploy/bench-repro 已给出镜像供应链范式);异步热点优先走 PG + AsyncEngine;WS 房间重实时场景接入外部 pub/sub;Mojo 1.0 系编译器升级先跑全库迁移 + 门禁再 bump(仓库既有流程)。结论:作为服务端 Web 框架成熟可用;作为"Mojo 生态首个吃螃蟹者"的风险(生态早期、先例稀缺、编译器治理未开)由采用者权衡——缓解物已齐备:88 项回归网、迁移矩阵、复现基准包、LTS/SLA 书面承诺。

## 四、是否可以指定到 v1.0.0:可以,且就绪度高

支持证据:①语义化纪律已成型——0.12.0 起版本条目强制独立 Breaking Changes 块,0.10→0.11 之后连续五版(0.11.0/0.11.1/0.12.0/0.13.0/0.13.1)官方 release notes 均标注"无破坏性变更";②docs/support.md 已预写 1.0 承诺条款(不兼容变更只在 MAJOR 引入;MINOR/PATCH 严格向后兼容,API 与行为双承诺;公共 API 冻结范围 = nova 包顶层导出面),即"1.0 是什么"早已定义;③能力主线无未落地项——PLAN 31/31 全部完成;2026-09-07 拍板后的实施序列已全部落地——DataLoader(P2)、async ORM(P3)、flare 0.2 WS(P4)当日闭环,不构成范围不确定性;仅 .proto 编译器(A-6)按拍板排 1.1;④外部不确定性已消除——Mojo 1.0.0 发布并开源,分发包 run-deps 闭环,发布流水线 0.5.0→0.13.1 十八个版本演练成熟。

建议的三步收口动作(2026-09-07 评估):

1. 把 [Unreleased] 的最后一轮计划内破坏性变更(sync_sse_stream 改名)并入 1.0.0 发布,作为 0.x 阶段的破坏性收口,一次性冻结公共 API。1.0.0 之后 sync_sse_stream 即成为长期 API。
2. 1.0.0 发布物按既有流程执行:VERSION/pixi.toml/recipe 三处同步、[Unreleased] 归档、release notes 兼容性段宣告"自此仅 MAJOR 破坏"、迁移矩阵封存 0.x 全段、docs/version.md 与 README 版本位刷新。
3. 把拍板后仍属 1.1/边界的项目(.proto 编译器、生态与语言层限制)以"1.0 已知限制"正式固化进文档(而非按缺陷对待),并在 PLAN/README 明示冻结面与限制清单,防止 1.0 后被当作未修缺陷质疑。

结论:可以指定到 v1.0.0——框架成熟度、稳定性记录与生态时机(自家 Mojo 1.0.0 同月正式化)三者兼备;前置条件两项:一是把计划内破坏性变更收口进 1.0.0,二是 P2/P3(DataLoader/async ORM)已实施完毕、P4(flare 0.2 WS)按执行序实施完毕,此后严格兑现 MAJOR-only 破坏的语义化承诺。

## 五、References

本地事实源(仓库内):PLAN.md(能力清单、收尾清单、缺口四类、治理记录)、CHANGELOG.md([Unreleased] 与各版本 Breaking 块)、docs/support.md(版本策略/LTS/SLA/发布门禁)、docs/graphql_http.md:67、docs/grpc.md、docs/benchmarks.md(第三方可复现基准章)、deploy/bench-repro/README.md、VERSION(0.13.1)。

外部背景源:

1. [Modular 26.5: Mojo 1.0 is here!(Modular 官方博客, 2026-08-11)](https://www.modular.com/blog/modular-26-5-mojo-1-0-is-here)
2. [Modular 官方博客:开源公告与收购信息(2026-08)](https://www.modular.com/blog)
3. [Mojo 官网 mojolang.org](https://mojolang.org/)
4. [Mojo 1.0 标准库文档(37 包,无 HTTP/网络模块)](https://mojolang.org/docs/std/)
5. [Mojo runtime/asyncrt 文档(低层并发原语)](https://mojolang.org/docs/std/runtime/)
6. [Oflight: Mojo 开源 Apache 2.0 解析(2026-08-21)](https://www.oflight.co.jp/en/columns/mojo-open-source-apache-2-license-2026)
7. [Friday-go/PFinalClub: Mojo 1.0 深度解析(2026-08-18)](https://friday-go.icu/dev/backend/mojo/mojo-1-0-release-2026)
8. [Lightbug HTTP(GitHub, Mojo 社区另一 HTTP 框架)](https://github.com/Lightbug-HQ/lightbug_http)
9. [tamnd/mojo.httpx(GitHub, 佐证标准库无网络/TLS)](https://github.com/tamnd/mojo.httpx/)
10. [Qualcomm 收购 Modular 公告(2026-06-24)](https://www.qualcomm.com/news/releases/2026/06/qualcomm-to-acquire-modular)
