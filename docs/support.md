# 支持政策与维护承诺 (Support Policy & LTS)

本文档是 Nova 框架对使用者的**书面支持承诺**，与 [README 版本段](https://github.com/mojothon/nova/blob/main/README.md)、[发布策略](release.md)、[SECURITY.md](https://github.com/mojothon/nova/blob/main/SECURITY.md) 一脉相承。商业团队在做技术选型时，可据此评估框架的长期可维护性。

## 一、版本策略

Nova 自 0.4.0 起遵循 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)：

- **MAJOR (X.0.0)**：存在不兼容 API 变更时递增，随发布提供迁移指南。
- **MINOR (0.X.0)**：以向后兼容方式新增功能时递增。0.x 阶段（1.0.0 之前）MINOR 可包含不兼容变更，但必须在 release notes 中逐条标注，并在 [迁移指南](migration-guide.md) 中给出升级路径。
- **PATCH (0.0.X)**：向后兼容的缺陷修复时递增，保证不引入破坏性变更。
- 版本号单一来源为根目录 `VERSION` 文件；`pixi.toml`、README 徽章、docs 与 recipe 必须与之同步。

**1.0 起（1.0.0，2026-09-07 激活）**：不兼容变更只在 MAJOR 递增时引入；MINOR 与 PATCH 严格向后兼容（API 与行为双承诺），公共 API 冻结范围以 `nova` 包顶层导出面为准。0.x 阶段的全部破坏性变更（含 1.0.0 收口的最后两处）已封存于 [迁移指南](migration-guide.md)。

## 二、支持窗口

| 阶段 | 支持内容 | 窗口 |
|------|----------|------|
| 当前 MINOR | 新功能、缺陷修复、安全修复、文档 | 至下一 MINOR 发布 |
| 上一 MINOR | 严重缺陷修复、安全修复 | 至下下 MINOR 发布（约一个发布周期） |
| 更早版本 | 不提供主动支持 | 建议升级；发布时在 release notes 标注 |

**升级通道**：`pixi add nova -c https://prefix.dev/mojo-force` 拉取新版本；[迁移指南](migration-guide.md) 覆盖 0.x 阶段全部破坏性变更与机械性迁移步骤。

## 三、安全更新承诺

漏洞处置遵循 [SECURITY.md](https://github.com/mojothon/nova/blob/main/SECURITY.md)（GitHub 私有漏洞报告 + 安全修复发布流程）：

- **响应目标**：安全报告 72 小时内确认并给出处置计划。
- **严重漏洞**：发布 PATCH 修复，release notes 与 CHANGELOG 同步公告；修复版本上传 prefix.dev `mojo-force` 频道。
- **供应链**：依赖锁定于 `pixi.lock`，发布构建锁定 `recipe.yaml` 依赖区间；CVE 审计见 [SBOM / 依赖清单](https://github.com/mojothon/nova/blob/main/DEPENDENCIES.md)。

## 四、发布节奏

- **功能 MINOR**：按需发布——`[Unreleased]` 累积 1 个里程碑或 2+ 独立功能后发布（历史节奏约 1 个/周）。
- **安全 PATCH**：即时发布，不受发布节奏约束。
- **发布门禁**：全量测试（5.0.0 实测 131 passed / 0 failed / 0 skipped；**基线会随版本增长，以 `pixi run test` 的实际输出为准**，别把某个 passed 数字当成阈值）、零弃用警告、双层性能门禁（绝对 5000 QPS + 相对基线 30% 硬失败）、`mkdocs build --strict` 通过 —— **四项在 `ci.yml` 里都有对应 job**（2026-09-28 起新增 `docs-build`）。

  ⚠️ **但「CI 绿勾」当前不等于「门禁跑过」**（2026-09-28 核实）：本仓库的 GitHub Actions **从未成功启动过一次 job** —— 最近 200 次 run（2026-08-31 起）结论全是 failure，失败 job 的 `steps` 为 0、3 秒内结束、日志 blob 不存在，annotation 写的是

  > The job was not started because recent account payments have failed or your spending limit needs to be increased.

  即**账号付款失败 / 支出限额**导致 GitHub 拒绝派发 runner —— 与代码无关，也与 workflow 写得对不对无关。**账单修好之前，这些门禁只在本地生效**：发版前请本地跑全量 + 零弃用警告 + `gate-hotpath` + `mkdocs build --strict`，**不要看 Actions 页面下判断**。（这与上面 favicon 那次正好相反的一次对照：那时是「文档说 CI 有、实际 ci.yml 里没有」，这次是「ci.yml 里有、实际从未跑起来」。两种情况下文档照字面写都是错的。）

  这一段有过一次反转，记下来避免再退回去：此前 `mkdocs build` **不在** CI 里（只有编译 / 零弃用警告 / 热路径 / 弃用台账四个 job），于是 `mkdocs.yml` 里一个无效配置项（顶层 `site_favicon`，正确位置是 `theme.favicon`）让 favicon 静默失效了很久 —— 它在严格模式下是会让构建**直接失败**的，只是从来没人跑过。同理，页内死锚点默认只是 INFO，严格模式也拦不住，所以 `mkdocs.yml` 里把 `validation.anchors` 提到了 `warn`。

  ⚠️ 本地构建请用 **mkdocs 1.6+**（`validation.anchors` 只有 1.6 认识；1.5 见到不认识的键只会给一条 warning，而在 `--strict` 下那就是失败）。CI 用的是 `mkdocs>=1.6,<2` + `shadocs>=1.0,<2`，装在独立 venv 里；本地走 `pixi run mkdocs`（这两个包也在 `pixi.toml` 的 `[pypi-dependencies]` 里 —— 主题 shadocs 只有 PyPI 上有）。两条路的版本下限一致，**只装 mkdocs 不装 shadocs 会以 `Unrecognised theme name` 直接失败**。

- **怎么看构建好的文档站**（2026-09-28 起，团队内部走这条）：CI 的 `docs-build` job 把站点挂成 artifact（`nova-docs-site`，保留 30 天）—— Actions 里下载解压打开即可。本地则是 `pixi run mkdocs serve`。另有一条 `docs-pages.yml` 可发到 GitHub Pages，但**手动触发**、不是每次 push：本仓库私有，而 Pages 站点是公开的（仓库设私有不会让站点跟着私有），且私有仓库开 Pages 需付费计划；更要紧的是文档里那 13 条 `github.com/mojothon/nova/blob/main/...` 链接对外部读者是 404 —— 与上一条同源，只是换到「站点形态」下再问一次「读者够不够得到」。要公开发布，先处理这批链接。

## 五、维护治理

- **代码托管**：`mojothon/nova`（当前私有）；对外分发经 prefix.dev `mojo-force` 频道。
- **变更纪律**：全部变更经 CHANGELOG 记录、迁移指南同步、测试覆盖后合入 `main`；不引入未记录的行为变更。
- **依赖策略**：运行时依赖（mojo / max / flare / json）全部锁定区间并随生态升级验证；编译器升级（Mojo 1.0 系）会先行全库迁移 + 门禁验证后再 bump。

## 六、当前已知限制 (Known Limitations)

以下为当前版本（**5.0.0**，Mojo 1.0 工具链）已确认的限制与平台承诺，选型前请核对。这份清单自 1.0 起维护：当时把 1.1/边界项目（.proto 编译器，拍板 DS-2 排 1.1；Mojo 语言与生态层限制）正式固化为「1.0 已知限制」（非缺陷）；此后每条按当前版本复核，已消除或已变动的就地在条目内标注。

- **语言级 async/await 尚未落地**：Mojo 尚无语义化协程/`async`/`await`，Nova 不提供「语言内 async 函数」形态。高并发由三条既有路径承载——多 Worker 进程（`--workers N`，SO_REUSEPORT 内核连接分发）、flare 异步 I/O 事件循环（HTTP/WS 不占线程）、异步 ORM（`AsyncEngine`：PostgreSQL=asyncpg 事件循环池；SQLite/MySQL=后台线程池后端）。待 Mojo 上游 async/await 就绪后评估原生并发模型升级（见下方路线图「跨轨底层演进项」）。
- **Windows 不受支持**：依赖 epoll/kqueue 语义、`/proc` 进程管理（worker 生命周期经 `/proc/<pid>/cmdline` 解析）与 POSIX 信号；正式支持平台为 Linux x86_64（macOS 生态轨样例偶测，不承诺）。Windows 原生支持跟进随上游生态就绪推进。
- **编译环境**：须 Mojo 1.0.0 final（conda channel: max）与 pixi 管理的完整运行时（Python 3.14 + MAX）；跨机裸执行编译产物须显式导出 `CONDA_PREFIX` / `MODULAR_HOME` / `LD_LIBRARY_PATH` / `PYTHONHOME` / `MOJO_PYTHON_LIBRARY`（缺省即报错，详见 DEPENDENCIES.md 与运行日志常见问题）。
- **Mojo 版本上界需由使用方显式声明**：nova 5.0.0 的预编译包（`nova.mojoc`）由 **Mojo 1.0.0** 构建，而发行包的 mojo 约束是 `>=1.0.0,<2,!=1.1.0.dev*` —— 它排得掉 `1.1.0.dev*`，**排不掉 1.1.0 final**。于是 `pixi add nova` 在 channel 里已有 Mojo 1.1.0 时会解析到它，一编译就报 `Mojo precompiled file is incompatible with the current version of the Mojo compiler`（预编译模块天然绑定构建它的编译器版本，属工具链约束，非缺陷）。⚠️ **新建 pixi 工程请照[快速上手](getting-started.md)显式带上界**：`pixi add nova "mojo>=1.0.0,<1.1"`。这条限制是 CI 的 `downstream-verify` job 首次真跑时实证的 —— 它原先也只声明 `nova`，同样落到了 1.1.0。
- **GPU 推理**：`nova.llm.MaxEngineProvider` GPU 路径要求 NVIDIA driver ≥ 580（或设 `MODULAR_NVPTX_COMPILER_PATH` 指向系统 `ptxas`）+ 共享主机显式 `CUDA_VISIBLE_DEVICES` 选卡；量化编码须用 `"bfloat16"`。CPU 路径无此约束。
- **ORM Bool 读取边界**：SQLite 驱动按存储类别返回 Bool 列（0/1 整数）；`TypedRow[T]` 提供类型化读取（`get_bool` 原生接受 0/1/bool），裸 tuple 消费仍须显式转换——Mojo↔Python interop 边界，非缺陷。
- **性能声明的可复现前提**：性能数字均为 first-party 实测——当前基线（Nova 1.0.0 内核，2026-09-07 采集）：1 worker 92,690 / 4 workers 339,097 QPS（`deploy/bench-repro` 一键可复现）；历史 0.11.1 快照 31k/117k 方法学不同（带完整中间件链），见 [benchmarks.md](benchmarks.md)「测试环境」与「第三方可复现基准」；复现须对齐对应快照与 `wrk` 压测方法，第三方独立复现结果方可作对比基准。
- **gRPC 无 .proto 编译器**：protobuf 消息以手写 wire codec（`ProtoWriter` / `ProtoReader`）表达（低层恒写、默认值省略策略自管），暂无 schema 文件生成器（见 docs/grpc.md）。⚠️ 这条在 1.0 发布时按拍板 DS-2「排 1.1」，**该排期已过期**——至今（5.0.0）仍是手写 codec；它不是缺陷，但也不是「下一版就有」，需要请提 issue 重新排期。

## 七、路线图（双轨：内核轨 MINOR 增量 + 生态轨并行）

nova 定位为**基础框架**——第三方开发者在其上构建各类应用。据此，规划方向按「框架内核」与「生态」分轨推进：内核轨是策略中立、opt-in/小面形态的 MINOR 增量；生态轨是独立项目、独立扩展包与运维资产，与内核轨并行、互不阻塞。已发布能力见 [版本记录](version.md)；以下为规划方向，非时间承诺，按社区反馈调整优先级。

### 内核轨（0.x MINOR 增量，策略中立）

> **0.12.0 已交付内核轨四项**（2026-08-31，详见 [版本记录](version.md)）：① 任务执行历史持久化与状态查询 API（`nova.tasks.history`，Redis-backed）→ ② i18n / 国际化管线（`nova.i18n` opt-in 独立包，locale 协商 + 模板本地化）→ ③ trace 采样策略配置（`nova.observability.sampler`，对齐 OTel 三采样器）→ ④ 数据库迁移工具增强（`nova.orm.migration_scripts`，autogenerate 可逆迁移 + versions 目录组织，对齐 Alembic）。全部走 opt-in/小面形态。

下一批内核方向候选（优先级按社区反馈调整，暂不预设排期）：

- **metrics 默认面板 / 告警模板**：运维工件，不入框架代码，作为 docs 参考资产交付——**已交付**（2026-09-01：`docs/observability-assets/nova-grafana-dashboard.json` 默认面板（uid `nova-overview`，HTTP 层 RPS/连接/延迟分位 + Agent 层回合/LLM/工具/token/故障切换/延迟）+ `prometheus-alerts.yml` 默认告警 6 条（HTTP 3 条：高延迟/连接饱和/请求骤降；Agent 3 条：故障切换激增/LLM 延迟/token 突发），PromQL 直接引用预置 10 指标，无需额外埋点）。
- 其余方向待生态轨样板应用的真实组合压力进一步暴露扩展点缺口后确定。
- **完整示例应用已迁出内核**：`src/app` + 完整版 `src/main.mojo`（多租户中间件、认证、SSE、WebSocket、LLM、Agent、OpenAPI 组合示例）移入独立仓库 **nova-demo**（dev 链接本地内核 `-I ../nova/src`）；内核保留极简演示入口（`GET /` + `GET /health`，三运行模式），应用层与内核分发包彻底解耦（recipe source 收窄）。（2026-09-02）

### 生态轨（独立项目 / 独立包 / 运维资产，可并行推进）

1. **商业级样板应用**（SaaS 骨架，nova_starter 演进）：认证 + ORM + 多租户参考模式的真实参考实现，**0.2.0 已交付**（2026-09-01：注册/登录/登出 + 服务端会话、User/Organization/Membership/Todo 四表、`tenant_middleware` + `scoped()` 多租户隔离、认证与隔离双测试套件，承载 Nova「扩展点 + 参考模式」的应用层活参考）。**0.3.0 已组合 Redis + SSE + 任务调度**（2026-09-01：`nova_starter.tasks` 基于 `nova.tasks.broker` 的跨进程任务队列（重试 + DLQ）、独立 `worker.mojo` 消费进程、`nova_starter.sse` 基于 Redis 租户事件列表的 `GET /api/events` SSE 实时推送（`Last-Event-ID` 增量续传 + 租户隔离）、`nova_starter/scripts/dev.sh` 一键栈、`test_tasks` 套件 3 项——三套件共 13/13 PASS + 真实服务器 smoke 全绿，Redis 不可用时入队降级不阻断主流程）。**0.4.0 已沉淀 OAuth2 客户端参考实现**（2026-09-01：`oauth_client` + `oauth_handlers` 对接真实 `nova_oauth` 授权服务器（授权码 + consent 复用 + SSO 自动建号 + OAuthAccount 映射表），`nova_starter/scripts/oauth_smoke.sh` 端到端 17 项全绿，实证「入口解码 + 出口编码」对接契约）。**0.5.0 已交付团队管理参考实现**（2026-09-01：`Invitation` 一次性 token / 邮箱定向 / 7 天过期、接受邀请自动建成员 + 切租户、owner/admin/member 角色矩阵（owner 受保护）、`/settings` 设置页 + `/orgs/switch` 组织切换器；`nova_starter/scripts/team_smoke.sh` 真实服务器 40 项断言全绿；并修复「会话 tenant_id 越权」安全缺口——命中会话 tenant_id 须重新校验成员关系）。当前五套件 23 项 PASS + 双 smoke 全绿。后续方向：OIDC `/userinfo` 建号、PKCE 扩展、账号绑定模式、订阅/计费。
2. **OAuth2 完整服务端授权服务器**（授权码 + 客户端凭据流、authorize/token/introspect 端点、PKCE）：**已落地为独立项目 `nova_oauth`**（基于 nova 0.12.0，授权码 + refresh + RFC 7009/7662 + 内置登录/consent/admin UI，2026-09-01 全流程 smoke PASS），承担 OAuth2 服务端活参考实现。
3. **metrics 默认面板 / 告警模板**：运维工件，不入框架代码，作为 docs 参考资产或运维仓库交付；已列入下批内核轨候选方向（见上「下一批内核方向候选」）。

### 双轨关系与底层演进

对基础框架而言，「下游开发者能基于它做出来」比「框架内置多少」更重要。样板应用先行收益双向：既直接服务「SaaS 做新项目」的实际需求，又以真实组合压力暴露内核扩展点缺口。内核轨与生态轨并行推进、互不阻塞，生态轨不消耗 MINOR 版本节奏。

跨轨底层演进项：**生态依赖适配**（Mojo async/await 落地后的并发模型升级；Windows 原生支持跟进），随上游生态就绪推进。

## 相关文档

- [版本记录](version.md) | [发布策略与流程](release.md) | [迁移指南](migration-guide.md) | [安全政策](https://github.com/mojothon/nova/blob/main/SECURITY.md)
