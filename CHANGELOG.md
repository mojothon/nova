# Changelog

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 与[语义化版本 2.0.0](https://semver.org/lang/zh-CN/)。

版本号单一来源：根目录 `VERSION` 文件；`pixi.toml` 中的 `version` 字段与之同步。

**Breaking Changes 约定（自 0.12.0 起生效）**：凡包含不兼容变更的版本条目，必须在条目顶部使用独立的 `### Breaking Changes` 小结块逐条列出（每条附迁移指引），与[迁移指南](docs/migration-guide.md)形成「头部速览 + 深度迁移」双层结构；无破坏性变更的版本可省略该块。0.12.0 之前的版本（≤0.11.1）未遵循此约定，破坏性变更散见于各条目，升级时以迁移指南为准。

**0.x 阶段稳定性说明（C 层治理）**：按 SemVer 2.0.0，`0.x` 主版本号未到 1.0.0 前，**MINOR 版本（如 0.13.0）允许包含破坏性变更**，且 0.8.0 之前的部分 PATCH 亦曾破坏——因此升级任何 0.x 版本前，请先核对目标条目中的 `### Breaking Changes` 块与[迁移指南](docs/migration-guide.md)再落地，勿在 CI 中自动静默升级。

**1.0 语义化承诺（1.0.0 起激活）**：不兼容变更只在 MAJOR 递增时引入；MINOR 与 PATCH 严格向后兼容（API 与行为双承诺）。公共 API 冻结范围以 `nova` 包顶层导出面为准；0.x 阶段全部破坏性变更已封存于[迁移指南](docs/migration-guide.md)。

## [Unreleased]

### Breaking Changes

- **MCP OAuth `/oauth/authorize` 改为 fail-closed**（安全修复的代价）：PKCE 只证明*客户端*持有密钥，
  不证明「谁」同意了授权 —— 此前未配置任何身份提供方也会签发授权码，令牌因此不绑定任何主体，
  所有会话落在同一个匿名桶里。现在未配置 `mcp_set_oauth_authorizer(lambda auth, cid, uri, scope: subject)`
  时 authorize 直接 403；令牌携带主体，无主体的令牌被拒。
  **迁移**：用 `mcp_set_oauth_authorizer` 接入真实登录/同意回调（返回稳定非空主体才通过）；
  暂无资源所有者登录的应用可 `mcp_set_oauth_require_identity(False)` 退回旧行为，
  代价是保留「一个匿名主体」的暴露面。
- **开启 Bearer 门禁后，除 `initialize` 外的 MCP 请求必须携带同一主体签发的 `MCP-Session-Id`**：
  未知会话 404、跨主体访问 403（此前无 session 也能直接 ping/dispatch）。
- **run 依赖三连升：`mojo >=1.2.0,<2`、`json >=0.2.1,<0.3`、`flare >=0.4.2,<0.5`**（S3/osx-arm64 发布前置）：
  json 0.2.1 的 run pin 要求 `mojo>=1.2.0,<2`，nova 的旧 pin（`mojo <1.1` / `json <0.2` / `flare <0.4`）与之冲突，
  解算必炸——json 根本拉不进来。nova.mojoc 已改拿 mojo 1.2.0 预编译（linux 回归 + 第十二轮 macos-14 真机彩排
  双验证），1.1.0 的 "older than compiler" 坑被 1.2 下界自然排除。
  **迁移**：环境里的 mojo 升到 1.2+（`pixi add "mojo>=1.2.0,<2"` 或等价）；`json`/`flare` 由解算器自动升。
  自建脚本里手写 `mojo>=1.0.0,<1.1` 的（README Install 段同款写法）一并改上界。
  ✅ 频道侧已修复：`nova-5.0.1-hb0f4dca_0.conda` 的文件曾被原地替换为 mojo 1.2
  构建、repodata 却仍是旧 pin（mojo <1.1 / json <0.2 / flare <0.4），文件与元数据
  自相矛盾，解算必然给出不兼容组合（2026-11-06 Downstream 门三轮实录 + 本地三连
  实验定案）。**2026-11-06 已重发 `nova-5.0.1-hb0f4dca_1`**（prefix.dev 同版本同
  build 不可覆盖，只能抬 build 号），其 repodata 与本版 pin 一致，解算器默认取它；
  透明环境实测 `pixi install` + 包内编译冒烟（含 Python interop / json 外部依赖
  两条 JIT 符号面）通过。

### Added
- **社区案例收集骨架（issue #4 进展）**：新增 `docs/showcase.md`，给出统一案例模板与
  [投稿入口](https://github.com/mojothon/nova/issues/new?template=showcase.md)；新增
  `.github/ISSUE_TEMPLATE/showcase.md` 要求填写场景、环境、Nova/Mojo 版本、真实指标与可引用原话。
  README、docs 首页和 mkdocs 导航均加入 Showcase 入口；新增 `showcase-docs` 门禁校验模板字段、
  投稿链接与案例条目的环境/版本元数据。当前不编造案例，等真实投稿核实后合入。

- **SEO 友好教程与中文入口（issue #6）**：新增三篇独立 URL 的教程型长文：
  `docs/tutorial-first-api.md`（写第一个 Mojo API + 部署）、`docs/tutorial-fastapi-migration.md`
  （逐段迁移对照）、`docs/tutorial-agent-service.md`（MCP/A2A agent 服务）；每篇含中英标题/摘要、
  可复制命令、内链与可编译片段。新增 `site_url`、canonical/OG/Twitter meta、`docs/sitemap.xml`
  （57 个 URL）、`docs/robots.txt` 与 `seo-docs` 门禁，README / docs 首页均加教程入口。

- **可复现的跨框架对比页（issue #3）**：新增 `docs/comparison.md` 与
  `benchmarks/comparison/`：等价的 `/health` + `/api/items` 在 Nova / FastAPI / Flask 上实现，
  `run.sh` 固定依赖版本、预热后 `wrk -t8 -c64 -d10s`，原始日志与聚合结果存
  `results/2026-12-10/`。实测 Nova 101,952 RPS / P99 3.039ms，FastAPI 2,820 RPS，
  Flask 2,633 RPS；明确标注这是无 DB/中间件的框架开销下界，与完整中间件链基准不可比。
  新增 `bench-docs` 门禁，要求页面数字与原始结果、三处入口链接一致。

- **首次贡献路径与模板（issue #5）**：`CONTRIBUTING.md` 新增「第一次贡献」30 分钟路径（挑
  `good first issue` → `pixi install` → fast 门禁 → 分支 → PR）；新增 docs issue 模板；
  PR 模板要求 `bash scripts/gates.sh` 全绿，用户可见变更另跑 `--full`。同步创建 5 个
  `good first issue`（#7–#11），覆盖文档入口、门禁速查、CLI 测试等低风险任务。
- **PyPI 渠道真正打通（issue #2 收尾）**：修复 `publish-pypi.yml` 中 twine 只读
  `TWINE_USERNAME`/`TWINE_PASSWORD` 的问题，配置仓库 secret 后手动发布
  `nova-starter-cli 0.1.0`；隔离 venv 实测 `pip install` → `nova-starter --version` →
  `nova-starter new smoke` 端到端通过。

- **官方 starter 模板（`templates/starter`）**：issue #1。单文件应用含 `/health` 与 SQLite CRUD
  （list/create/get/delete），自带 `pixi.toml` 的 `dev`/`build`/`test` tasks、README 的 5 分钟复制命令
  与 TestClient 冒烟测试。新增 `starter-smoke` 门禁，真编译 app/test 并跑进程内 CRUD 冒烟；
  README、`docs/index.md`、`docs/examples/README.md` 均有入口。
- **多渠道安装矩阵与 PyPI starter CLI 脚手架**：issue #2。`docs/getting-started.md` 增加 conda /
  PyPI / 源码 / Agent SDK 四条渠道矩阵；新增 `packaging/nova-cli`（`nova-starter new NAME`，纯 stdlib，
  包内嵌模板副本），`pypi-cli` 门禁校验 CLI 与包内模板同步；`.github/workflows/publish-pypi.yml`
  支持配置 `PYPI_API_TOKEN` 后手动发布；CONTRIBUTING 发布流程纳入 conda tag 与 PyPI 手动两条路径。
  当前尚未真正发布到 PyPI（缺 token），仓库内模板可直接使用。

- **新增 `doc-version` 门禁（防文档依赖约束漂移）**：上一轮修的两份教程 `nova = ">=1.0.0,<1.1"`
  与 VERSION 5.0.2 冲突，此前没有任何门禁能自动发现——`version-sync` 只比对精确版本字符串，
  而约束区间里根本不含 "5.0.2" 这个字符串。新增 `scripts/check_doc_version.py`：读 VERSION，
  扫 `docs/*.md` + README 里所有 `nova = ">=X[,<Y]"`，断言 VERSION 落在区间内；带 `--selftest`
  用 6 条 fixture 钉住区间比较逻辑（门禁自身的门禁）。接入 `scripts/gates.sh` fast 档（实测 98ms），
  CI 的 `gates-full` 与本地 pre-push 自动覆盖；另加 `pixi run gate-doc-version` 便于单跑。
  负向实测：注入 `>=1.0.0,<1.1` 后精确报出 `docs/tutorial.md:2037`。顺带修 `pixi.toml`
  门禁注释里写死的「5 道 / ~7s」（早已过期，fast 现为 11 道）。
  **同一门禁还管 mojo**：从 `src/recipe.yaml` 读发布包的 mojo run-pin（`>=1.2.0,<2`），
  校验文档里读者会照抄的两种形态（`mojo = ">=X,<Y"` 与 `pixi add nova "mojo>=X,<Y"`）
  必须是该 run-pin 的**子集**——可以更紧（如仓库开发自锁 `<1.3`），不能更松（更松等于承诺
  了 `nova.mojoc` 装不上的编译器版本）。正文里的历史表述（migration-guide 的 `mojo>=1.0.0`、
  orm.md 提到社区绑定 `mojo>=1.1`）刻意不匹配，避免误报。自检从 6 条扩到 12 条；
  负向实测两形态分别报出 `docs/tutorial.md:139` 与 `README.md:53`。

- **校验与 OpenAPI 同源（`schema=` 进文档）**：上一轮接进分发器的路由 `schema=`，现在也作为
  OpenAPI `requestBody` 的数据源——一份声明，校验（失败 422）与 `/docs` 契约两处消费，杜绝对不上。
  改动：`RouteMeta` 携带 `Optional[Schema]`、`walk_routes`/`_dfs_walk` 传递 handlers 填充、
  `auto_route_descs` 对有 schema 的路由调 `desc.body_schema(...)`（`Schema.fields` 即
  `List[FieldConfig]`，与既有 `_emit_request_schema` 输入同型）。无 schema 路由零行为变化。
  TDD 在 `test_openapi_auto.mojo` 加两组（带 schema → 有 requestBody + 字段约束；无 schema →
  无 requestBody），先红后绿；openapi/router/validation-dispatch/openapi-docs 回归全过。
  文档：`openapi.md` 推导规则与「当前边界」更新、新增「校验与文档同源」小节；`validation.md` 修正旧说法。

- **validation 接进分发器（`schema=` 声明式校验）**：路由注册新增可选 `schema=` 参数
  （`get`/`post`/`put`/`delete`/`patch`/`options`/`head`/`any` 全部支持，默认 `Optional()` 向后兼容）。
  分发器在 handler 执行前校验请求体：失败直接返回 RFC 9457 风格 422（handler 不被调用），
  成功把校验后的字段字典注入 `req.validated`，省掉每 handler 的 `validate`/`is_ok`/`unwrap` 样板。
  改动面：`NovaRequest` 加 `validated` 字段、`RouteHandler` 加 `Optional[Schema]`（Schema 加 `Copyable`）、
  `Router.add_route` 与 app 8 个方法透传、`app_handler` 主路径与 `Router.dispatch` 各加一处前置校验
  （畸形 JSON → 422 而非 500）。`serialization.parse_body[T]` 保持独立（handler 无类型化参数注入点，
  无法真正"自动"接线），文档中说明配合用法。TDD 新增 `tests/test_validation_dispatch.mojo` 5 组
  （合法注入 / 非法 422 / 缺字段 422 / 畸形 JSON 422 / 无 schema 路由不变），先红后绿；
  `test-validation-dispatch` task + run_tests.sh case；受影响测试（router/middleware/package-facade/
  serialization/validation）全过，fast 门禁 10 道通过。

- **第三周·发布工程（前半）**：新增 `.github/workflows/release.yml` —— tag（`v<VERSION>`）驱动
  `build → publish → gh release` 自动化：先校验 tag 与 `VERSION` 单一来源一致（防误发），
  再 `pixi run build` + `pixi run publish`（`PREFIX_API_KEY` 来自 secrets，缺失即失败、不产出半发布版本），
  最后 `gh release create --generate-notes`；保留 workflow_dispatch 供重发。
- **Dockerfile 加固 + CI 冒烟**：改为多阶段构建（build/runtime）、base image 按 digest pin
  （`pixi@sha256:0c2f32f…`）、runtime 以**非 root** `www-data` 运行（与 `deploy/nova.service` 一致）。
  同时修复原 Dockerfile 少 `-Xlinker` 三件套的隐藏 bug（此前 CI 从不 `docker build` 故而一直未暴露）。
  CI 新增 `docker-smoke` job（nightly + 手动触发）：构建镜像 → 宿主侧 `/health` 可达性（防"假健康"）→ `id -u != 0`。

- **第二周文档补齐（可信度）**：新增三份此前缺失的关键文档，均进 mkdocs 导航与 README 文档表。
  ① `docs/deployment.md` —— 首次把分散在 `Dockerfile` / `deploy/nova.service` / `worker.md` / `production-toolkit.md`
  的部署资产串成一条路径（编译 → 预检 → systemd/Docker/反代 → 多 worker 状态边界 → 上线清单）。
  其中 doctor 的调用方式实测发现 `nova serve --doctor` 命令并未装成 pixi task，文档给出已验证可用的
  顶层 wrapper 编译方案，不把不存在的命令写进文档。
  ② `docs/troubleshooting.md` —— 收录仓库里真实出现过的报错（mojoc 不兼容、PyGILState 链接失败、
  `$PREFIX` 错、`mojo run -e`、AddressInUse、容器假健康、Mojo 线程碰 Python 挂死等），按症状→原因→修复组织。
  ③ `docs/from-fastapi.md` —— 兑现 README 核心卖点，FastAPI 概念逐一映射 Nova（路由/Pydantic→Schema/
  Depends→di/async→多 worker），两段 Mojo 示例代码实测编译通过。
  另修 `docs/devtools.md` 的「见部署文档」死引用为真实链接；README 文档表补三份入口。

### Changed
- **打断 `core ↔ http` 聚合入口循环**：`core/request.mojo` 与 `core/lifecycle.mojo` 原先从 `nova.http`
  聚合入口导入 wire 类型，而该入口会 re-export `http3`/`client`/`sse`（它们又 import `nova.core.request`），
  形成双向依赖。现改为从定义处直接导入（`nova.http.{request,form,multipart,cookie,response}`，
  均为 flare 纯 re-export、不依赖任何 `nova.*`），循环消除；全量编译 + fast 门禁 10 道通过。

### Fixed
- **A2A 参考页示例漂移**：`docs/a2a.md` 仍用已不存在的 `Skill(...)` 构造与
  `agent.mount(mut app, ...)`；按当前 API 改为 `agent.add_skill(...)` 与
  `agent.mount(app, ...)`，新增教程的可编译片段也据此修正。

- **agent-toolkit 的 `web_fetch` 测试被残留 http.server 干扰**：测试硬编码 18471 端口，
  若上次运行留下服务，新服务静默绑定失败，请求打到旧目录返回 404，全量测试偶发红。改为运行时用
  socket 分配空闲端口，再启动 http.server 并 fetch 该端口；复测该段落 1 passed。

- **`check_example_tasks.py` 的提示语已名不副实**：脚本从只查 ORM tutorial 扩到覆盖 Python pin、
  链接参数、systemd 单元、flare 路径、旧 SDK 指针、活文档数字、脚本 Usage 等，但失败时仍打印
  `ORM tutorial tasks would fail for a reader:`，成功时也只说 `example tasks ok`。改为
  `reader-facing docs and repo checks failed:` / `example tasks and reader checks ok:`；无门禁
  依赖旧字符串，fast 15 道全绿。

- **`tests/run_tests_local.sh` 的 Usage 头仍指向 `tests/run_tests.sh`**：头部是复制主 runner
  时留下的，照着敲会跑错脚本。改为指向自身，并补一句 `NOVA_FLARE_SRC` 覆盖说明。
  `check_example_tasks.py` 新增 `check_script_usage_headers()`，扫描 `scripts/` / `tests/` /
  `deploy/` 下带 `Usage:` 块的 `.sh`，要求块内出现自身文件名；修复前该脚本被点名，修复后绿。

- **`scripts/gates.sh` 的活注释里有会过期的耗时数字**：头部写 fast `~60–80s`，
  模型冒烟注释写 `~90s` / `~19s`，但本机实测 fast 已达 141–281s。改为「分钟级」/「秒级」
  相对描述；带日期的 `实测（2026-11-03…）` 历史快照保留。清代理后完整档 20/20 全绿（753s）。

- **贡献文档里残留会过期的通过数**：`CONTRIBUTING.md` 仍写「5.0.0 实测 131 passed /
  0 failed / 0 skipped」，而当前全量测试是 161 passed / 3 skipped。改为「以当次 CI 结果为准」；
  `docs/version.md` 的历史发布记录保留原样。`check_example_tasks.py` 新增
  `check_no_live_pass_count()`，扫描活文档中的 `N passed / M failed`，修复前报 `CONTRIBUTING.md:41`，
  修复后绿。清代理后完整档 20 道全绿（753s，含 zero-warning / doc-snippets / full-suite）。

- **两套 Python SDK 并存且没有方向指引**：`src/nova_sdk` 是早期源码树副本（无 `pyproject.toml`、
  无测试、不被任何任务或文档引用），维护中的 SDK 是 `sdk/python/nova_agent`（包名 `nova-agent`，
  有 pyproject、README、单测与 `python-sdk` 门禁）。不删除旧代码，仅在 `src/nova_sdk/README.md`
  顶部和模块 docstring 标明 legacy 并指向新包。`check_example_tasks.py` 新增
  `check_legacy_sdk_pointer()`，要求旧 README 前 5 行出现 `sdk/python` 与 `nova_agent`；
  修复前报红，修复后绿。

- **测试 runner 写死开发者本机路径**：`tests/run_tests.sh`（1 处，sqlite FFI 用例）和
  `tests/run_tests_local.sh`（60 处）里硬编码 `/home/rontom/mojo_project/flare/src`。统一改为
  `FLARE_SRC="${NOVA_FLARE_SRC:-<原绝对路径>}"`，默认值保持本机行为不变，换机器时用环境变量覆盖。
  `check_example_tasks.py` 新增 `check_hardcoded_flare_path()`，允许唯一的可配置默认行，
  修复前报 61 处，修复后绿；sqlite FFI 段落实测仍全部通过。

- **`docs/responses.md` 响应函数片段缺类型导入**：首个 `mojo` fence 里三个 handler 都写了
  `NovaRequest` 与 `Response`，却只导入了 `json/text/html`，读者照抄会得到
  `use of unknown declaration 'NovaRequest' / 'Response'`。补上 `from nova import NovaRequest, Response`，
  并给该块加 `# nova-smoke` 标记纳入 `docs_snippet_smoke.sh`：提取器按定义块补 `main`，
  修复前 `responses__1.mojo` 报 6 处 unknown declaration，修复后 9 个标记块全部零警告编译通过。

- **全量测试的 `session-store` 段落先于 Redis 启动**：`test_session_store.mojo` 无条件跑两个
  Redis case，但 `tests/run_tests.sh` 在第 46 节就运行它，私有 redis-server 到第 66 节才启动；
  干净环境全量测试必报 `redis: connect(127.0.0.1:6399) failed`。拆出 `46a` 段落，在该段内
  按其它 Redis 测试的既有模式启动/停止 throwaway server；补 `46b` 边界保留后续 agent 用例。
  `test_session_store.mojo` 改用 `NOVA_REDIS_PORT`（默认 6399）而非硬编码，docstring 同步。
  清掉环境里失效的 `*_PROXY` 后全量测试 161 passed / 0 failed / 3 skipped。

- **`docs/responses.md` 的 JSON 示例同样缺构造函数**：`struct User(Movable)` 只有 `var` 字段，
  没有 `__init__`，正文却写 `User(id=1, name="Alice", active=True)` 并传给 `json_response`。
  补上显式构造函数后，把片段包进 `main()` 实测 build rc=0。`check_example_tasks.py` 新增
  `check_doc_struct_constructors()`：按缩进取完整 struct 体，若只有 `var` 字段、无 `__init__`
  却出现带参数的实例化即失败；修复前精确报 `docs/responses.md:29`，修复后绿。

- **`docs/index.md` 的快速示例编译不过**：`struct User(Movable)` 只有 `var` 字段，没有显式
  `__init__`，正文却写 `User(id=1, name="Alice")`；实测报
  `invalid initialization: missing required argument: 'move'`。补上构造函数后实测启动成功，
  `GET /users/1` 返回 `{"id":1,"name":"Alice"}`。`scripts/mojo_smoke_gate.sh` 新增快速入口
  片段编译：提取 `README.md` 与 `docs/index.md` 的首个 `mojo` fence，用与主二进制相同的
  双库参数 build；旧版 `docs/index.md` 片段已复现上述编译错误。

- **`deploy/nova.service` 的安装说明漏了链接参数**：注释里的
  `mojo build -I src src/main.mojo -o /opt/nova/nova` 没有 `-lpython3.14 -lsqlite3`，运维照抄
  会卡在 `PyGILState_*` 链接失败。补上双库参数（`-L` 用 `$PWD/.pixi/envs/default/lib`）。
  `check_example_tasks.py` 把 `deploy/nova.service` 纳入 build 检查；修复前精确报 line 10，
  修复后绿，文档里的确切命令实测 build rc=0。

- **开发树仍声称支持 Python 3.10–3.14**：`CONTRIBUTING.md` 与根 `pixi.toml` 都允许 3.10，但
  发布构建链写死 `-lpython3.14`，生成工程锁 `>=3.14,<3.15`，`docs/support.md` 也明确编译环境
  要 Python 3.14。两处统一改为 3.14；`pixi lock` 无需变动。`check_example_tasks.py` 新增
  `check_dev_python_pin()`，扫描贡献文档与根 manifest 中的 `3.10`，修复前精确报
  `CONTRIBUTING.md:20` 与 `pixi.toml:114`，修复后绿。

- **活跃文件仍引用已删除的 `docs/release.md`**：该文档在 `0058612` 被有意删除，发布流程现落在
  `CONTRIBUTING.md`，但 `check_version_sync.sh`、`tutorial_smoke.sh`、`zero_warning_gate.sh` 与
  `src/recipe.yaml` 仍有 6 处指向旧路径的注释/提示。全部改指 `CONTRIBUTING.md` 对应小节
  （历史发布说明指 `CHANGELOG.md`）。`docs_ref_check.py` 新增 `DELETED_REFS` 检查：
  扫描非 CHANGELOG、非自身的活跃跟踪文件，命中即红；修复前报 3 个文件，修复后绿。
  顺带去掉 README「最近一次 268 项通过」的硬编码数字，改为以当次 CI 结果为准。

- **`docs/getting-started.md` 安装依赖时没锁 Python**：只写了 `pixi add nova "mojo>=1.2.0,<2"`，
  但生成工程锁 `python>=3.14,<3.15`、发布构建链 `-lpython3.14`，解析器可能选到旧版 Python 导致
  `cannot find -lpython3.14`。安装命令补上 `"python>=3.14,<3.15"`，`support.md` 同步两个上界。
  `check_example_tasks.py` 新增该 pin 检查：修复前报 line 75，修复后绿。临时工程实测
  `pixi add` 语法可用，解析到 Python 3.14.11。

- **`docs/worker.md` 与 `start_workers.sh` 仍用裸 JIT / 不存在的 `./nova`**：worker 页五处
  `mojo run -I src src/main.mojo` 实测报 `Symbols not found: [ PyGILState_Release, PyGILState_Ensure ]`；
  启动脚本默认 `./nova` 且两处构建提示无双库参数。改为先带 `-lpython3.14 -lsqlite3` 编译出
  `nova-dev`，三种模式都跑 `./nova-dev`；脚本默认二进制同步改为 `./nova-dev`，错误提示给完整命令。
  `check_example_tasks.py` 把 `worker.md` 纳入 JIT/build 扫描、`start_workers.sh` 纳入 build 扫描；
  修复前精确报 worker.md 5 条 + 脚本 2 条，修复后绿。实测启动脚本 `/health` 返回 200。

- **`CONTRIBUTING.md` 三处构建命令漏链接参数**：`mojo build -I src src/main.mojo -o nova`
  在贡献指南里出现三次都没带 `-lpython3.14 -lsqlite3`，贡献者照抄会在链接阶段报
  `undefined reference to PyGILState_*`。三处补上双库参数（`-L` 用 `$PWD/.pixi/envs/default/lib`，
  避免 `$CONDA_PREFIX` 被 bash 提前展开）。`check_example_tasks.py` 把 `CONTRIBUTING.md` 纳入
  build 检查但不纳入 JIT 检查——单文件裸 JIT 仍是合法调试手段；修复前精确报
  line 27/33/118，修复后绿。

- **`docs/benchmarks.md` 的源码复现路径漏了链接参数**：两处 `mojo build -I src src/main.mojo -o nova`
  没有 `-lpython3.14 -lsqlite3`，实测报 `undefined reference to PyGILState_Ensure/Release`。
  改为带双库参数；`-L` 用 `$PWD/.pixi/envs/default/lib` 而非 `$CONDA_PREFIX/lib`——bash 在 `pixi run`
  激活环境前就展开后者，会拿到系统 anaconda 的 lib 目录。另在命令块说明该坑。
  `check_example_tasks.py` 把 `benchmarks.md` 纳入第 8 个读者面，并新增逻辑行 build 检查
  （合并反斜杠续行）；修复前精确报 line 225/246，修复后绿。`./nova` 检查收窄到 deployment：
  基准里的 `./nova` 是本地构建产物，不是缺失的发布文件。

- **`docs/getting-started.md` 的安装验证引用了尚未创建的文件**：方式 B 第 4 步在写 `main.mojo`
  之前就让玩家跑 `pixi run mojo run main.mojo`，照抄必然 `file not found`。改为用独立最小探针
  `/tmp/nova_probe.mojo` 验证发布包（实测输出 `Nova OK`），真正的应用仍在第 5 步创建。
  `check_example_tasks.py` 新增顺序检查：首次 `mojo run main.mojo` 必须晚于首个 `def main()`
  出现；修复前精确报 `line 83`，修复后绿。

- **开发机 `HTTP_PROXY` 让两条本地回环测试门禁假失败**：`NO_PROXY` 只有 CIDR 写法
  `127.0.0.0/8`，Python `urllib` 与 flare 都不按 CIDR 绕过，把 127.0.0.1 stub 请求送到
  `127.0.0.1:42913`，`python-sdk` 7/8 error、`http-policy` 整段 NetworkError。
  `sdk/python/test_nova_agent.py` 在 `setUpClass` 精确加入 `127.0.0.1` 到 no_proxy 并在
  `tearDownClass` 恢复；`tests/run_tests.sh` 新增 `unit_run_no_proxy`，只让 `nova_run` 子进程
  清空代理（PASS/FAIL 计数仍留在父 shell）。强制 `HTTP_PROXY=http://127.0.0.1:1` 复测两处均绿。

- **`docs/dev.md` / `docs/production-toolkit.md` 没跟上工程内 CLI 与 watchdog 实现**：`dev.md`
  仍称 CLI 热重载基于 `os.stat` 零依赖轮询，且让发布包用户自己构建 wrapper；`production-toolkit.md`
  的预检前提也只给源码 wrapper。改为：CLI `serve --reload` 用 watchdog + 生成工程自带的
  `src/nova_reload_handler.py`，`nova create` 工程直接用 `pixi run cli` / `pixi run dev`；
  两页补上生成工程内等价命令与 `pixi run cli serve --doctor` 示例。

- **`docs/troubleshooting.md` 没跟上工程内 CLI task**：页面仍只说“`nova` 未注册为 pixi task，
  直接敲会失败”，但 `nova create` 生成的工程已自带 CLI wrapper 与 `pixi run cli` / `pixi run dev`。
  排障说明改为区分“仓库根没有 `nova` task”和“生成工程内用 `pixi run cli`”，并给出
  `pixi run cli --help` / `pixi run cli serve --doctor` 示例。

- **贡献文档把裸 JIT 当成推荐测试路径**：`docs/testing.md` 把 `pixi run mojo run` 列为第一条并称与
  runner “等价”，`CONTRIBUTING.md` 同样把 JIT 排在最前，`.github/PULL_REQUEST_TEMPLATE.md` 更是
  只要求 JIT。runner 早已改成 AOT + 产物缓存，正是为了绕开 JIT 的慢与偶发失败。三处改为
  `bash tests/run_tests.sh --only ...` / `pixi run test-<module>` 优先，JIT 降为“仅调试”。
  实测 `test_testclient.mojo` 的 JIT 与 runner 均为 12/12 通过。

- **`pixi run dev` 热重载在生成工程里连坏三层**：`--reload` 走 `Runner.run_with_reload()`，
  ① 生成 manifest 没声明 `watchdog`；② 发布包不带 `src/nova_reload_handler.py`；③ 主循环用
  `libc_nanosleep_ms` 不释放 GIL，watchdog 线程根本收不到事件。生成模板现补充 `dev` task、
  `watchdog` 依赖和自包含 handler；`runner.mojo` 改用 `time.sleep` 释放 GIL，并加
  `case_sleep_yields_gil` 回归测试（改回 libc sleep 会红）。源码 CLI 实测完整走通
  File changed → Reloading → Build SUCCESS → Reload complete。5.0.2 及更早发布包仍需
  `pixi update` 才能获得该修复。跨平台评估结论：发布矩阵仍以 linux-64 为主，模板继续只声明
  linux-64，并在部署文档写清 osx-arm64/Windows 边界。

- **发布包没有 `nova` 可执行文件，但 CLI 能力又是教程/预检的一部分**：本轮决定**不为此改
  recipe 发新包**（需要重新构建并验证 run-deps，无法只靠文档兑现），改为让 `nova create`
  生成的工程自带 `tools/nova_cli.mojo` 和 `pixi run cli` task。读者 `pixi install` 后即可
  `pixi run cli make:model ...` / `pixi run cli serve --doctor`，无需 PATH 中的 `nova`。
  同时生成 `.gitignore` 忽略 `nova-cli`/`server`/SQLite 产物。单测新增 2 条结构断言
  （先红灯后修复）；实测生成工程 `pixi install` + `pixi run cli --help` 成功。

- **`make:model` 的后续提示与生成工程接线不符**：旧提示让读者 import 到
  `src/app/__init__.mojo`，但入口实际导入 `app.models`；生成 `User` 还会与模板自带的示例
  `User` 重名，提示里毫无说明。抽出纯函数 `make_model_next_steps()` 生成“从
  `app.<snake>_model` 导入 + `engine.create_table` 注册”的步骤，并仅在 `User` 时警告替换
  示例模型。单测新增 4 条断言（先红灯后修复），实测 CLI 输出正确。

- **部署文档的人工 fallback 启动了一个不存在的二进制**：`docs/deployment.md` 的“最小人工门禁”
  写的是 `./nova --workers 1`，但发布包从不提供 `nova` 可执行文件。改成用前面编译步骤产出的
  `./nova-dev`（生产环境为 `/opt/nova/nova`），并把 `./nova` 加入 `check_example_tasks.py` 的
  过期二进制检查。实测 `/health` 返回 200。

- **`docs/deployment.md` 的 JIT 启动指令实测直接失败**：文档一边解释 demo 拉入 HTTP/3/SQLite
  符号必须带 `-Xlinker`，一边把 `pixi run mojo run -I src src/main.mojo --workers 4` 列为开发选项。
  实测报 `JIT session error: Symbols not found: [ PyGILState_Release, PyGILState_Ensure ]`。
  改为开发验证也走 `mojo build` + 双库参数 + 执行，并把实测错误写进说明。
  `check_example_tasks.py` 的 JIT 正则放宽到支持 `-I src` 前置参数，扫描面加入该文档；
  实测编译 + 起服返回 200 / `Hello, Nova!`。

- **示例 README 的章节快照仍教裸 JIT**：上一轮只修了 `pixi.toml` 与两份教程正文，
  `docs/examples/{todo,bookmarks}-tutorial/README.md` 里还有 3 处
  `pixi run mojo run ch2/ch3/ch6/src/....mojo`。这些快照都是 ORM 应用，裸 JIT 解析不了
  sqlite3/PyGIL。README 改为显式 `mojo build` + 双库参数 + 执行，并补一句阶段快照的说明。
  `check_example_tasks.py` 的扫描面从 4 扩到 6（加入两份 README），3 条先全红后绿。

- **`tutorial-bookmarks.md` 正文 7 处命令绕过链接任务**：同一文件 manifest 已正确用
  `mojo build ... -lpython3.14 -lsqlite3`，正文却反复教 `pixi run mojo run src/main.mojo`（含
  `ch6/` 阶段快照的入口与测试）。裸 JIT 解析不了 sqlite3/PyGIL，读者照抄就挂。普通运行改为
  `pixi run run`，第六章快照改为显式 build + 双库参数 + 执行。
  `check_example_tasks.py` 同步拒绝四个教程面正文里的 `mojo run <file>.mojo`（7 条先全红，
  修复后绿），此前只检查 manifest task 行。

- **脚手架编译冒烟只覆盖 `main.mojo`，`make:model` 生成代码无人编译**：模板若引用改名/删除的
  ORM API，字符串断言与入口冒烟照样绿。把 `scripts/scaffold_smoke_gate.sh` 改成双模式：默认仍只
  编 `create` 生成的 app（fast/pre-push），`--model` 走 `nova make:model Probe title:String` 并编译
  一个驱动调用 `values()` / `columns()` / `table_name()`（约 70–90s，只放 `gates.sh --full`）。
  负向实测：把生成模板的 `from nova.orm import NovaModel` 改成不存在的符号，`--model` 报
  `probe_model.mojo:9 use of unknown declaration 'NovaModel'`；恢复后绿。

- **Python 约束与链接参数不一致（脚手架 + 两份示例 + 两份教程）**：manifest 允许
  `python >=3.10,<=3.14`，但 build/run/test 任务硬编码 `-lpython3.14`。环境一旦解析到
  3.10–3.13，就没有 `libpython3.14` 可链接，读者第一步 `pixi run build` 直接失败。
  `nova create` 模板、todo/bookmarks 两个可下载示例、`tutorial.md` 统一收紧为
  `python = ">=3.14,<3.15"`；`tutorial-bookmarks.md` 的 snippet 漏了 python 依赖，一并补上。
  `check_example_tasks.py` 新增一致性检查：任务链接 `libpythonX.Y` 时，同一教程面的 python
  pin 必须把下界钉到同一 minor（4 个面先全红，修复后绿）。实测 todo 示例 `pixi install` +
  `pixi run build` 通过；脚手架生成工程同样 install/build 通过。

- **脚手架验证只查字符串，模板 API 漂移看不见**：`test_cli_unit` 能断言 `[workspace]`/`platforms`/
  nova pin/`%NAME%` 等文本，但生成器若引用已改名或删除的 API，字符串断言仍绿、读者 `pixi run build`
  才炸。新增 `scripts/scaffold_smoke_gate.sh`：源码编 CLI → `nova create smoke_app` → 用仓库源码包
  编译生成的 app（不 `pixi install`，无网络；热缓存 19s），接入 fast 档（14 → 15 道）。负向实测：
  把模板的 `from nova import Nova` 改成不存在的符号，门禁直接报生成工程 `main.mojo:19` 的
  `use of unknown declaration 'Nova'`。

- **`nova create` 生成的 `models.mojo` 残留 `%NAME%`**：模板写入口少了占位符替换，生成的
  `src/app/models.mojo` 首行是 `"""Application models for %NAME%."""`。不报错、不影响编译，
  但把未替换的模板变量交给了读者。已改为经 `_tmpl_replace` 写入，并在 `test_cli_unit.mojo`
  增加 `%NAME%` 残留断言（先红灯后修复）；实测新工程三个模板文件均无占位符。

- **约束门禁仍未覆盖三类“会被原样安装”的 manifest**：`doc-version` 之前只扫 `docs/**` 与
  README，`nova create` 的模板（`src/nova/cli/scaffold.mojo`）、CI `downstream-verify` 里 heredoc
  生成的 manifest、以及仓库自身 `pixi.toml` 的 mojo 约束都不在扫描面内——它们漂移时门禁看不见。
  现通过显式 `CONSTRAINT_SURFACES` 纳入（扫描 60 → 63 文件）；逐个改坏实测：模板/CI 分别报
  `file:line`，仓库 pin 低于 recipe 下界时也报 `pixi.toml:113 ... wider than the package run-pin`。
  `deploy/bench-repro/pixi.toml` 刻意排除：它是复现历史基准的冻结配置，不是安装指令。

- **`nova create` 生成的工程从第一步就装不上**：`src/nova/cli/scaffold.mojo` 的 manifest 模板写
  `[project]`（pixi 已弃用）、不声明 `platforms`（`pixi install` 直接 `unsupported-platform`）、
  **完全不声明 `nova` 依赖**、channels 只列两项（缺 nova 发布渠道 `mojo-force`），还把 mojo 钉在
  `>=24.5`（当前是 1.2.0）、`run` task 用裸 JIT（ORM 应用解析不到 sqlite3/PyGIL 符号）。
  改为 `[workspace]` + `platforms` + 四源 channels + 读者可真正解析的 nova/mojo 区间 +
  「`mojo build` 带双库参数再执行」，并在生成入口里提示 `pixi run run`（不再是发布包里没有的
  `nova run --reload` 和已删除的 `pixi run mojo` task）。nova 下界取自 `nova.version.__version__`、
  上界取下一个 major，避免模板里再写死版本。
  `tests/test_cli_unit.mojo` 新增生成 manifest 与运行提示的结构性断言（先红灯后修复）；
  该单测原先没有 CI task，现接入 `cli-unit` 门禁（CI `gates-full` 与 pre-push 共用）。
  端到端实测：当前源码编译的 CLI 生成工程 → `pixi install` → `pixi run build` → `pixi run run`
  起服成功，lock 解析到 `nova-5.0.2`。

- **文档里的 CLI 预检命令是坏的（退出码丢失 + PATH 误报）**：`docs/deployment.md` 给的 wrapper 写
  `_ = run_cli()`，把 `run_cli()` 返回的退出码丢掉——实测 `--doctor` 报告 `ok:false / exit_code:1`
  时 shell 仍拿到 0，靠 `&&` 搭的部署门禁形同虚设。改为仓库自身 `src/main_cli.mojo` 的正确写法
  `from std.sys import exit; exit(run_cli())`（实测失败命令 rc=1、help/create rc=0）。
  另：文档第 3 步直接执行二进制，使 doctor 的 `compiler` 项因 `mojo` 不在 PATH 而误报 fail；
  改为 `pixi run /tmp/nova-cli ...`（实测同一 app 项目从 ok:false 变 ok:true）。
  `docs/production-toolkit.md` 教裸 `nova serve --doctor`（发布包根本不提供 `nova` 可执行文件），
  已改为通过 `$CLI` + `pixi run` 并指向 deployment.md 的前置条件。
  顺带实测：发布包用户编译 wrapper **无需 `-I src`**（CLI 模块随包预编译），已在文档中注明。
  新增 `cli-docs` 门禁静态拦截这两类写法（55 文件，~10ms）。

- **可下载的教程示例读者跑不起来（JIT 链接坑）**：`docs/examples/{todo,bookmarks}-tutorial/pixi.toml`
  与两份教程正文的 `pixi.toml` 片段里，`run`/`test` 用裸 `mojo run src/...`——发布包应用在 JIT 路径下
  解析不到 `sqlite3_*` / `PyGILState_*`；`-Xlinker` 对 JIT 无效，`LD_LIBRARY_PATH` 也不够，`build`
  任务同样缺库。四处统一改成「`mojo build` 带 `-L$CONDA_PREFIX/lib -lpython3.14 -lsqlite3` 后再执行」。
  `tutorial_smoke.sh` 用 `-I src` 编译，从不走发布包链接路径，所以这处读者故障它看不见。
  端到端实测：todo 的 build/test/run 全过；bookmarks 的 build/run/test（13 项断言）全过。
  新增 `example-tasks` 门禁（`scripts/check_example_tasks.py`）静态拦截裸 `mojo run` 与缺库参数。
- **`docs/dev.md` 的 CLI 前提缺失**：发布包安装后 PATH 中并没有 `nova` 可执行文件（CLI 源码
  `nova.cli.nova_cli.run_cli()` 需自行写 wrapper 编译），但文档直接教 `nova create` / `nova run`
  等命令。已在页首补上可用性说明，指向 `deployment.md` 的 wrapper 做法与 `getting-started.md`
  的发布包用法。

- **可下载的示例工程仍钉着过期依赖（`docs/examples/*/pixi.toml`）**：上一轮修了两份教程正文里的
  `pixi.toml` 代码块，但同源的**独立示例文件**（随站点发布、读者可直接下载）还写着
  `mojo = ">=1.0.0"` / `nova = ">=1.0.0,<1.1"`——从下载入口进的读者照样 `pixi install` 失败。
  已改为 `>=1.2.0,<2` / `>=5.0.2,<6`，两份配置均用 `pixi lock` 实测解析到 `nova-5.0.2`。
  顺带堵住 `doc-version` 门禁的三个盲区：①扫描面从 `docs/*.md` 改为**递归**（`docs/**/*.md` +
  `docs/**/*.toml`，跳过 `.pixi` 等点目录），示例文件不再漏；②新增 **channel 存在性**检查——
  凡声明 `nova` 的文件必须列出 `prefix.dev/mojo-force`（nova 的发布渠道，`scripts/publish.sh`），
  这正是 bookmarks 教程当天缺 channel 那类不可解算问题，区间算术看不出来；③错误信息在
  nova/mojo/channel 三类问题间已区分，直接指到 file:line。全部静态检查，无网络依赖。

- **两份教程的起步 pixi.toml 装了就跑不起来**：`docs/tutorial.md` 与 `docs/tutorial-bookmarks.md`
  的示例依赖仍写 `nova = ">=1.0.0,<1.1"` / `mojo = ">=1.0.0"`，而当前发布是 5.0.2——读者照抄
  `pixi install` 直接解算失败（`<1.1` 匹配不到 5.0.2）。改为 `nova = ">=5.0.2,<6"` /
  `mojo = ">=1.2.0,<2"`（后者与 version.md 5.0.1 的 run-pin 教训一致，防解到 1.1.0 final 编译不过）。
  `tutorial-bookmarks.md` 另有 `[project]`→`[workspace]`（pixi 0.81 已弃用旧名）与 channels
  补全（原只有 `modular-community`，缺 max/conda-forge/mojo-force，nova 及其依赖解析不到）。
  两处配置均用 `pixi lock` 实测解析到 `nova-5.0.2`。

- **文档与工程止损（第一周 7 项）**：一批影响新手可用性与可信度的问题集中修复。
  ① **文档版本口径四处打架**：`getting-started.md`（写 `Mojo 1.0.0` / `mojo>=1.0.0,<1.1`）、
  `tutorial.md`（`nova 0.12+`）、`tutorial-bookmarks.md`（`Nova 0.13`）、`support.md`（`5.0.0` / `Mojo 1.0.0`）
  与新基线 `mojo>=1.2.0,<2` 冲突 —— 照 `getting-started` 抄会装到 Mojo 1.1，触发已知的
  `Mojo precompiled file is incompatible` 报错；统一为 `mojo>=1.2.0,<2` / `Nova 5.x`。
  ② **`getting-started.md` 坏命令**：`mojo run -e`（mojo 无 `-e`）、`-I ${PREFIX}/lib/mojo`（`$PREFIX` 不存在，
  应为 `$CONDA_PREFIX`）、示例缺 `from nova.http import Response` —— 逐字照抄编译失败，全部改正并实测编译通过。
  ③ **`Makefile` 的 `upload`/`publish` 是坏的**：`export PREFIX_API_KEY=... & bash scripts/publish.sh` 里的 `&`
  把 export 丢进后台子 shell，key 传不进 `publish.sh`，必然失败 —— 改为 `pixi run publish`（env 注入 key）；
  `make clean` 补清根目录残留产物（`nova` / `nova_server` / `*.mojoc` / `oauth.db`）。
  ④ **`sdk/python/` 缺 README**：`pyproject.toml` 声明 `readme = "README.md"` 但文件不存在，`pip install .` 报错 —— 补齐。
  ⑤ **SBOM 漂移**：`DEPENDENCIES.md` 停在 flare 0.2.0 / json 0.1.1 / 85 包，实际 lock 是 0.4.2 / 0.2.1 / 96 包 ——
  重新生成，并新增 `scripts/check_sbom_sync.sh` + 接入 `gates.sh` fast 档（`sbom-sync`），防再次漂移。
  ⑥ **删除垃圾文件 `gh-settings.yaml`**：一份 GitHub 404 页的无障碍树抓取残留（11KB），已被 git 跟踪。
  ⑦ **docs 站 `mojo` 代码块零高亮**：highlight.js 无 mojo 语言包 —— `overrides/main.html` 把 `language-mojo`
  按 python 规则补高亮；并新增 `pixi run docs-serve` / `pixi run sbom` task。
  另修 `ci.yml` benchmark job 的 `-o nova`（写仓库根污染 checkout → `/tmp/nova`）。

- **core.datetime ISO-8601 解析日历校验**（行为正确性修复）：`_parse_iso_ms` 建立在 Hinnant days_from_civil 纯算术上，从不校验日历——`2020-13-01` 被静默滚成 2021-01-01、`2020-02-30` 变 2020-03-01、`1900-02-29`（非闰世纪年）变 1900-03-01，CPython `fromisoformat` 对全部 raise。任务历史时长按这些时间戳差值计算，错一个月属静默数据损坏。现校验 month/day 范围（含闰年规则），错误信息 `month/day out of range`。新增 `tests/test_core_datetime.mojo` 6 组：锚点逐毫秒对齐 CPython、小数秒截断语义、日历校验（1900/2100 拒绝、2000/2024 接受）、坏形状拒绝、`iso_diff_ms` 已知差值、now 形状 + 往返 <1s。TDD 先红后绿；变异验证闰年规则退化 → 红。

- **CLI 横幅与 `--help` 自报上一个版本号**（`src/nova/version.mojo`）：`__version__` 副本停在 `5.0.0`，
  而 `VERSION` 已是 `5.0.1` —— 4.1.3 把横幅从手打字符串改为读 `nova.version` 时，读的正是这份会漂移的
  副本；`test_cli_unit` 的断言是 `version_string() == "v" + __version__`（两边同源，结构上抓不到漂移）。
  修版本号本身，并把 `nova/version.mojo` 纳入 `scripts/check_version_sync.sh` 的跨文件比对（此前只比对
  VERSION / pixi.toml / recipe.yaml / README 徽章 / Dockerfile 五处，唯独漏了用户真正看到的那一处）。
- **`scripts/publish.sh` 同版本多 build 时上传必失败**：脚本按**版本号**筛产物，重发 build（`_0`/`_1`）
  时旧的 `_0` 也被收进上传清单，服务端拒绝覆盖已存在的 build ⇒ `set -e` 让整次发布死在第一份旧产物上
  （与 3.1.0 被 1.0.0 挡住同源，只是这次在同版本内部）。改为按平台分组、每组只取 build 号最大的一份；
  新增 `PUBLISH_DRY_RUN=1` 预览将上传哪些文件（不写频道、不需要 key）。
- **并行 MCP 路径丢失 Bearer 认证、且只能打 HTTP**（`parallel_tools=True`，`src/nova/agent/parallel.mojo`）：
  并发 worker 的请求头里没有 `Authorization`，带 `bearer_token` 的 MCP 端点走并行路径全部 401（串行路径
  `mcp/client.mojo` 一直是对的）；同时 worker 只造 `HTTPConnection`，`https://` 端点在并行模式下根本连不上。
  endpoint 编码由 `base_url|session_id|timeout_ms` 扩成四段（末段 bearer，无 token 为空），worker 按
  scheme 选 `HTTPSConnection`/`HTTPConnection`。此前该路径没有测试，现由 `tests/test_agent_parallel.mojo`
  活体钉住（本地捕获服务器验证真实发出的 `Authorization`/`MCP-Session-Id`，生成代码断言 https 分支）。
- **Agent 审批表与 SSE 历史无界增长**（`src/nova/agent/state_cell.mojo`）：审批表此前只增不删，长驻进程
  无限增长且 `tool_approved` / `approval_id_for_message` 每次工具调用线性扫全表；SSE 重放历史同样无界，
  每个新订阅者全量复制。现在两者都有上界、可调、按最老优先淘汰：审批表 `approval_table_max`（默认 128）
  先淘汰最老的**终态**条目（rejected/completed/failed——任何扫描与判定都不会再匹配它们；`GET /agent/{id}`
  的 `completed` 可读性在表内有余量时保持不变），全都在途才淘汰最老的 pending；SSE 历史 `sse_history_max`
  （默认 256）只裁内存重放窗口，开持久化时订阅者仍从 SQLite 日志补齐。两条扫描的匹配语义未变。

### Security

- **签发与验证都拒绝空 `secret`**（安全自查发现，README「未验证」段已记结论）：此前 `jwt_create` / `jwt_verify`
  对 secret 零校验，docstring 里的「>= 32 bytes recommended」只是一句散文 —— 而空 HMAC 密钥不是弱密钥而是
  **没有密钥**，任何知道算法的人都能伪造出会被接受的令牌。现在两侧都在入口抛错（错误信息里带 `empty`），
  由 `tests/test_jwt.mojo` 的 `test_empty_secret_is_refused` 钉住（顺带断言真 secret 仍能签发/验证，防止
  这道闸把正常用法一起挡掉）。≥32 字节仍只是建议：强制会打断现有部署，故不动。

- **RESP 客户端：对端声明的长度在上限之内才被采信**（`nova.tasks.redis_client`）。bulk 长度此前直接
  交给分配器、数组长度直接进循环、控制行没有长度上限 —— 于是 `$1099511627776` 让进程在分配器里
  `ABORT`（不是可捕获的 `Error`，是整个 worker 没了），`*1000000000` 让读端等一个永不到来的元素，
  不带 CRLF 的控制行则无限增长缓冲。现在三者都在动手之前拒绝：bulk ≤ 512 MiB（Redis 自己的
  `proto-max-bulk-len` 默认值）、数组 ≤ 1,048,576 元素、控制行 ≤ 64 KiB。由
  `tests/test_redis_reply_parsing.mojo::test_framing_limits` 钉住，并带反向 tripwire
  （普通 bulk / 4 KiB bulk / 数组照旧解析）；去掉上限的变异会立刻 `ABORT`（已验证）。

### Changed
- **OpenAPI `_js` 转义回归网**（`test_openapi.mojo` 新 case）：`_js`（JSON 字符串字面量转义，146 处调用）零直接测试——新 case 用引号/反斜杠/LF/CR/TAB/多字节字符做 emit → `loads` 往返 byte-exact 断言，外加**逐字节扫描**： emitted 字面量中不允许出现裸控制字节（RFC 8259 禁止，尽管 std `json.loads` 宽容接受——浏览器/Swagger UI/Python json 都会拒绝）。curated 3 变异：LF/TAP 转义分支退化成裸字节 → KILLED（字节断言抓回；loads 往返断言抓不住——探针证实 std parser 接受裸 LF）；尾部追加边界退化 → 良性存活（空切片追加无观察差异，入白名单）。
- **模板 registry 回归网补强 + curated 变异 3 发全杀灭**：`_test_block_extends` 原来只断言 status 200——`{% extends %}` 方向翻转（parent 当 child 渲染）也绿。补 body 断言（child 的 block 覆写生效、parent 默认块不出现、外层 `<html>` 保留）。curated 3 变异：extends 方向翻转 → KILLED（新 body 断言）；`render_response` 的 Content-Type 篡改成 text/plain → KILLED（content-type 断言）；registry add 退化 no-op → KILLED（所有渲染 raise not-found）。`http/template` 的转义/编译核心在 flare（不可审计），nova 侧锁定的是 registry 语义与响应头。
- **文档引用存在性门禁**（`scripts/docs_ref_check.py`，gates-full 第 8 道）：docs 里每个指向 `docs/ tests/ scripts/ src/ deploy/ tools/` 的路径引用必须解析到真实文件——指向已删除文件的文档链接读起来无恙，读者点击才知失效。审计实测 339 处引用（首跑人工脚本）零真缺失：14 个"缺失"全是外部仓库前缀被宽松正则截断（`nova_starter/`、`../flare/`、demo 工程）与教程教学新建路径。门禁固化版扫描 191 处：外部仓库前缀天然不匹配正则、教程页与 `docs/plans/` 冻结档案豁免、`docs/examples/` 内相对路径按 example 目录解析。fail 即 exit 1，防文档链接烂掉。
- **批量变异测试工具**（`tools/mutate.py`，新增）：把每轮手工两发的变异验证系统化——声明式变异清单、自动 备份→替换→编译→运行→记录杀灭/存活→还原（结束字节级校验还原）。对三个高价值模块首跑 9 个变异**全部杀灭**：json_escape 4/4（换行/tab 转义丢弃、needs_escape 恒否、反斜杠失格）、httpdate 3/3（星期偏移错一位、越界返回日期、RFC 850 两位年窗口塌缩）、negotiation 2/2（通配越权 exact、type/* 丢失中间特异性）。零存活变异 = 这三个套件对语义级变异无盲区。`--list`/`--json`/退出码（0=全杀灭）可挂门禁或 CI。
- **客户端认证回归网**（`tests/test_http_auth.mojo`，新增）：锁定最后一个零覆盖单元 `http.auth`（56 行，provider 层的 ApiKeyAuth）。6 组：默认头 X-API-Key、自定义小写头名逐字写入、**空 value 设任何头**（"未配置密钥"等价于无认证——本地服务器 Ollama/vLLM 依赖的语义）、空头名 no-op、对同名头 apply 是替换（配置期一次性应用，最后配置胜出）、HeaderMap 大小写折叠语义记录、BearerAuth/BasicAuth 经同一 apply 缝隙锁定 Authorization 拼写。变异验证（and 退化 or）红后还原。行为审计扫过 httpdate/negotiation/i18n/json_escape/request/cookie 均扎实；并发原子性压测不可行（Mojo 1.0 无 std.threading，Python 线程调不到 Mojo struct），已留档。
- **session store 内在行为回归网**（`tests/test_session_store.mojo`，新增）：`test_session.mojo` 只驱动 middleware 端到端，store 自身契约从未断言。9 组 case（纯离线 memory 后端）：载荷编码往返（多字节值/引号/反斜杠/换行）、旧版非字符串值保留 JSON 拼写的兼容承诺、腐坏载荷 raise、`_to_int` 绝不静默 0、`_parse_addr` 坏地址 raise、`ttl_sec=0` 立即过期（单调钟 `now>=deadline` 墙钟步进不能改变会话寿命）、懒删除、sweep 恰好删过期项、delete 双边弹出。变异验证两发（过期边界 `>=` 退化 `>`、非字符串值丢弃）均红后还原。
- **raw 路由道与准入门回归网**（`tests/test_routing_raw.mojo`，新增）：`routing.raw`（reactor 线程上的精确匹配 `METHOD /path` 道）与 `ConcurrencyGate`（`max_concurrent` 背后的每路由准入计数器）零直接测试。8 组 case：`_raw_key` 第一个 `?` 剥查询串；lookup 精确命中/按方法分键/查找侧剥查询/尾斜杠不同路由/大小写敏感锁定（docstring 约定，防无意识归一化）；`methods_for` 双方法收集（405 Allow 头）；offload 旗标置位；ConcurrencyGate 的 disabled 恒放行、enabled 到限拒绝且撤回自身自增（计数器保持精确在途数）、release 恢复、副本共享堆上计数器。变异验证两发（不剥查询、拒绝不撤回）均红后还原。
- **agent engine_loop 回归网**（`tests/test_engine_loop.mojo`，新增）：`_estimate_prompt_tokens`、`_llm_chat` 主备切换、vendor 预设填充只被 `Agent.run` 间接驱动，契约从未断言。5 组 case（OpenAI mock server）：估算为正且随消息量单调；健康主端点 fallback_count 保持 0 且服务端 usage 穿透；主死（端口 9）+ 备活 → 备份应答且 fallback_count 恰为 1、`nova_agent_fallbacks_total` 落账；无备用 → 主错误原样传播；vendor 预设把占位符模型 `gpt-4o` 替换为 `deepseek-chat`——经 `agent.llm` trace span 的 model 属性观察（eff_model 无其它出通道：错误信息不含 base_url，ChatResponse.model 不进 _LlmReply）。变异验证两发（删 fallback 计数、预设不替换占位符）均红后还原。
- **agent SSE 事件总线回归网**（`tests/test_agent_events.mojo`，新增）：`agent.http_events` 只被 http_approval 间接执行，自身契约从未断言。8 组 case：`_build_frame` 逐字节断言（紧凑 JSON、空字段 **省略**而非 null、非 ASCII 原样）、有界重放历史裁剪、扇出、慢消费者看门狗（队列到上限标记 closed 并退役而非静默丢帧）、`_sse_close` 按身份退役（同形孪生 dict 存活）且幂等、`GET /agent/events` 令牌门（无/错 Bearer/错 ?token= 全 401）。`AgentEventSource.next` 不可测（flare 的 Cancel 以 .mojoc 分发、无源码、无树内构造先例），docstring 记录。变异验证两发（content 恒写、慢消费者不标 closed）均红后还原。审计剩余项分诊：trace.export（test_otlp ✓）、mcp.wire（mock server ✓）、devtools.panel（纯 HTML 资产）均可接受。
- **cli serve 启动器回归网**（`tests/test_cli_runner.mojo`，新增）：`Runner`（`nova serve` 的进程管理器）与 `link_flags` 零直接测试。8 组 case：`link_flags` 形状（防 PyGILState_Ensure 链接失败）、`_probe_port` 真监听/死端口、`_exit_code_or_minus_one` 三语义（None→-1、int 原样、0 保持 0）、worker 起/停生命周期、 `_first_exit_code` 死 worker 报退出码、`_await_ready` 有监听立即 True/worker 已死快速 False（不空等 10s）、 `parse_and_run --help`。不可测分支已记录：`run_cli` 未知命令分支需 C 层 argv，Python 注入无效。变异验证两发（None→0、probe 掩盖死端口）均红后还原。
- **core uuid/fsio 回归网**（`tests/test_core_io.mojo`，新增）：两模块零直接测试——消费者只把它们当依赖跑，从未单独断言。`uuid_v4` 的 RFC 4122 形状（连字符位置、版本/variant nibble、小写 hex）+ 1000 次零碰撞 + hex 形式；fsio 的 UTF-8 往返、二次写截断、空文件、`read_file_split_nul` 的 cmdline 形状、file_size/-1、rename/remove 生命周期、append 三件套、缺失文件报错。变异验证：版本 nibble 错位 → 红。**审计方法升级**：基于 `__init__` 再导出图 + 测试 import 闭包的精确审计落地（227 模块 170 覆盖），经人工分诊（剔除 __init__ 桶文件、纯表数据、C 绑定与间接验证者）后 core.uuid/fsio 是仅剩真缺口。
- **agent HITL 审批门回归网**（`tests/test_agent_approval.mojo`，新增）：`agent.http_approval` 与 `state_cell` 的审批半区零测试（人工复核确认——`engine_loop` 经 `agent.mojo` 再导出已被 test_agent 的 mock server 覆盖）。9 组 case：`ApprovalGate.decide` 三语义（未开审批一律放行/开审批未批等待/已批工具放行但不外溢）、handler 生命周期（未配置 503、未知 id 404 且先于任何 LLM 调用、status 文档形状、reject 全流程含二次 409、approve 对已决策 409）、SQLite 持久化（落库→全量 reset→惰性恢复字段完整）。approve 的 200 重放路径仍由 test_agent 的 OpenAI mock server 覆盖。变异验证两发（gate 恒真 / 恢复禁用）均红后还原。
- **graphql 三个行为修复**（`parser.mojo`/`types.mojo`）：1) **alias 完全不支持**——`{ a: hello }` 把别名当字段名查（Unknown field: a），GraphQL 核心语法；parser 现解析 `alias: field`，顶层与嵌套层的响应 key 均用别名（同一字段双别名产出两个 key，不再以本名出现）。2) **fragment 的 type condition 拒绝根类型**——`... on Query` 报 Unknown fragment type（根类型不在 types 表），在 fragment 校验处加根类型放行（`_is_root_type`），`_type_exists` 保持纯表查询以维持 Subscription 的开放类型语义（曾试过在 _type_exists 特判，破坏了 http 层 subscription 的 200 路径，被 test_graphql_http 抓回）。3) **`__typename` 返回 schema 元数据名**而非根操作类型名——按 spec 返回 Query/Mutation；原测试锁定了错误行为，已改断言。test_graphql.mojo 新增 5 个回归（alias 响应 key、根 fragment、depth 预算拒绝、state 往返、limits 校验），59 测试全过。**教训**：模块级"零测试"扫描会把包级再导出的 import 误判为未覆盖——graphql 其实有两套测试（test_graphql 59 项 + test_graphql_http），扫描结论必须人工复核。
- **ws 子系统回归网**（`tests/test_ws.mojo`，新增）：整个 `nova.ws` 此前零测试引用，`bus.drain` 还承诺了一个不存在的 `tests/test_wsroombus.mojo`（已改为指向真实文件）。覆盖 `WsHeartbeat` 策略（默认值、`missed_pongs` 算术、bind 时不变量与 2x 边界、`to_hub_config` 的 poll_tick 双重钳制）、`WsRoom` 成员语义与 deliver-or-drop 短路、`_room_text` 的回声/异房/畸形 push 静默 drop、`WsRoomBus` 对真 Redis 的跨 worker 交付/自滤/`_MAX_PER_PUMP=64` 上界。变异验证：反转 origin 过滤 → 红。Redis 不可达时 SKIP 降级。
- **orm/pg libpq FFI 直连集成测试**（`tests/test_pg_live.mojo`，新增）：连接/参数线上类型往返/NULL 与空串真线缆区分/事务与 savepoint/prepare 复用/SQLSTATE 映射（23505、22012、57014+会话恢复）/affected_rows；无服务器时 SKIP 降级。**修复**：`PostgresDriver.connect` 与 `ConnectionPool` 此前强制 `postgresql://` 前缀，libpq conninfo 字符串（peer-auth unix socket 的唯一表达方式）直接被拒；pool 工厂的"剥前缀再拼回"对 conninfo 是切坏，改为透传。`scripts/db_faults.sh` 支持调用方直接给 `NOVA_TEST_PG_URL` 跳过 docker 编排。
- **orm/pg 纯逻辑层回归网**（`nova.orm.pg` 整包 5.9k 行此前零测试引用）：`ConnectionConfig` 的 conninfo 引用补齐 libpq `isspace()` 全集（此前漏 `\r`/VT/FF——CRLF 文件粘贴的密码不被引用，会在 libpq 解析器里被静默截断）；`text` 编解码往返（整数边界与溢出拒绝、NaN/Infinity、bytea 十六进制、日期时间含 1970 前负值、timestamptz 偏移）；`Params` 链式与 OID 对齐；`sqlstate` 提取与重试谓词；`Row` 的 NULL/空串区分与错误质量。接进全量第 2 节。
- **cron 星期字段语义纠正**（`nova.tasks`）：文档写 `0-6, Sunday = 0`（crontab 语义），匹配却直接对 Python `weekday()`（Monday = 0）——按文档写 `"0 3 * * 0"` 会在周一凌晨静默跑偏一天。匹配改为 `(weekday() + 1) % 7`，固定日期锚定测试锁死。
- **第三轮审查：文档漂移与测试盲区**：六处 docstring 与实际行为不符已订正（sse 快速入门的坏 import、`compact()` 的保留规则、`_truncate` 的转义声称、`sse_bearer_ok` 的机制名、a2a 端点名）；零测试引用的公开 API 补回归网（agent 持久化 6 函数、405 `Allow`、`LegacyErrorBodiesMiddleware`、template `load_dir`/`add_file`、`request_json`）；孤儿脚本 `scripts/db_faults.sh` 接进全量序列第 77b 节。
- **并发安全与静默失败第二轮审查修复**：MCP store 的四处 check-then-act（订阅者池/`sampling_next_id`/`_mcp_store`/handler 注册）改原子原语（`setdefault`/`itertools.count`），sampling id 冲突曾是跨会话答案串台；`QueueWorker`/`ReliableQueueWorker.run_forever` 套恢复循环（连接错误退避重连，其他错误留痕继续），一次 Redis 断连不再永久杀死消费线程，`TaskBroker.reconnect()` 可重建 socket；scheduler 注册路径入锁（`_next_id` 曾可发出重复 job id）；pipeline 内存 run 表按 200 封顶淘汰；trace 桥接槽的 drain 读侧与写侧共享同一把锁（此前重复导出 span）；history 写入失败不再吞掉 `retry_or_dlq`（plain 路径曾直接丢任务）；`from_openai` 对 tool-call 回合的标准 `content: null` 不再产出字面 "None"；七处 unjustified 静默吞错补 stderr 或改 400。
- **MCP 客户端丢弃内容块显式留痕、超时常量收敛**（`nova.mcp.client` / `nova.mcp.types`）：`call_tool_text` 跳过非 text 块与 `read_resource` 渲染二进制块为空行此前完全无痕 —— 现拆出纯函数（`_skipped_types` / `_count_blob_blocks`）记录被丢弃的块类型与数量，join 时各写一次 stderr；10s 超时从三处裸数字收敛为 `MCP_DEFAULT_TIMEOUT_MS`。
- **MCP 全局 store 补齐过期清扫**（`nova.mcp`）：authorization code 改为**首次兑换即消费**（RFC 6749 §4.1.2）——失败尝试（错 verifier / redirect 不匹配）不再留下可重试的 code（此前可被暴力试 PKCE 直到 600s TTL）；session 记录带 `expires_at`（1h 滑动续期，查找即清扫，被拒 subject 不替别人续期）；sampling `pending`/`results` 带时间戳，新请求时惰性清扫 600s 以上条目；过期 token 在 `_oauth_token_entry` 里见即删。以上四类条目此前只写不清，长命进程上无界增长。
- **`TaskHistory.record` 加 per-record 分布式锁**（`nova.tasks.history`）：读-合并-写临界区在 Redis 锁（`SET NX PX` 走 Lua，释放带 owner 检查）内执行，8s 获取上限 > 5s 租约；超时则硬闯并留 stderr 痕迹。多 worker 并发记录同一任务不再丢 attempts/时间戳，状态索引迁移不再把 id 留在两个状态列表。
- **scheduler 调度循环不再静默吞错**（`nova.tasks.scheduler`）：submit 失败（executor 关闭/过载）与 cron 解析失败都写 stderr——前者此前任务静默丢失，后者静默推迟一小时。
- **MCP SSE 帧解析兼容 CRLF**（`nova.mcp.sse`）：抽出纯函数 `_pop_sse_frame`，`\n\n` 与 `\r\n\r\n` 终止符都认、帧内裸 `\r` 行尾归一——此前只认 LF，CRLF 服务器/代理的帧永远切不开（缓冲无界增长、通知永不解析）。
- **`mcp_notify` / sampling 帧改 JSON 写器组装**（`nova.mcp.session`）：`dumps` 替代字符串拼接，method 含引号不再产出非法 JSON（帧注入面）。
- **工具异常默认脱敏**（`nova.mcp.dispatch`）：`isError` 块只回通用文案，完整异常写服务器 stderr；`mcp_set_verbose_tool_errors(True)` 可还原旧行为。超时保留 `timed out` 文案（确定性、无内部信息）。
- **CI 加全量测试兜底 job**（`test-full`）：`pixi run test`（45 min 预算）。原有三个测试 job 只挑代表性单节，150 节里的 tasks/gateway/worker/a2a_e2e/mcp_sse 等不在其中——本地全量才抓到的 `/agent/stream` 队列 bug，CI 与静态门都曾沉默。

- **审批表的两条线性扫描改为直接寻址**（`nova.agent.state_cell`）：`approval_id_for_message`（防
  replay 分叉）与 `tool_approved`（HITL 授权门，agent 循环里每次工具调用都走）原本各扫一遍
  `approval_order`。现在维护两张索引（message → 最早在途条目、tool → 任一已批准条目），写入 /
  状态变迁 / 终态淘汰（`_approval_shrink`）三处同步维护。因为是**授权门**，索引命中仍对条目本身
  复核，任何失配回退到原扫描——索引故障只会变慢，不会把门放宽；索引内容另有白盒断言（回退扫描
  会让黑盒测试无法区分「索引正确」与「回退兜底」，第一版变异因此漏网，白盒断言后才红）。
- **SSE 事件重放加窗口**（`nova.agent.store`）：`persist_load_events` 原本 `SELECT` 整张
  `agent_events` 表 —— 长命进程重启后把所有历史帧载入内存，只为被订阅队列的 `maxlen` 截掉前段。
  现在接受 `limit`（`DESC LIMIT` 后反转保发布序），订阅重放按队列容量
  （`SSE_SUBSCRIBER_QUEUE_MAX=1024`）取**最新**一窗；`limit<=0` 保留全量语义。
- **慢 SSE 订阅者在队列写满时被移除**（`nova.agent.http_events` / `nova.mcp.session`）：
  有界 drop-oldest 队列只解决了 OOM，卡死的客户端仍会永远挂着连接、静默丢帧。现在写入端在队列
  达到容量时置 `closed` 并将其从扇出列表摘除 —— 消费端把已排队帧发完再 EOF（ graphql 订阅路径
  经 `put(timeout)` 做的是同一笔交易），EventSource 客户端自动重连并重放持久化窗口。统一的判定
  原语 `subscriber_queue_full` 落在 `nova.http.sse`；`/agent/stream` 的订阅队列也顺势换掉手搓
  `list`（全量测试抓到的漏网：`popleft` 消费端与 list 队列不兼容）。
- **Datastar 的 `PatchElements` 在构造时校验 `mode` / `namespace`**（`nova.datastar`）：未知 mode
  （把 `inner` 写成 `insert`）此前会原样发到线上、被客户端静默忽略，一个字母的错误变成「补丁为什么
  不生效」。现在构造即 `raise`，与 `nova.http.negotiation` 拒绝不支持单位的既有口径一致；校验覆盖
  八个 `PATCH_MODE_*` 与 `""`/`svg`/`mathml` 三个 namespace。**这是一处编译期破坏**：
  `PatchElements(...)` 与 `patch_elements(...)` 现在标 `raises`，调用点需处于 `raises` 上下文
  （仓库内 2 处调用已在 `raises` 中，直接编译通过）。
- **agent 的 vendor 预设改为单一来源**（`nova.agent.vendor`）：`_vendor_defaults` 原本硬编码第二份
  预设表，自述「mirrors `nova.llm.extra`」——改一处工厂、agent 仍指向旧端点的典型漂移形状。现在
  直接读工厂字段投影，不保存副本；`test_vendor_defaults_match_llm_extra` 断言五个厂商逐字段一致
  （做过变异验证：把 qwen 的 base URL 改错一个字符，该测试立刻红，其余 20 条仍绿）。
- **流式响应不再每个 chunk 探测一次回调**（`nova.agent.vendor._stream_reply`）：`import_module("builtins")`
  + `id()` 比较原本写在 chunk 循环体内，一次流式回复几百个 chunk 就是几百次 Python 往返；移到循环外
  只算一次，行为不变（`test_run_stream_tool` 钉住）。
- **并行 MCP 调用的 endpoint 改结构化传参**（`nova.agent.parallel` / `engine_tools.mojo`）：原本把
  `base_url|session_id|timeout_ms|bearer_token` 拼成一串、在 worker 里 `split('|')` 还原，而
  `session_id` 由**服务端**控制 —— 含一个 `|` 就整体错位（症状像传输失败，实为数据完整性 bug），
  bearer 也被迫塞进同一字符串。改为传 `{"base","sid","timeout_ms","bearer"}` dict；
  `test_parallel_call_survives_pipe_in_session_id` 用 `sid|with|pipes` 钉住（旧实现报
  `'dict' object has no attribute 'split'`）。
- **并行 fan-out 的线程池加上限**（`nova.agent.parallel.PARALLEL_MAX_WORKERS = 32`）：
  `max_workers=len(reqs)` 按调用方输入决定线程数，一个 200-call batch 就起 200 个线程。实测 64 个
  并发请求对 loopback 服务的 in-flight 峰值只有 ~8（GIL 与建连开销占主导），两种实现测不出差异，
  故该契约以**代码级断言**钉住（与 https 分支同风格），并写明为何不做实测。
- **`tools/list` 加缓存 + 显式失效入口**（`nova.mcp.client`）：`engine_tools.mojo` 每个 batch 对每个
  client 都调 `list_tools()`，此前每次都是一次活的 `tools/list` RPC —— N client × 每 batch，全部
  发生在 fan-out 之前的空转。现在会话内缓存，`refresh_tools()` 强制重取，`connect()` / `close()`
  自动失效；mock 新增 `toolsListRequests` 计数，测试断言「两次 `list_tools` 只发一次 RPC」。
- **SSE 订阅队列改有界 `deque`，消费侧 `popleft`**（`nova.http.sse` / `agent/http_events.mojo` /
  `mcp/session.mojo`）：agent 与 MCP session 的订阅队列原是无界 `list`，一个卡住的客户端就能把帧
  堆到 OOM；且 `list.pop(0)` 每帧 O(n)（MCP 会话流每次写都付）。统一到
  `new_subscriber_queue()` = `deque(maxlen=SSE_SUBSCRIBER_QUEUE_MAX=1024)`，溢出丢最旧帧（宁可断流
  也不 OOM），消费侧 `popleft` O(1)。

- **工具链升到 Mojo 1.2 + flare 0.4.1 + json 0.2.1**（2026-11-05）：flare 0.4.1 把依赖抬到
  `mojo >=1.2.0` + `json >=0.2.1`，nova 连锁升级。迁移内容：`Atomic[Int]` 静态调用改
  `Atomic[DType.int64]`（1.2 收紧为 `Atomic[dtype: DType]`，dtype 从指针推导）；
  `CStringSlice`/`as_c_string_slice` 弃用换 `CStringSpan`/`as_c_string_span`；
  `pthread_mutex_lock/unlock` 的 external_call 实参从 `UInt64` 改指针（1.2 对同一 C 符号的
  声明全局唯一且须与 std.ffi 一致；cache/store、observability/registry、trace/native 三处）；
  SSE 管线 `TcpStream/TlsStream` → `ClientStream`（flare 0.4.1 流式下载统一返回
  `HttpDownload[ClientStream]`）；Mojo 1.2 新报的 65 处 no-op `^` 转移清扫。
  **1.2 的 `std.python` 有一个持有回归**：`Python.list().append` 不再保活 fd——
  `held.append(pair)` 惯用法下 socketpair 被 EBADF 掐断（RESP 解析与 WS room bus 两个测试
  受累），改用 builtins 属性锚定。**worker.mojo 的 `workers` Popen 列表是同款惯用法，
  已实测不受影响**：Popen 在 list 持有下跨多轮 `poll()` 全程存活，`--workers 2` 真机冒烟
  4×200、SIGTERM 后全部 drain 干净退出——多 worker 模式在 1.2 下照常工作。
  验证：全量回归 148/148、gates-full 7/7、节 53 h2 互通 5/5（nghttp POST 随 flare 0.4.1
  的 PRIORITY 修复转绿）。
  ⚠️ flare 0.4.1 的发布包仍不导出 `ClientStream`（`flare/http/__init__.mojo` 缺一行
  re-export，私有子模块在 .mojoc 里不可寻址），当前以 env 内源码树遮蔽 `flare.mojoc`
  完成验证；**等 flare 0.4.2 补导出后，把三处私有导入改公开路径、重锁依赖即合入**。

### Added

- **GraphQL 的订阅终于出现在 SDL 与 introspection 里**（`nova.graphql.types`）：订阅一直实现
  （`subscription()` + SSE 通道），但 `to_sdl()` 只输出 query/mutation，`_introspect_schema_data`
  也没有 `subscriptionType` ⇒ GraphiQL 的文档面板里订阅「隐身」，SDL 消费者也看不到。现在两者都
  按注册情况输出，**无订阅时不输出**（避免广告一个服务端执行不了的操作）。`test_graphql.mojo` 新增
  4 例：SDL 根字段/类型/字段、SDL 无订阅时缺席、introspection 的 `subscriptionType`、以及无订阅时
  缺席——最后两条是反向断言，防「永远输出一个空 Subscription」。
- **HTTP/2 第三方互通测试**（run_tests.sh 节 53）：此前 h2 只有 Python `h2` 包的端到端 —— 客户端
  与服务端同一个作者写，共享同一个对 RFC 9113 的误读就两边都看不见。新增三家独立实现：**curl**
  （libcurl/nghttp2）GET + POST（请求 DATA 帧）+ **nghttp**（nghttp2 参考客户端）GET + 同端口
  HTTP/1.1 回退。首跑 4 绿 1 命中真 bug。
  - **命中**：nghttp 的 POST 挂住 —— 它的 HEADERS 带 PRIORITY 标志（RFC 7540 §6.2），而**已发布的
    flare 0.3.1 包**把这 5 字节前缀当 HPACK 解（`hpack: index 0`），连接被丢弃；flare 源码树里
    这段是对的 ⇒ 依赖发包与源码树不一致，等 re-release。该用例报 `SKIP ... known gap`，依赖修好
    后自动转 PASS，不需要谁记得回来删。
  - 定位过程本身也修了一处**可观测性**：`_serve_one` 的 h2 分支原为 `except: pass`，于是客户端
    看到挂起、服务端什么也不记，两侧都没有证据。现在打一行 `[nova] h2 connection error: …`。

- **厂商 LLM 工厂真机联调测试**（`tests/test_llm_extra_live.mojo`，run_tests.sh 节 127）：
  DeepSeek / Qwen / Gemini / Mistral 四个带 key 的工厂此前只有字段级单测（base_url / 默认模型 /
  环境变量名），从没跟真实端点说过话。测试对四厂通用：环境里有哪家的 key 就真跑哪家 —— 非流式补全
  （content / 模型回显 / token usage 全解析）+ 真流式，**不做模型探测**，故意打工厂文档写的默认模型
  （默认模型下线了就该响）；缺 key 打印小写 `skip:`，全缺才向 runner 报 `SKIP:`，与 Ollama live
  同一套「不红、不假绿」的契约。DeepSeek 已于 2026-11-05 真机联调通过（Qwen / Gemini / Mistral
  待有 key 的环境首跑）。首跑即揪出 `ChatRequest.model` 默认值 bug（见 Fixed）。

- **门禁单一入口 + 推送前闸门**（`scripts/gates.sh` / `pixi run gates` / `pixi run gates-full` /
  `.githooks/pre-push` / `scripts/install_hooks.sh`）。起因是一次真事故：`gate-no-bare-assert`
  从 10-19 起在 CI 里红了**整整两周**无人发现（它 10-12 就挂进了 `ci.yml`），`docs-snippet-smoke`
  则压根不在 CI 里 —— 门禁本身都对，坏的是「跑哪些门禁」散落在五个 step 与各自的命令行里，
  而红灯只出现在没人会打开的地方。
  - `gates.sh` 是唯一门禁清单：fast 档 5 道静态（实测 4.5 s），full 档再加零警告与文档片段
    （实测 621 s + 21 s，同时有 CI 作业抢核）。CI 调 full、钩子调 fast，CI 那五个独立 step
    合成一步 —— 少一个失败粒度，换「CI 与本地跑的是同一组」和一张 `$GITHUB_STEP_SUMMARY` 摘要表。
    某道红不中断其余门禁，一轮看完所有问题。
  - `install_hooks.sh` 把 `.githooks/pre-push` **复制**进 `.git/hooks/`，**不写 `core.hooksPath`**
    （改 git config 是隐式的、会影响所有分支），绕过开关 `--no-verify` / `NOVA_SKIP_GATES=1`。
  - 变异验证：插入一行裸 `assert` 后，`gates.sh` 精确报红并继续跑完其余四道；`git push`
    到临时远端被钩子拦截，`rev-list --all` 为 0（确实没推出去）；绕过开关与修好后的正常推送
    各验一次。
  - ⚠️ 仍未解决、也不假装解决：自托管 runner 是单点（机器关着，定时任务连「红」都不存在），
    钩子只保护本机工作区、可被绕过，私有仓库的外部通道只剩 GitHub 失败邮件。见
    docs/ci.md 第七节。

- **PG/MySQL 故障注入套件（`scripts/db_faults.sh` + `tests/test_db_faults.mojo`）**，并接入 CI 新 job
  `external-db`（该 job 同时跑 `db_smoke.sh` —— 此前 CI 里**没有**任何外部数据库的 job，连 happy path
  的 docker 冒烟都只在本地跑过，这正是已知缺口第 2 条的前半）。9 条故障：
  - **PG**：`pg_terminate_backend` 杀掉后端后下一条语句抛错、且服务仍可用；`statement_timeout` 触发后
    连接未被污染；事务中途被杀不留半提交；端口不可达抛错而非崩溃；池到 `max_size` 后 `acquire()` 抛错
    而非超发；租借期间死掉的连接不会被池再发出来；**空闲期间被杀的连接会被原样借出**（池不探活，
    见下）。
  - **MySQL**：`KILL CONNECTION` 后抛错且服务仍可用；端口不可达抛错而非崩溃。
  - 每条故障都对**同一条语句**做前后对照（先成功、再抛错）。少了「先成功」这一半，「它抛错了」与
    「服务压根没起来」在观测上无法区分 —— 那不是故障注入，只是连通性检查。
  - 变异验证三个：移除 `pg_terminate_backend` 调用（故障没注入 → 红）、把断言期望取反（红）、
    把本次的池修复回退（红）。三者都能变红，说明断言不是恒真的摆设。

- **PG 池 soak（长时间 + 高并发）套件（`scripts/db_soak.sh` + `tests/test_db_soak.mojo`）**，接入同一个
  CI job：4 个 worker 进程 × 2000 轮借还 × 池上限 4，服务端峰值连接 **16 = 上限**（触到且不越）；最老
  backend 的存活时长 ≈ 运行时长（连接被复用而非每轮重建）；fd 全程平稳。
  - **并发是多进程而不是多线程**：nova 的 PG 池包的是 psycopg2，而 `run_blocking` 的 offload 线程不持
    GIL —— 从那里借还在架构上就不支持，这不是「没测」而是「测不了」。多进程本来就是生产模型
    （`--workers N`，每进程一池）。进程内串行借还只会用到 1 个连接，所以先借满 `max_size` 预热，
    否则「连接被复用」断言量的是个从没长大的池。
  - 峰值断言是**双向**的：只断言「不超过上限」的话，一次峰值仅 5/16 的运行同样会通过（第一版就是这样
    空转的），所以下限也一起断言；并让每个 worker 在高位保持 3 秒，否则毫秒级的借满窗口采样器根本看不到。
  - **池 acquire 时不探活**（已知行为，已由 `_pg_fault_idle_conn_killed_in_pool` 固化）：空闲期间被杀的
    连接会被原样借出，第一条语句抛 `OperationalError` —— 探活要给每次 acquire 加一次数据库往返，nova
    不替调用方付这个代价，而 SQL 失败本来就该由调用方处理。归还时该连接被丢弃，下次借出是健康的。
  - 变异验证三个：每轮泄漏一个连接（fd 单调增长 → 红）、中途杀掉 backend 逼池重建（最老连接变年轻 →
    红）、关掉高位保持让峰值够不到下限（红）。
  - **只覆盖 PG**：MySQL 在 nova 里没有池实现（`ConnectionPool` 只支持 sqlite / postgresql），
    所以 soak 与池相关的一切目前都轮不到 MySQL。

- **MCP 会话与身份隔离**：会话与 SSE 订阅绑定令牌主体（未知/跨主体 session 分别 404/403）；
  `sampling/createMessage` 应答定向到目标会话而不是广播到整个订阅池，响应帧必须来自发起该请求的
  会话（此前任意会话都能应答/接收别人的 sampling 结果）。

- **GraphQL 资源预算**（防 DoS）：解析的输入字节 / token / 递归深度、fragment 展开总节点数与
  resolver 调用总量均有有限默认值且可配；超限在 resolver 产生副作用之前返回明确的 GraphQL 错误，
  而不是先展开再检查。畸形括号不再能绕过词法深度计数。
  展开节点在**展开过程中**逐个计费（fragment spread / inline fragment / 子选择各按层级计），
  resolver 与 batch loader 在**调用前**计费，因此预算耗尽的那次调用不会产生副作用。
  默认上限（展开节点 10000、resolver 调用 10000）对正常查询无感，只拦异常输入。

- **外部数据库脚本严格模式**：`NOVA_DB_STRICT=1` 下，任何外部依赖不可用或子套件 `SKIP` 都以失败退出
  （此前缺 docker/镜像/驱动只打印 `SKIP` 并 `exit 0` —— 覆盖缺失也能绿灯）。CI 的 `external-db`
  job 已开启该模式；本地默认仍保持可选跳过。

- **安全自查（不替代审计）**：README「未验证」段补了逐项结论 —— JWT 不读 token 自带 `alg`（`alg: none`
  与算法混淆不成立）、签名比对常量时间、缺 `exp` 直接拒绝（无永不过期令牌）、`nbf` 默认校验，未做的是
  `aud` / `iss`；CSRF 常量时间比对默认开；密码哈希比对走 `constant_time_compare`。

### Changed

- **MySQL 连接池判定为有意边界（文档决策，无行为变化）**：`ConnectionPool` 只实现 sqlite 与
  postgresql 两个方言 —— 过去 README 只说「MySQL 没有池」，现在说**为什么**与**何时补**：
  没有 PG 池那一套全套验证（8 条故障注入 + soak + CI 独立 job）的方言分支，只会造出又一个
  「写着支持但没人验证过」的半截状态；MySQL 走可选纯 Python 驱动，池化收益上限在解释器；
  且 `mysql://` 池化随时可作纯加法补上、不被 MAJOR 卡，没有窗口成本。判定落
  [docs/orm.md](docs/orm.md)，README「未验证」段同步。

- **LLM 厂商联调测试支持私有部署端点**（`tests/test_llm_extra_live.mojo`）：每厂新增两个可选
  环境变量覆盖 —— `<前缀>_BASE_URL`（企业 MaaS 网关讲同款 OpenAI 兼容协议时换端点）、
  `<前缀>_MODEL`（市场工作空间卖的模型 ID 与公有 API 不同）。走自定义端点时输出注明
  `[custom base_url: …]`，明确此时验证的是协议路径而非工厂默认 URL。端点回答
  `AccessDenied.Unpurchased`（key 被接受、模型未开通）按显式 skip 处理并说明开通即可重跑 ——
  那是账号问题不是 provider 的 bug；其余错误（含 401，那意味着 key 根本没上 wire）照常红。
  实测：阿里云 MaaS 工作空间 key 有效、`/models` 返回 183 个模型、协议完全兼容，但**未开通
  任何模型**（18 个候选全 Unpurchased），控制台开通任一模型后 nova 侧零改动即可联调。

- **零警告门禁从「零弃用」扩成「零告警」**：`scripts/zero_warning_gate.sh` 过去只 `grep deprecat`，
  而 CONTRIBUTING 写的一直是「lint 0」—— 两者之间躺了 48 条告警（no-op 的 `return f()^`、包住没有
  `raises` 的调用的 `except`、try/except 双分支都覆盖的初始化、以及三处文档与签名失配）。存货已于
  同日清零，门禁现在把**任何** `warning:` 都算失败。**没有**给 docstring 散文规则开「只通报」的口子：
  门禁的用处在于规则只有一条（编译器说了 warning 就修），分成两类后下一个人要判断「这算散文还是算
  契约」，判错的代价是又一批告警静默入库。代价是两条硬规则，已写进 CONTRIBUTING：中文摘要以 ASCII
  句号收尾（编译器不认 `。`）、标识符开头的摘要要包反引号（编译器看的是第一个**字母**）。
  变异验证：只触发散文规则的文件 ⇒ FAIL；no-op `transfer` 的文件 ⇒ FAIL；删掉后 139 个并行全绿。

- **零警告门禁里最贵的「编译全部测试」改成并行**（621 s → 175 s，CI 同机实测）：139 个测试文件
  此前逐个 `pixi run mojo build`，448 s 全花在等编译器，8 核只用满 1 核。现在整段包在**一次**
  `pixi run bash -c` 里并发拉起 `mojo build` —— 并发的是 mojo 不是 pixi（多个 `pixi run` 同时激活同一个
  env 会抢锁），测试段 448 s → 114 s。整道门禁本地空闲 203 s、有作业抢核 284 s，CI 里实测 175 s。
  两处防假绿的细节：每个文件写**自己的**日志、最后 `cat` 汇总再扫
  `deprecat`（并行写同一个文件会让行穿插甚至截断，而弃用警告就在那堆输出里，丢一行就是假绿）；编译产物
  `-o` 指向本次运行的临时目录，不再共用一个 `/tmp/nova_gate_test_bin`（并行时多个进程会抢着写同一路径）。
  默认 `GATE_JOBS=$(nproc)`、封顶 8，`GATE_JOBS=1` 可复现串行行为。变异验证：一个能编译通过、但用了
  `init_pointee_copy` 与位置索引 `p[0]` 的测试文件 ⇒ 两条弃用警告都被列出来并退出 1；一个语法错误的文件
  ⇒ `[FAIL] compile tests/…`；删掉后 139 个文件并行全绿。

- **`docs/rate-limiting.md` 与实现对齐**：文档此前把默认 `message` 写成
  `{"error":"Too Many Requests"}`、把 `Content-Type` 写成 `application/json; charset=utf-8`，
  两处都与代码不符 —— 默认 body 是一张 429 的 problem 文档（`application/problem+json`），
  只有**自定义** `message` 才按普通 JSON 发。顺带补上两处漏写的现实：抢令牌连输 4 次
  （`CAS_RETRIES`）即使桶里还有令牌也会 429（并发尖峰下的假阳性，全局模式最坏）；
  worker 是 `subprocess` 拉起的独立进程、各自 install，不是 `fork` 后的地址继承。
  默认与自定义两种响应现在由 `tests/test_middlewares.mojo` 的两个新用例钉住
  （变异 `is_problem` 恒假 → 1 failed）。

- **热路径 `Python.evaluate` 收紧**（`pixi run gate-hotpath` 由红转绿，src/nova 合计 244 → 230 处）。
  前几轮改动让 `devtools/types.mojo`（12>10）、`observability/otlp.mojo`（9>7）、
  `observability/trace/store.mojo`（1>0）超了棘轮上限。本轮用**真减**而不是重定基线：
  - `devtools/types.mojo` 12→7：5 处剪枝用的 `lambda lst: lst.pop(0) if len(lst)>0 else None`
    改为直接调 `lst.pop(Python.int(0))` —— `pop` 本来就是列表方法，而剪枝落在每个被记录的请求上。
  - `otlp.mojo` 9→0：`build_payload` / `post` / `export_background` / `mark_shipped_upto` /
    `len(l)` / `r[0]` / `r[1]` 全部改为对象上的直接调用（`len` 复用既有 `_py_len`），最后那处
    `_get_ns()` 的 `exec` 引导也去掉了 —— `types.ModuleType` 建模块、`builtins.exec` 填它、
    `sys.modules` 是普通 dict，全是直接调用。
  - `trace/store.mojo` 1→0：`isinstance` 是 builtin，`builtins.isinstance(x, builtins.list)`
    是一次属性查找 + 一次调用，不必每次读 store 都编译一个 lambda。
  三个文件的上限同步下调到实测值（10→7、7→0、0→0），把这次下降锁进棘轮；故意插入一处 evaluate
  验证门禁仍会红（`otlp.mojo: 1 处 > 上限 0`）。
- **连接池借还路径去掉 evaluate**（`orm/pool_session.mojo` 5→0，合计 229 → 224）：`commit()` /
  `rollback()` / `__init__()` / `close()` 里 4 处 `Python.evaluate("None")` 就是取 Python 的
  `None` —— `PythonObject(None)` 直接就有（`engine.mojo` 已在用），而借还连接每个事务都走。
- **agent HTTP 面去掉 evaluate**（合计 224 → 207）：
  - `_is_none` 三份实现（`http_state.mojo` / `tool.mojo` / `multi.mojo`）此前都是
    `Python.evaluate("lambda o: int(o is None)")` —— 而 `src/` 里 **79 个调用点**都走它，
    agent 每个请求都要问一次。改成 `builtins.id` 比身份（`None` 是单例）：改 3 处定义，
    79 个调用点全部受益。
  - `http_pipeline.mojo` 14→0：启动 / 轮询 / 列 run 三条请求路径上的 `d.get` /
    `d.__setitem__` / `k in d` / `exec` / 六元组 / `Thread(...)` 全改成直接调用；
    两处重复的 `json.dumps` 字典推导抽成 `_run_record_json`（字段投影写成循环）；
    「最新优先取 20 条」的 `sorted` + `key=lambda` 用 `operator.itemgetter` + 循环截断替代，
    不编译 lambda 也不用切片。
  变异验证：反转 `_is_none` 的相等判断 → 16 个 FAIL；把 `sorted` 的 `reverse` 取反 →
  `test_agent_pipeline_http` 红；把 json 投影的一个字段名改错 → 6 个 FAIL。
  顺带发现并已修：`tests/test_agent_session.mojo` 与 `tests/test_agent_toolkit.mojo` **从未登记进
  `tests/run_tests.sh`**（全量 117 段里没有它们）。见下面「测试基建」一节。
- **上一笔的补充说明**：`pool_session.mojo` 的第 5 处在 `_py_save` 的 `lastrowid` 判空里，
  改用 `builtins.id` 比身份；**该 helper 经查是死代码**
  （`src/` 与 `tests/` 均无调用方，`test_orm` 里也没有 INSERT），所以那一处只是顺手清掉、本身没有
  性能收益。  上限同样锁到 0，插一处 `Python.evaluate("None")` 验证门禁会红。
- **`postgres.mojo` 热路径去掉 3 处 `Python.evaluate`，棘轮锁到 0**（合计 207 → 204）。
  三处都在判空与 `hasattr` 上：`last_row_id` 的 `lastrowid` 判空与 `_fetch_last_id` 的
  `fetchone()` 判空改用 `Py_IsNone` C API（各包自建 `_is_py_none` 是既有惯例，无共享位置）；
  `hasattr_cursor` 从「每次编译 lambda」改成对 `builtins` 的一次调用 —— `hasattr` 本就是内置函数。
  新增 `tests/test_postgres.mojo`（第 126 段）：`PostgresDriver` 的连接路径需要活的 PostgreSQL
  服务，此前**零测试**；`hasattr_cursor` 是唯一无需服务即可触达的改动面，变异（恒返回真）验证会红。
- **棘轮基线此前对 6 个文件记的是过期偏高值**（`cache/types` `engine` `migration` `mysql`
  `relationships` `sqlite_ffi`，合计 11 处虚高）—— 那些位置即便把 evaluate 加回去也不会红，
  等于没有棘轮。本次一并收紧，并逐行核对确认无任何上升；顺带删掉 `postgres_ffi.mojo`
  的僵尸条目（该文件早已不存在且从未入库）。

### Performance

- **`NovaRequest.header()` 不再为「查不到的头」付 Unicode 小写化的钱**（`nova.core.request`）：
  `header()` 先按原样查 `Dict`，查不到再把 key 转小写查一次。关键在于**缺失的头也会付这笔钱**——
  CORS 中间件每请求要读 `Access-Control-Request-Method` / `Access-Control-Request-Headers`，
  这两个头只出现在预检请求里，普通请求必然 miss，于是每个正常 GET 都为两个 27/28 字符的头名
  各折一次大小写（插桩确认：单个 `GET /ping` 触发回退 2 次）。
  `String.lower()` 是 Unicode 感知实现，实测约 110 ns/字符（29 字符 2,897 ns）；而 HTTP 字段名按
  RFC 9110 §5.1 是 ASCII token，故新增 `_ascii_lower()` 只折叠 `A-Z`，同长度 377 ns（快 7.7 倍），
  `A-Z` 之外字节原样透传 —— 对头名做 Unicode 折叠本来就是错的，这里顺手把错误也去掉。
  端到端（`wrk -t8 -c400 -d8s`，本机 loopback，Mojo 1.0.0，多版本交错各跑 3~4 次取中位）用三档
  对照把收益拆开：`String.lower()` 43.9k → `_ascii_lower()` 63.3k → 完全去掉回退 68.6k req/s，
  即「折一次的代价」与「折的算法本身」各占一部分；CORS + RequestID 两个中间件 39.5k → 60.2k
  req/s；不挂中间件时不触发回退，数字不变（对照组）。
  正确性：`pixi run test` 全绿；变异验证（让 `_ascii_lower` 不折叠）后
  `header("Accept-Encoding")` 从返回 `gzip` 变成空串，确认改的正是生效路径。
  新增 `tests/test_request.mojo` 钉住这条回退 —— 此前**全量套件抓不住**它：压缩用例只断言
  「不该压缩时原样返回」（查找失败同样满足），静态资源用例查的是 `Response.header()`
  （`HeaderMap`，另一套实现）。变异后该用例精确红在「uppercase query folds down」。

### Fixed

- **`ChatRequest.model` 默认值是 `"gpt-4o"` 而不是空串**（`nova.llm.types`）：每个 provider 的契约都是
  「请求的 model 留空 ⇒ 用 provider 的 `default_model`」，但 `ChatRequest` 自己先填了 `"gpt-4o"` ——
  于是 `deepseek_provider().chat(ChatRequest(messages=...))` 把 `gpt-4o` 发给 DeepSeek，400
  （"supported model names are deepseek-flash, deepseek-v4-pro, but you passed gpt-4o"），
  四个厂商工厂文档承诺的默认模型**从未真正触发过**，除非显式写 `model=""`（`extra.mojo` 的 quick start
  恰好是这么写的，所以文档自洽、用户踩坑）。由新的真机联调测试 `tests/test_llm_extra_live.mojo` 首跑
  揪出。默认改空串后：OpenAI 路径 wire 一字不变（空 ⇒ `OpenAIProvider.default_model="gpt-4o"`），
  Anthropic 路径从「把 gpt-4o 发给 Anthropic（同样会 400）」变为发 `claude-sonnet-4`，厂商工厂拿到
  自己的默认。钉子：`test_llm_provider.mojo` 的 `test_chat_request_defaults` 改钉空串默认并注明缘由。

- **数据库 soak 的 4 个 worker 在 CI 里从未真的连上过**（`scripts/db_soak.sh`、`tests/test_db_soak.mojo`）：
  每个 worker 都用 `"$MOJO" run` 单跑（JIT），既是四份编译开销，也和本套件其它测试走的代码路径不同；
  2026-11-03 的 CI 里 4 个 worker 全部走到 `SKIP: psycopg2 missing or PostgreSQL unreachable`，
  sampler 于是读到 `peak connections: 0`，而下界断言只报「below 12」—— 看起来像基础设施问题。
  现在**编译一次、跑四个进程**；判定也拆成两条（`psycopg2 is not importable inside the mojo runtime`
  / `PostgreSQL not reachable at <url>`），不再把两种修法完全不同的原因塞进一句话 —— 拆完一条就定位到了：
  **Mojo 的内嵌解释器按 `PATH` 找 python**，直跑二进制时找不到 env 的 python，就挂到系统 `python3.10`
  上（`sys.path` 里当然没有 psycopg2）；`pixi run` 会把 env 的 `bin` 放到 PATH 首位，所以经 pixi 的
  其余数据库脚本从未踩到。脚本现在自己把 `.pixi/envs/default/bin` 与 `lib` 放进 `PATH` / `LD_LIBRARY_PATH`。
  本机在 `env -i` 的干净环境（复现 CI 的无激活 shell）下实测 4 worker × 4 backends、`peak connections: 16`。

- **`gates-full` 进 CI 第一次真跑就超时（红的是超时，不是警告）**：零警告在本机 621 s，在 CI 却
  1800 s 用尽 —— `actions/checkout` 默认 `clean: true`（`git clean -ffdx`）每次运行都删掉整个
  `.pixi`，连同其中的 Mojo 编译缓存 `share/max/cache`，于是 148 个测试文件全量冷编译。现在 9 处
  checkout 全部 `clean: false`（runner 与开发机同机，工作区复用；已跟踪文件仍由 `git checkout --force`
  更新），并给编译型门禁单独的 `ZERO_WARNING_TIMEOUT`（默认 3600 s，静态门禁仍用 `GATE_TIMEOUT`）。
  逐道结果表里超时与断言失败分开标记。

- **教程示例在 ORM「原生行」改造后全线编译不过**（CI `tutorial-smoke` 因此红着）：`find_all` 早已返回
  `List[Row]`，而五份 todos 快照仍把行当 Python 元组传给 `Python.evaluate` 的 lambda，`find_by_id` 的
  「查不到」也还在用 Python 的 `None` 判断。现在按原生 API 重写：`row.get(name).as_int()/.as_text()/.as_bool()`
  显式取值，空行用 `len(row) == 0` 判，输出交给 `json_response` / `json_response_list`（转义归框架）。
  顺带把每个请求里的 2 次 `Python.evaluate` 清零 —— 教程示例也是要示范正确做法的。`docs/tutorial.md`
  的三处内联代码块与两段解释同步重写（`"id": 1` 的宽松断言随序列化改为 `"id":1`）。
- **书签教程同一病因，一并迁移**（`docs/examples/bookmarks-tutorial/` 10 份快照）：`find_by_id` / `q.first()`
  返回 `Row`，而快照仍在比 Python 的 `None`（`is_some`）、取 `String(row[1])`、把行列表塞进
  `Python.evaluate` 的 lambda 过滤。现在「找到没」一律 `len(row) == 0`，取值走
  `row.get(name).as_int()/.as_text()`，按用户/按 id 的筛选从「全表读进内存再 Python 过滤」改成
  `Query.filter_eq`（真的走 `WHERE` 与 `users(username)` 唯一索引 —— 第七章本来就是这么讲的，
  只是代码没跟上），`driver.execute` 的空参数从 `Python.list()` 改成 `List[DbValue]()`。
  `docs/tutorial-bookmarks.md` 的代码块与说明同步（`is_some` 一节改写为「空行」判据）。

- **外部数据库作业永久红：驱动不在环境里，`python -m pip` 也不存在**（`pixi.toml`）：CI 日志是
  `No module named pip` → `FAIL: cannot install psycopg2-binary (no PyPI access?) (NOVA_DB_STRICT=1)`，
  即 10-14 新加的严格模式把一个「装不上依赖」变成了硬失败，而默认环境里既没有 psycopg2 也没有
  `mysql-connector-python`。现在两者都是 conda 依赖（psycopg2 2.9.13 / mysql-connector-python 9.7.0），
  脚本里的 pip 回退保留但不再被依赖。本机 `NOVA_DB_STRICT=1 bash scripts/db_smoke.sh` 实跑通过
  （PG + MySQL 容器、同步驱动与异步 ORM 全绿）。

- **`gate-no-bare-assert` 不再误报三引号字符串里的 Python `assert`**（`scripts/check_no_bare_assert.py`）：
  扫描器是逐行正则，分不清「Mojo 的裸 assert」和「嵌在 Mojo 源码里的 Python 程序」。`tests/test_async_orm_sqlite.mojo`
  用 `PythonObject("""...""")` 把一段 Python 交给 `exec`（伪造慢 `sqlite3.connect` 来验证池的建连串行化），
  其中两行 `assert` 是**真的会抛的 Python 断言**，不是 Mojo 1.0.0 编译成空操作的那种 —— 门禁却因此长期红着。
  现在整段跳过三引号字符串；变异验证（在真实 Mojo 代码里插一行裸 `assert`）仍精确报红，说明放宽的是误报而非漏报。
  ⚠️ 顺带暴露的是流程问题，不是代码问题：这道门禁 2026-10-12 就挂进了 `ci.yml`，而误报是 10-19 引入的 ——
  也就是说 build job **红了近两周没人发现**。同一个盲区里还有 `docs-snippet-smoke`：它压根不在 CI 里，
  长期红着（见上一条）。后者已补进 `ci.yml` 的 build job。

- **`docs/cache.md` 里那块示例此前编译不过**（`nova.tasks.redis_client`）：nova 自己声明了 `poll(2)`，
  而 `std.ffi` 已经用另一种拼写声明了同一个 C 符号（`pointer, uindex, si32`）—— Mojo 不允许一个符号
  带着两套签名被 lower，于是任何同时拉起两者的程序都编译失败，而 `CacheMiddleware` + `app.run()` 正好
  是 `# nova-smoke` 里那一块，`docs-snippet-smoke` 因此长期红着（8 块里 1 块）。现在改用 `select(2)`，
  不再绑定 `poll`。
  选 `select` 而不是「把签名对齐 stdlib」：flare 也绑了 `poll` 的老式 `int` 拼写，对齐 stdlib 会让
  `nova.ws` + Redis 的图（`tests/test_wsroombus_e2e.mojo`）反过来编译失败 —— 两个方向各修好一个就
  拆掉另一个，只有第三个符号能同时满足。
  存活检查随之从 `POLLHUP` 位换成零长度 `send`（写端关闭后返回 `EPIPE`）：`_invalidate()` 之后所有
  别名依旧立刻报 `connection unavailable`，`tests/test_redis_reply_parsing.mojo` 里那条「新包装器不得
  读到陈旧字节」正是钉这个的。全量 142 passed / 0 failed，三道门禁（zero-warning、precompile、
  docs-snippet-smoke）全绿。

- **`req.header("content-type")` 不再返回空串**（`nova.core.request`）：`docs/requests.md` 承诺
  「大小写不敏感的查找」，但实现只在**包头存成小写**时才折 —— 内核把常用头按规范大小写存
  （`Content-Type` / `Accept-Encoding`），于是文档里那个示例恰好是最不成立的方向。
  现在补上第三步：前两步（原样查、把查询词折成小写再查）都落空时，把**存储键**折成小写逐条比对
  （`_ascii_lower_eq`，零分配，避免为每个存储键建一个 String）。仅在 miss 时执行，命中路径零开销；
  CORS 每请求读的两个预检头实测与上一版无可分辨差异（交错三轮中位 64.1k vs 64.3k req/s）。
  `tests/test_request.mojo` 覆盖三个方向与「前缀不误匹配」，变异（让第三步恒不匹配）后精确红在
  「lowercase query」。

- **`PooledSession.create_all` / `drop_table` 补上回归与文档**（`tests/test_pool.mojo`）。
  这两个方法此前**零调用方、零测试、零文档** —— 实现是对的，只是没有任何东西看着它。
  它们与 `Engine` 的同名方法对齐，属于公开 API，所以不是删掉，而是补测。

  过程里先写出一个**假绿**的版本：`drop_table` 测试跑在 `sqlite:///:memory:` 上，
  把方法变异成空实现（`return`）后测试**照样通过**。原因是 SQLite 的 `:memory:` 池里
  **每个连接都是各自独立的内存库**：空实现借走连接后不还，下一次 `count` 落到另一个
  全新的空库上，于是「表没了」因为错误的原因成立。改成文件型库后（所有连接看同一份数据），
  两个变异各自变红：`create_all` → `no such table: pool_users`；
  `drop_table` → `FAIL: counting a dropped table raises`。
  顺带补了一个 `Post` 模型 —— 只有一个模型时 `create_all[*Ts]` 退化成 `create_table`，
  comptime 遍历模型列表那段根本走不到。

- **收官：余下 51 处 → 4 处（24 个文件，全量 141 passed 双跑一致）**
  先跑了一次全量测试确认前两轮大改无隐性回归（**141 passed / 0 failed / 0 skipped**，
  与改动前一致），再按大小扫完余下 51 处 —— 此时已全部碎成 1–4 处的小块。
  | 文件 | 变化 | 文件 | 变化 |
  |---|---|---|---|
  | `worker.mojo` | 4→0 | `orm/query.mojo` | 1→0 |
  | `observability/registry.mojo` | 3→0 | `orm/mysql.mojo` | 1→0 |
  | `llm/max_engine.mojo` | 3→0 | `observability/trace/export.mojo` | 1→0 |
  | `agent/state_cell.mojo` | 3→0 | `observability/sampler.mojo` | 2→0 |
  | `orm/async_engine.mojo` | 2→0 | `graphql/http.mojo` | 1→0 |
  | `agent/http_state.mojo` | 2→0 | `a2a/client.mojo` | 1→0 |
  | `agent/metrics.mojo` | 2→0 | `agent/agent.mojo` | 1→0 |
  | `agent/engine_tools.mojo` | 2→0 | `agent/vendor.mojo` | 1→0 |
  | `agent/parallel.mojo` | 2→0 | `cache/types.mojo` | 1→0 |
  | `llm/extra.mojo` | 2→0 | `cli/runner.mojo` | 1→0 |
  | `llm/provider/sse.mojo` | 2→0 | `cli/scaffold.mojo` | 2→0 |
  | `app.mojo` | 2→0 | `mcp/registration.mojo` | 1→0 |
  | `tasks/broker.mojo` | 1→0 | `security/hash.mojo` | 1→0 |
  | `llm/provider/openai.mojo` | 1→0 | `llm/provider/anthropic.mojo` | 1→0 |
  ⭐ **本轮最有价值的一条：闭包工厂的通用解法 —— 编译一次「两参函数」，再用
  `functools.partial` 绑第一个参数**。`agent/http.mojo` 的 `on_delta` 是
  `lambda f: (lambda d: ...)`，**每请求编译一次**（~19 µs 纯解析）。改为进程级缓存一个
  `(frames, d) -> ...` 的两参 helper（挂在 `sys` 上，照 i18n 的先例），然后
  `partial(helper, frames)` —— 语义完全等价（`partial(h, f)(d)` == `h(f, d)`），
  请求路径上零编译。**这是 multi.mojo 那 2 处闭包工厂也能用的解法**（它们没做是因为
  冷路径 + 需要额外造缓存点，收益不抵复杂度）。
  ⭐ **两个"每帧"热块**：`llm/provider/sse.mojo` 的 `_tool_acc_merge` / `_tool_acc_serialize`
  是每个 SSE 帧都跑的。前者的列表推导式**返回值被丢弃**（纯副作用改 `acc`），
  所以直接改写成 Mojo 循环；注意 `f.get(k) and <set>` 的语义是**只在真值时覆盖**，
  用 `builtins.bool()` 判定。后者按 `sorted(acc)` 重建列表再 `json.dumps`。
  ⭐ `builtins.round(x, 3)` 可以替代 `round((a-b)/1e6, 3)`（直接调用，不编译源码），
  这让 `trace/export.mojo` 那个复杂的 `fmt` lambda 也能拆掉 —— 注意
  **`dict(mapping, **kwargs)` 的键序是 mapping 在前、kwargs 在后**，新写法必须复现这个顺序。
  ⚠️ 两个 Mojo 语法坑：① **`fn` 是已移除的关键字，不能当变量名**（原本想叫 `fn` 表示
  function 字段，编译报 "'fn' has been removed"）；② `printf` 里含 `%NAME%` 会被当格式符。
  实测（两个热路径）：`v is None` 8,224 → 378 ns（22×）；`monotonic_ms` 8,168 → 814 ns（10×）。
  正确性：`tool_calls` 的 arguments 正确拼接成 `{"a":1}`、ndjson 键序与 durationMs 一致、
  helper 两次取到同一对象、wall_clock 与 Python 口径一致。
  **剩 4 处**：`multi.mojo` 2 处闭包工厂（冷路径，已论证）+ `i18n/middleware.mojo` 与
  `agent/http.mojo` 各 1 处已缓存到 `sys` 的（编译一次，不在任何热路径）。

- **修复：`CacheConfig.etag_algorithm` 配置被完全忽略（文档化了却不生效）**
  上一轮全局死字段扫描发现：该字段有 docstring 文档化 `"sha256"`/`"md5"`/`"body_hash"`
  三个取值，但 `_gen_etag` 硬编码 SHA-256，**字段从头到尾没人读**。
  - `_gen_etag(body, algorithm="sha256")` 现在真正按配置分派，调用点传入
    `config.etag_algorithm`（`config` 本来就在作用域内）。
  - **`"md5"` 需要实现**：仓库里只有 sha256/sha512，没有 md5。新增
    `src/nova/security/md5.mojo`（纯 Mojo，RFC 1321），用规范 K 常量表，
    **14/14 与 `hashlib.md5` 逐字节一致**（含 55/56/63/64/119/120 字节填充边界）。
    ⚠️ MD5 作为哈希已被破解，文件头与 docstring 都写明：它**只**用于 ETag
    这种"缓存校验器"（只需 body 变了它就变，不是安全原语），不得用于口令/签名。
  - **`"body_hash"` 原本没有任何定义**，现明确为 **FNV-1a 64**（16 个 hex 字符），
    非密码学但比 SHA-256 快得多，适用于可信缓存路径上的大 body；已用 Python
    实现交叉校验一致（`779a65e7023cd2e7`）。
  - **未知取值抛错，不静默降级** —— 缓存若悄悄换了校验器会永久发陈旧内容。
  🐛 过程中踩到一个 Mojo 坑：**64 位要出 16 个 hex 字符，位移必须是 `4*(15-i)`**；
  我一开始写成 `8*(15-i)`，前 8 次位移 ≥ 64 对 `UInt64` 是无效操作（不移位），
  结果是 debug_assert 越界而不是编译错误。
  回归：测试 #37（Response Cache）/ #88（ETags）全通过。

- **批量 5 文件 24→2：A2A 注册 33,155 ns → 470 ns（70×）**（合计 75 → 51）
  `mcp/resources.mojo` 5→0、`orm/migration_scripts.mojo` 5→0、`orm/pool.mojo` 5→0、
  `agent/tool.mojo` 5→0、`agent/multi.mojo` 6→2。
  （注：`orm/sqlite.mojo` 基线本来就是 0，上一轮清单里的"5"是我记错。）
  ⭐ **两个"造占位 callable"的零 evaluate 写法**（这类没有原生内建可替换）：
  - `lambda p, t: ''` → `functools.partial(builtins.str.format, "")`。
    **`"".format(p, t)` 恒为 `''`** —— `str.format` 会忽略多余的位置参数。
  - `lambda args: [{'type':'text','text':''}]` → `functools.partial(builtins.next, builtins.iter([ph]))`。
    `next(iter([ph]), args)` 返回 `ph`，**多余实参恰好落在 `next` 的 default 位**被吞掉。
  ⭐ **闭包工厂的正确替身是 `functools.partial` 绑关键字**：
  `lambda path: sqlite3.connect(path, timeout=5.0, isolation_level=None)`
  → `partial(sqlite3.connect, timeout=5.0, isolation_level=None)`，仍是单参 callable
  （pool 的 helpers 源码里是按 `factory(path)` 调的，直接存 `sqlite3.connect` 会丢 kwargs）。
  其余：`exec(src, ns)` 后**保留 ns 本身**即可（`(exec(src,g), g)[1]` 的语义）；
  `d.__setitem__` / `__getitem__` / `__contains__` / `__len__` / `sorted` / `str.join` /
  `os.path.isdir` / `setattr` 全直接调用；两个列表推导式（`_text_to_stmts`、
  `_close_sqlite` 的 drainer）改写成 Mojo 循环。
  ⚠️ **`multi.mojo` 剩 2 处不动**：`split_task_planner` / `text_concat_aggregator` 是
  **闭包工厂**（`lambda d: (lambda t: ...)`），注释已写明 `functools.partial` 会把捕获值
  绑到第一个位置参数上而搞坏签名；Python 标准库**没有 compose**，无法零源码表达。
  且它们是构造时调用一次（docstring 示例 `planner=split_task_planner("\\\\n")`），冷路径。
  实测：`register_as_a2a_skill` 33,155 → 470 ns；`_stmts_to_text`+`_text_to_stmts`
  42,294 → 6,068 ns。输出逐一比对一致。
  回归：测试 #15（连接池）/ #22（MCP）/ #43（A2A）/ #52（Multi-Agent）/ #75 全通过。

- **`observability/health.mojo` 7→0，另附全局死字段扫描的**阴性结果**（合计 82 → 75）
  7 处全机械：`d.__setitem__(k,v)` ×2、`len(d)` → `__len__`、`int(k in d)` → `__contains__`、
  `hasattr`/`setattr`。唯一需要想的是 `health_register_from_bool` 的 `lambda: True/False` ——
  **造一个常量 callable 的零 evaluate 写法**：`functools.partial(builtins.bool, flag)()`
  返回该 flag（`bool(True)` = True），且 `functools` 在本仓库已有 3 处先例。
  剩余 3 处 `Python.evaluate` 全在 **docstring 的用法示例里**（L18-19、L245），不是真调用。
  ⚠️ 顺带发现：这些示例正好在教用户写 `Python.evaluate("lambda: True")` —— 即本次治理的反模式。
  
  **全局死字段扫描（阴性结果，值得记录）**：把 sqlite_ffi 那轮的方法推广到全部 47 个仍有
  `evaluate` 的文件后，**只找到 1 个真死字段**，而且不能删：
  `CacheConfig.etag_algorithm`（docstring 文档化了 `"sha256"`/`"md5"`/`"body_hash"` 三个取值，
  但 `generate_etag` 根本不读它）。这是**"文档化了却没实现"的产品问题**，不是死代码 ——
  删掉会破坏公开 API。
  ⚠️ **扫描法必须加两道过滤，否则全是噪声**：
  1. 只取 `struct` 块内、第一个 `def` 之前的 `var x:` —— 否则会把模块级函数里的
     局部变量（`var v:` / `var attr:` / `var slot:`）当成字段；
  2. 计数要跨 `src` + `tests` 全仓库 —— `agent.mojo`/`configs.mojo`/`vendor.mojo` 是**配置
     struct**，字段都在别的文件里读（`model` 全仓库 58 次、`timeout_ms` 36 次）。
  ⇒ 结论："死字段"是 `_PyHelpers` 那种**文件内私有的 helper struct** 特有的病，不普遍。
  回归：`test_observability`（含 `test_health_register_from_bool`）全项通过。

- **`orm/sqlite_ffi.mojo` 14→0：每次 connect 省 234 µs（272,024 ns → 38,074 ns，7×）**（合计 96 → 82）
  ⭐ 这一轮砍掉的 14 处里，**9 处是死代码**，只有 5 处是真替换 —— 而且死代码的形态升级了：
  不再是"造了不用的 lambda"，而是 **"重构后残留的 struct 字段"**。
  `_PyHelpers` 有 14 个字段，逐个 `grep -n "\.<field>\b"` 后只有 4 个有真实使用点：
  `cursor_cls`(L580)、`to_byte_list`(L194)、`len_fn`(L195)、`set_attr`(L581/584)。
  其余 10 个 —— `pack_fn` / `cast_fn` / `none_addr` / `is_int` / `is_float` / `is_str` /
  `is_bytes` / `to_tuple` / `none` / `classify` —— **只有 `__init__` 里的赋值行，零调用**。
  连带两个整个函数也是死的：
  - `_make_pack_fn()`：`executemany` 的 docstring 自己写着
    "The packer this used to call ... are gone with it" —— 重构后的遗留物；
  - `_classify()`：唯一用了 `h.classify` 的地方，而它自己没人调。
  ⚠️ **新扫描法**：`grep -c "\.$field\b" <file>` 结果为 **1** = 只有赋值行 = 死字段。
  活下来的 4 个字段改为直接引用 `builtins`（`b.list` / `b.len` / `b.setattr`），
  不再编译任何源码 —— connect 时**唯一还在编译**的是 `_make_cursor_class` 的
  `exec`（它要定义一个 Python 类，没有非源码的等价物），但 `exec` 本身改成了 `builtins.exec`。
  实测：每次 connect 建 helpers 272,024 → 38,074 ns（省 234 µs）。
  回归：测试 #63（SQLite FFI Driver）/ #2 / #123 / #80 全通过；
  `cursor.rowcount=42`、`lastrowid=0`、`to_byte_list` 长度 3 校验一致。

- **`orm/migration.mojo` 14→0：slug+pad 50,756 ns → 1,645 ns（31×）**（合计 110 → 96）
  与 scheduler 那轮同形：**14 处全是机械替换**，但这一轮多了一类新目标 —— **可以彻底搬回 Mojo 的
  纯字符串逻辑**，而不是换成别的内建调用：
  - `f'{n:03d}'` → 纯 Mojo 补零（不再碰 Python）；
  - `v[5:] if v.startswith('auto_') else v` + `''.join(c if c.isalnum() else '_' ...)`
    → 纯 Mojo 切片 + `builtins.lower()` 后逐字符 `[a-z0-9]` 判定。
  ⚠️ **Mojo 字符串没有 `len(s)` / `s[i]` / `s[a:b]`**（编译器明确报错，因为 UTF-8 长度有歧义），
  必须用 `s.byte_length()` / `s[byte=i]` / `String(s[byte=5:])`（切片返回 StringSlice，要包 `String()`）。
  其余 12 处：`int(v in lst)` / `int(k in d)` → `.__contains__()`（仓库既有惯用法，4 处已在用）；
  `list(reversed(lst))` → `builtins.list(builtins.reversed(lst))`；`list(d.keys())`；
  `','.join(lst)` / `(chr(59)+chr(10)).join(lst)` → `PythonObject(",").join(lst)`；
  `str(s).upper()` → `PythonObject(s).upper()`。
  🐛 顺带修掉一个潜在 `AttributeError`：L526 原写 `has_type.copy().upper()`，
  而 `has_type` 是 `dict.get(k, "")` 的结果 —— **Python 的 `str` 没有 `.copy()`**，
  只要走到"列不在 pragma 里"的分支就会抛。改为 `has_type.upper()`（Python str 有 `upper`）。
  实测：`seed` 前缀 34,673 → 4,195 ns；`_sql_default_for_type`+`k in d` 24,295 → 453 ns（53×）；
  `_migration_slug`+`_pad_number` 50,756 → 1,645 ns（31×）。全部输出逐一比对一致
  （`slug: user_tbl_2 == user_tbl_2`、`pad: 007/012/1234`、`k in d: 1/1 0/0`）。
  回归：测试 #3 / #40 / #75（ORM 迁移、Migration V2、migration scripts）全通过。

- **`tasks/scheduler.mojo` 12→0：注册一个任务 67,535 ns → 954 ns（70×）**（合计 122 → 110）
  本轮最大的一块，且**全 12 处都是机械替换**（无一需要换 API）。找到的第三处死代码：
  **`_py_get`(L49) 在整个文件里只有定义、零调用**（同名函数存在于 graphql/types.mojo
  和 tests 里，是不同文件 —— 所以 `grep` 必须带上文件范围才不会误判）。
  另 11 处：`_py_setitem` 的 `d.__setitem__(k,v)`、`exec(c,n)` → `builtins.exec`、
  `d[k]` → `__getitem__`、`f(e,n)` → 直接调用、`d.pop(k,None)` → 直接方法、
  `threading.Thread(target=, args=, daemon=)`（args 用 `builtins.tuple(list)` 构造）、
  `int(o is None)` → `builtins.id` 身份比较、`t.join(2.0)`、`int(e.is_set())`、`len(d)`
  → 全部直接调用。
  ⭐ 这个文件的路径是**注册期 + 生命周期**（`add_every`/`add_cron`/`start`/`stop`），
  不是每请求；但 12 处全是无风险一行替换，且其中 `_py_setitem` 每次注册被调 5 次。
  实测：`add_every` 67,535 → 954 ns，`is_running`+`job_count` 25,113 → 288 ns（校验 `2 == 2`）。
  回归：`test_task_scheduler`（含真实线程启动）、`test_background_tasks` 全通过。

- **`agent/toolkit.mojo` 4→0 附带发现：每次内置工具调用 717,059 ns → 36,569 ns（19.6×）**（合计 130 → 122，含 `http_approval.mojo` 4→0）
  本轮 4 个 evaluate 只是引子，真正的问题是 **`_toolkit_ns()` 完全没有缓存**：
  它每次都重建 ~90 行 Python 源码字符串（90 次 `String` 拼接）再 `exec` 一遍，
  而 `invoke_builtin` 每次都先调它 —— 即**每个内置工具调用都重新编译整个工具集**
  （`engine_tools.mojo:142` 的调用点）。加上 3 处 `evaluate`
  （`k in d` / `d[k]` / `f(r, a)`），每工具调用 **717 µs**。
  修法：按本项目既有模式加 `sys._nova_toolkit_ns` 槽位缓存（同 `sys._nova_health`
  / `sys._nova_devtools` / metrics 的 `_ADDR_SLOT`）；命名空间是常量，
  因为每个工具都通过参数接收 `root`/`args`，不闭包捕获它们。
  `Python.evaluate("exec")` → `builtins.exec`（已验证可调用）；其余 3 处改为
  `__contains__` / `__getitem__` / 直接调用 `py_fn(root, args)`。
  实测：**717,059 → 36,569 ns（19.6×，省 680 µs/次工具调用）**，新旧结果逐字一致（`hi`）。
  同轮 `http_approval.mojo` 4→0：`len(u)` × 2、`int(o is None)`、
  `format(f, '.6f')` → 直接方法 / `builtins.id` 身份比较 / `builtins.format`
  （cost_usd 格式化 11,525 → 1,460 ns，校验 `0.000048` 一致）。
  回归：`test_agent_toolkit`、`test_agent_hitl` 全通过。

- **`agent/pipeline.mojo` 6→0：并行步骤 361,087 ns → 223,102 ns**（合计 136 → 130）
  关键一处是 `_run_parallel` —— 它被 `run()` 调用，**每编排运行一次**（并行步骤）。
  原来是个三层嵌套 lambda：`ex.map(lambda h: h(inp), d.values())` 外面再套
  `zip` / `dict` / `json.dumps(..., separators=(',',':'))` / `ex.shutdown`。
  拆成直接调用：**难点是 `lambda h: h(inp)` 这个内层 lambda** —— 用
  `ex.submit(handler, input)` 逐个提交即可完全避开（不需要构造 Python 侧的可调用对象），
  再按序 `future.result()` 收集、`separators` 用 `builtins.tuple([',', ':'])`。
  ✅ **已校验新旧输出逐字节一致**：`{"a":"Xa","b":"Xb","c":"Xc"}`（含紧凑分隔符）。
  另 5 处：`_append` 的 `int(h is None)` × 2 改用上一轮验证过的 `builtins.id` 身份比较；
  `output` / `step_count` / `names` 改为直接 `dict.get` / `.__len__()` / Mojo 循环。
  实测：并行步骤（3 handler）361,087 → 223,102 ns，省 138 µs
  （绝对值以线程池创建为主，故倍数只有 1.6×，但省下的是实打实的 138 µs）。
  回归：`test_agent_pipeline`、`test_agent_pipeline_http`、`test_package_facade`、
  `test_agent` 全通过。

- **`agent/store.mojo` 收尾 6→0：六个持久化查询转换器**（合计 142 → 136）
  上一轮只清了 3 个「行 → dict」转换器，这轮把剩下的 6 个全部清完，该文件归零。
  手法相同：把 `[{...} for r in rs]` 换成 Mojo 循环 + 已有的 `_*_row_to_dict` helper
  （`_approval_row_to_dict` / `_task_row_to_dict` / `_pipeline_run_row_to_dict`），
  并补上缺的 `_session_row_to_dict`（`persist_load_session` 的 `None if r is None else {...}`
  正好就是它的 `isinstance(row, tuple)` 判空语义）。
  ⭐ 这 6 个里有 4 个是**每 HTTP 请求**的端点路径（不是冷路径）：
  `persist_load_pending`（被 http / http_approval / http_state 三个模块 import）、
  `persist_list_tasks`（http:365）、`persist_load_events`（http_events:258）、
  `persist_list_pipeline_runs`（http_pipeline:280）；另两个是会话读写。
  实测（5 行）：pending 42,103 → 16,233；list_tasks 38,847 → 8,426；
  load_events 16,246 → 1,486（11×）；list_pipeline_runs 38,961 → 9,112；
  list_sessions 33,836 → 14,538；load_session 27,632 → 2,393（11.5×）。
  合计 197,625 → 52,188 ns。
  回归：`test_agent_persist`、`test_agent_session`、`test_agent_as_tool` 全通过。

- **`devtools/types.mojo` 7→0：端点请求 51,265 ns → 14,629 ns（3.5×）**（合计 149 → 142）
  这 4 个 `_dt_*` 不是死代码（查过：`_dt_state` + `_dt_json` + `_dt_make_status` / `_compute_mw_stats`
  正是 `/__nova__/status`、`/routes`、`/requests`、`/orm`、`/middleware` 五个端点 handler 的组成，
  每个端点请求都走一遍）。7 处全部改为直接调用：
  - `hasattr(m,'_nova_devtools')` → `builtins.hasattr`；
  - `__import__('json').dumps(...)` → `json.dumps(obj, ensure_ascii=False, default=builtins.str)`；
  - `setdefault(k,[])` / `list(d.keys())` → 直接方法调用；
  - ⚠️ `lambda e: int(e is not None)` → `builtins.id(x) != builtins.id(Python.none())`。
    **Mojo 里 `PythonObject` 没有 `is not None` 的等价写法**，`none()` + `id()` 比较是零 evaluate 的替代表达。
  实测：`/__nova__/status` 51,265 → 14,629 ns（3.5×，省 36.6 µs）；
  `/__nova__/middleware` 70,929 → 16,810 ns（4.2×，省 54.1 µs）。
  回归：`test_devtools` 4 项全通过。

- **`tasks/types.mojo` 5→0：每响应 68,522 ns → 717 ns（95×）**（合计 154 → 149）
  本轮最大倍数的来源不是优化，而是**删掉一个造了却从不调用的 lambda**：
  `run_all` 的循环体第一行 `var _try_call = Python.evaluate("lambda fn, errs: ...")`
  编译完就丢掉，后面两行根本没用它 —— 每注册一个任务就白编译一次。
  ⭐ `run_all` 是**每响应后**执行的（`tasks/__init__.mojo` 注释写着
  "framework runs bg.run_all() after response"），所以这是每请求 3 任务 = 3 次白编译。
  删掉它（连同 `format_exc` 的那次）后：`run_all` 68,522 → 717 ns。
  另外 `submit_with_args` / `submit_with_two_args` / `shutdown` 各 1 处改为直接
  `self._executor.submit(...)` / `.shutdown(wait=)`：`submit_with_args` 23,066 → 7,122 ns（3×）。
  ⚠️ **判定死代码的方法**：`grep -n "_try_call" <file>` 若只有定义行，就是永不执行。
  这已是本项目里第二个（第一个是 `_mig_to_py_dict`），两者都占着棘轮计数。
  回归：`test_background_tasks` 全项通过。

- **`agent/multi.mojo` 11→6：每编排运行 512,425 ns → 172,899 ns（省 340 µs）**（合计 159 → 154）
  这次的重点不是「删掉 evaluate」，而是**「把编译缓存起来」**：`_execute_plan` 每次调用
  都 `exec` 一段 11 行源码（含一个完整函数定义 + 函数内的 import），实测独占 **313 µs** ——
  比一行 lambda 贵一个量级。改为**编译一次**后缓存在 `sys._nova_multi_plan_ns`
  （与 `sys._nova_health`、`sqlite_ffi._PyHelpers` 同款），此后每次只做一次 `.__getitem__('_go')`。
  另外两条每运行路径一并直调：`subagent_names` 的 `list(d.keys())`（11,170 → 1,689 ns）、
  `_aggregate_json` 的 `json.dumps(..., separators=)`（22,859 → 5,817 ns）。
  ⚠️ **这类「整段源码 exec」的目标，正确做法是缓存，不是搬到 Mojo 侧**：源码是一整个函数
  定义，逐行搬过去会把「一次编译」变成「N 次跨界调用」，反而更慢。
  （`json.dumps` 的 `separators` 是元组关键字参数，Mojo 侧要先用 `builtins.tuple(list)` 造出来。）
  三处合计：512,425 → 172,899 ns。剩下的 6 处是工厂与访问器，不在编排运行路径上。
  回归：`test_agent_multi` 通过。

- **`graphql/http.mojo` 5→1：每请求 46,098 ns → 5,405 ns（8×）**（合计 163 → 159）
  每请求 3 处：`_gql_state()` 里的 `hasattr`、`__import__('json').loads(b)`，
  以及一个 `d.get(k, dv=None)` 的 lambda。
  ⭐ **注意那个 `get` lambda 是「造一次、用三次」**（取 `query` / `operationName` / `variables`）——
  它占 1 行却服务 3 次取值。这说明计数会**低估**这类 lambda 的价值（看起来只有 1 处，
  实际替你省了 3 次跨界）；反之若只改掉两个 `.get` 而留着 lambda，代价仍是 1 次编译、不是 3 次。
  改为直接 `hasattr` / `json.loads` / `payload.get(...)`。
  subscription 路径另 1 处一并改掉（`_nova_graphql_sub` 缓存命中时也要每次重编那个 lambda）：
  13,226 → 2,214 ns（5×）。
  剩下的 1 处是 `_subscription_runtime` 里首次使用时的 exec，只跑一次，不动。
  回归：`test_graphql` 与 `test_graphql_http` 通过。

- **`a2a/http.mojo` 7→0：A2A 每请求 66,826 ns → 6,596 ns（GET card，10×）**（合计 170 → 163）
  又是「访问器被热路径放大」，但这回放大的**是缓存查找本身**：`_a2a_store()` 每次调用
  都要跑一遍 `hasattr` + `setattr` + `getattribute`（3 次），而 `_a2a_inst()` 套着它、
  `_a2a_table()` 又套着 `_a2a_inst()`。于是
  · GET card = `_a2a_inst()`(3+1) + 取 card(1) + `json.dumps`(1) = **6 次**
  · GET task = `_a2a_table()`(3+1+1) = **5 次**（POST create / POST message 同样走 `_a2a_table()`）
  改为直接 `hasattr` / `__setattr__` / `__getattribute__` / `d.get(...)` / `j.dumps(o)`。
  实测：GET card 66,826 → 6,596 ns；GET task 51,605 → 3,413 ns（15×）。该文件现已零 evaluate。
  回归：A2A 全部测试（test_a2a / test_a2a_http / test_a2a_e2e / test_a2a_client）通过。

- **`orm/migration.mojo` 删掉死代码 `_mig_to_py_dict`（4 处）**（合计 174 → 170）
  全仓库零调用：它曾被 `nova.orm.__init__` 导出、后来刻意移回子模块，`test_migration_v2`
  也已删过它的未使用 import；它注释里提到的用途 `rollback_to` 要求调用方自己传 dict 列表，
  并不经过它 —— 重构残留。
  **⚠️ 这一笔没有性能收益**：migration.mojo 剩下的 14 处全在 `diff` / `seed` /
  `generate_*` / `migrate_dir` / `rollback_dir` 等开发期与启动期操作上，请求路径上一处都没有
  （CLI 对 migration 零引用，源码里唯一的"调用"是 `migration_scripts.mojo` 注释里的示例）。
  删它是因为**永不执行的 4 处计数会一直把后续归因引到这个冷文件上**。
  回归：`test_migration_scripts` 与 `test_migration_v2` 均通过。

- **`agent/tool.mojo` 去掉每次工具调用的 14 次 evaluate：181,012 ns → 9,910 ns（18×）**
  （合计 183 → 174）。这是 MCP `tools/call` / A2A skill 调用路径：
  `run_agent_tool` 会走 `_build_agent`，而 `_build_agent` 的前 9 行全是
  `_get_str` / `_get_int` / `_get_bool` —— 这三个访问器的**整个函数体就是一次 `Python.evaluate`**，
  于是每次调用被放大成 9 次编译；再往上 `_build_agent` 自己还有 4 次
  （`d.get('mcp_urls', [])` / `len(u)` × 2），`run_agent_tool` 取入参还有 1 次。
  改为直接 `d.get(...)` / `d.__setitem__(...)` / `.__len__()`；`_get_int` 保留了原来的
  `int(...)` 强制转换（JSON 进来的配置可能是字符串），`_get_bool` 同理保留 `bool(...)`。
  分项：9 次访问器 124,386 → 7,221 ns；4 处直接取值 39,632 → 987 ns；入参提取 16,994 → 1,702 ns。
  回归保护是 `test_agent_as_tool` 与 `test_agent_persist`（各 5 项，均通过）。

  剩下的 5 处在 `register_agent_tool` / `register_as_a2a_skill`，是注册期一次性开销，不动。

- **`agent/store.mojo` 三个「行 → dict」转换器去掉 evaluate，`persist_load_*` 48,832 ns → 11,991 ns（4.1×）**
  （合计 186 → 183）。`_approval_row_to_dict` / `_task_row_to_dict` /
  `_pipeline_run_row_to_dict` 的**整个函数体**就是一次 `Python.evaluate`，
  而它们恰好被 `persist_load_approval` / `persist_load_task` /
  `persist_load_pipeline_run` 逐命中调用 —— 每请求/每次加载一次编译（15 µs 量级）。
  改为直接用 `__getitem__` 取值、`__setitem__` 建 dict。`fetchone()` 落空时返回
  Python `None`，这里用一次 `isinstance(row, tuple)` 区分两种情况（`sqlite3` 的行就是
  tuple），不引入新的 C 符号声明。
  **这三个函数此前没有任何测试覆盖**，所以另外手写程序验证了：命中时九列/八列字段逐个比对、
  落空时三者都返回 None（新旧一致）；上面 ns/op 含 SQLite SELECT 本身的开销。

  **没动同文件另外 6 处**（`persist_load_pending`、`persist_list_tasks`、`persist_load_events`、
  `persist_list_pipeline_runs`、`persist_load_session`、`persist_list_sessions`）——
  它们是「一个 lambda 在 Python 侧把整个结果集编成列表」：**每次调用只编译一次，与行数无关**，
  把循环搬到 Mojo 侧会让跨界调用变成「每行 × 每列」，`persist_list_tasks(limit=100)` 这类
  多行结果反而更慢。要消掉它们的编译开销，正确的做法是**编译一次后缓存**（门禁脚本自己注着
  「缓存一次的 lambda ~200 ns/次，约 70–90×」，本仓库 `orm/sqlite_ffi.mojo` 的 `_PyHelpers`
  与 `observability/health.mojo` 的 `sys._nova_health` 都是这个套路），留待下一次。

- **`events/types.mojo` 去掉 18 处 `Python.evaluate`，`emit()` 单次 80,792 ns → 3,623 ns（22×）**
  （合计 204 → 186）。
  `EventBus` 的 `emit` 是每事件调用的真热路径：旧写法每调一次就编译 4 个 lambda（取/放锁、
  `list(d.keys())`、`d.get(k)`），而这几件事**本来就能直接做** —— 锁就存在 `self._lock` 里，
  `dict.get` 是绑定内建方法。
  改法不是另写一套 helper，而是**复用同包已有的**：`nova.events.bus` 早就有实测版
  `_py_dict_get` / `_py_list_len`（`PyObject_Size`）/ `_py_is_none` / `_py_addr`，
  `redis_bus.mojo` 一直在 import 这四个 —— `types.mojo` 是唯一还自带 evaluate 副本的文件。
  顺带删掉 `_py_dict_len`（**零调用方**，本轮第二处死 helper）与未使用的 `Dict` / `Optional` 导入。
  过程里 `_release` 从「吃参数的 lambda」变成绑定方法后，`emit()` 末尾一处 `_release(self._lock)`
  漏改，测试以 `lock.release() takes no arguments (1 given)` 报出 —— 现有 `test_event_bus.mojo`
  10/10 覆盖到了（不过它用裸 `except:` 吞异常，排查时看不到原因，靠单独复现才定位）。

- **`driver.mojo` 把一条没做的规划写成了现状**（`DatabaseDriver` trait 的三处描述）。
  它声称 `PostgresDriver` 是「pure Mojo over libpq — see `nova.orm.pg`」。实际
  `PostgresDriver` 是 **psycopg2**（`postgres.mojo:42` 明写，`engine.mojo:42` 也这么写），
  而 `nova.orm.pg` 虽然确实是 pure libpq，却**根本没有实现 `DatabaseDriver`** —— 它是独立的
  连接/结果层（`Connection` / `Params` / `Result`）。一句话里错了两件事，且指向的模块
  与被描述的对象不是同一个。同文件另两处连带错误：顶部说「SQLite 和 PostgreSQL 路径取数据
  完全不需要 Python」（PostgreSQL 要过 psycopg2）；实现清单说 MySQL 是「唯一还在 Python 侧的
  后端」（PostgreSQL 同样是）。
  按 `docs/plans/v2-release-scope.md` 的既定判断，**保留 Python 驱动是决定而非疏漏** ——
  错的只是文档把未做的 libpq 迁移描述成了已完成。已改为如实描述：哪个后端还在 Python 侧、
  `nova.orm.pg` 是什么、转换发生在哪里。

- **七个测试套件此前从未在 CI 里跑过**（`tests/run_tests.sh` 新增 119–125 段）。审计热路径时
  用 `--only` 过滤发现 `test_agent_toolkit.mojo` 返回 `FILTER total=117 kept=0` —— 那不是
  「没有匹配的用例」，是「这个文件从来没被登记」。顺着查下去共七个：
  `test_agent_toolkit`（builtin 工具 + path/glob/grep  confinement）、`test_agent_session`
  （build / compaction / persistence）、`test_mcp_client_sse`（4 例）、`test_cookie_jar`、
  `test_typed_columns`、`test_a2a_http`（card/create/get/message/stream/404）、
  `test_llm_structured`（15 例）。它们存在、能编译、跑得过，但**套件没有通往它们的路径** ——
  对一个文件来说，跑不到和不存在是一样的。
  逐个手编跑通确认不依赖网络或外部服务后才登记（在冷 runner 上过不了的套件会把静默缺口
  变成响亮的失败）。全量 **133 → 140 段**。
  仍然刻意不登记的：外部 DB 套件由 `scripts/db_*.sh` 驱动；`gpu_smoke` / `llm_engine_server` /
  `probe_*` / `test_main` / `test_minimal` 是手动驱动与编译探针，不是回归网。
  注：`test_mcp_client_sse.mojo` 是上一轮 MCP OAuth 那笔提交的回归，登记前它一直没跑过。

- **MCP OAuth：签发时绑定的两样东西，兑换时被丢掉了**（`nova.mcp.oauth`，OAuth 身份边界项）。
  ① **scope 从未被记录**：授权器被问到 `(auth, client_id, redirect_uri, scope)`，但签出的 token
  只有 `subject` + `client_id` + 过期时间 —— 于是「同意了什么」不构成凭证的一部分，为 `mcp:read`
  签发的令牌与为任意范围签发的令牌**无法区分**，业务侧也无 API 可读回，身份边界只剩「谁」没有「同意了什么」。
  现在 scope 随 code 签发、随 token 落地，`/oauth/token` 响应带 `scope`，新增 `mcp_oauth_scope(auth_header)`
  与 `mcp_oauth_subject` 并列（已加入 `nova.mcp` 导出面）。
  ② **`redirect_uri` 绑定在省略时不做校验**：`e_uri != redirect_uri` 前有个 `redirect_uri != ""` 的短路，
  caller 不带该参数即跳过比对 —— 而授权请求**总是**带 redirect_uri，RFC 6749 §4.1.3 要求兑换时必须带且
  逐字节相同。现在必填且精确比对，省略即 `invalid_grant`。
  由 `tests/test_mcp_oauth.mojo` 新用例 `test_token_carries_the_consent` 钉住，两个修复各做一次变异均转红：
  恢复短路 ⇒ 「a redemption that does not prove the redirect_uri is refused」；scope 置空 ⇒
  「the token response carries the scope」。
  ③ **同一端点的两道门各说一套**（`nova.mcp.session`）：POST 走 `mcp_oauth_check_auth`，GET 流
  （`mcp_handler_get`）却问 `mcp_oauth_subject(...) != ""` —— 主体强制开启时两者一致，一旦用了
  `mcp_set_oauth_require_identity(False)` 退路就分叉：一个「活着但无主体」的令牌在 POST 被放行、
  在 GET 被 401，退路签出的令牌**永远开不了它本该授权的 SSE 流**。现在 GET 与 POST 用同一道门。
  新用例 `test_sse_gate_is_the_post_gate` 钉住（先红后绿，变异退回旧判定 ⇒ 转红）。

- **TLS：一个从不发言的连接能占住一个连接线程（和一个准入槽）整整一个握手预算**
  （`nova.http.tls_server`，TLS 握手调度项）。握手预算是从 accept 起的「一个总期限」：先等客户端
  首字节（`_await_client_hello`），再做 `SSL_accept`，两者共享它 —— 于是「等待」这一段最长可占满
  整个预算（默认 5s）。而并发派发下等待**是要占线程 + 占 `ssl_max_in_flight` 槽的**，所以
  `max_in_flight` 个只完成 TCP、永不发字节的连接就能把合法客户端全部拒掉，且每隔一个握手预算
  就能再来一轮（实测：`max_in_flight=2` 时 2 条沉默连接即让第三个客户端 `EOF in violation of
  protocol`）。串行循环同理：一个沉默 peer 能把 accept 循环停满整个预算。
  修法：给「等首字节」一段**独立的短预算** `ssl_hello_timeout_ms`（默认 1000ms，是握手预算的
  **一段**而非叠加 —— 首字节到达后剩下的时间仍归 `SSL_accept`）；`0` 表示不要这个单独上限
  （沿用旧行为）。由 `tests/test_tls_concurrent.mojo` 新用例钉住：**直接测「服务器什么时候关掉
  沉默连接」**（客户端侧读到 EOF 的时刻），500ms 预算 / 3000ms 握手预算下须落在两者之间
  —— 实测修复后 501ms（连跑 3 次一致）；变异（让 hello 预算失效）⇒ **3003ms** 转红（连跑 2 次一致）。
  ⚠️ 同一断言的**第一版**是「两个沉默 peer 占满两个槽 ⇒ 第三个客户端被拒」，实测时通时不通
  （同一二进制 run1 通 / run2 不通），取决于槽位瞬时占用；已改为直接测量关闭时刻，不再依赖
  槽位耗尽 —— 写这类「看服务器什么时候放弃」的测试时，测**它放弃的时刻**，别测「它被占住了」。

- **`AsyncEngine` 的 SQLite / MySQL 后端：`min_size` 是空转的，且并发开连接会撞锁**
  （`nova.orm.async_engine`，MySQL 池）。连接**按工作线程**持有，所以「min_size 条连接」等于
  「min_size 个工作线程」。预热此前是「提交一个、等它做完、再提交下一个」——`ThreadPoolExecutor`
  会把每个任务都交给同一个刚空闲的线程 ⇒ `min_size=3, max_size=3` 建出来的池只有 **1** 条连接、
  1 个工作线程（实测），首次并发突发时才现开，恰好把 `min_size` 本该提前付掉的握手成本
  （MySQL 每条都要 TCP 握手 + `SET SESSION sql_mode`）推给第一个并发尖峰。现在预热任务先全部
  提交、再用 barrier 各自钉住自己的线程，线程无法空闲被复用，连接数与线程数确定等于 `min_size`。
  同时开连接改为池内串行：`PRAGMA journal_mode=WAL` 要独占文件，两条连接同时开会有一条报
  "database is locked"（突发建连时同样会撞）。由 `tests/test_async_orm_sqlite.mojo` 两条新用例
  钉住（连接数 + 开连接的并发峰值 == 1，均无需 MySQL 服务器 —— SQLite 与 MySQL 共用这套线程池）；
  变异验证：去掉 barrier 的**等价旧写法**（逐条顺序预热）两条都红（1 of 3）、去掉串行化则
  「peak was 3」红。

- **OTLP 导出：重叠的后台导出会让「已发走」的进度倒退，同步导出会丢掉 POST 期间的 span**
  （`nova.observability.otlp`）。① 每次后台导出完成后把「本次快照最后一条 span 的 id」写进
  `sys._nova_trace_pending_drain`，写的是单槽位 —— 先开始的导出（快照更短）可能后完成，最后写入者
  胜出，于是 drain 点**往回退**：另一批导出已经发走的 span 留在 store 里，下一轮再发一次，后端出现
  重复 span。现在标记以列表累积（加锁的读-改-写），drain 侧逐条丢弃，落在**最靠后**的那条上。
  ② 同步 `export()` 成功后调用 `native_clear()` 清空整个 store：POST 期间新记录的 span 不在快照里，
  会被无声丢掉（永远不会导出）。现在与后台路径一致 —— 留下本次快照最后一条的 id 交给下一次读来
  drain。③ store 为空时 `export_async()` 仍起线程 POST 一个空 payload（该路径常按请求调用，空请求
  也是一次往返），现在不起线程、不发请求。由 `tests/test_otlp.mojo` 三条新用例钉住（mock collector
  改为 `ThreadingHTTPServer` 并让先到的请求更慢，从而**确定地**复现「先开始的导出后完成」）；
  三处变异各自红在对应断言上。

- **DevTools：挂载之后调用 `clear_logs()` / `set_max_logs(n)` / `enable_orm_profiling()` /
  `disable_orm_profiling()` 只改了实例侧，中间件读到的仍是旧状态**。`install()` 把本实例的
  Python 集合发布到 `sys._nova_devtools`，中间件每次请求都往**当时读到的对象**里 append —— 于是
  `clear_logs()`（它换掉列表对象）之后新日志全部落进孤儿列表：日志照记，但实例与
  `/__nova__/requests` 永远看不到；`set_max_logs(n)` 之后中间件继续按旧上限裁剪；
  `enable_orm_profiling()` 之后 `/__nova__/status` 的 profiling 徽章仍停在 0。现在这四个改动
  都会重新发布挂载状态（幂等 `_mount_state`；只有已挂载时才发布，不会把从未 `install()` 的实例
  意外挂到 `sys` 上），`set_max_logs(n)` 顺带立刻裁剪现有条目。由
  `tests/test_devtools.mojo::test_mount_mutators_reach_mounted_state` 钉住，三处变异分别红在
  对应的三条断言上。

- **服务端会话：同一请求内连续 rotate（或 rotate 后 destroy）时，旧 cookie 仍能读到会话**。
  此前只记录「最近一次 rotate 前的 ID」，于是第二次 rotate 把原 ID 覆盖掉，而之后任何修改都会
  重新落库该 ID —— 会话固定/旧凭据回收失败。现在首个 rotate 前的 ID 全程保留，destroy 同时清理
  当前 ID 与原 ID，且 destroy 之后的 touch/rotate 不会把会话复活。
  由 `tests/test_session.mojo` 钉住（重复 rotate、rotate→destroy→rotate/touch、旧 cookie 重放），
  修复前重复 rotate 用例明确失败。

- **内存会话后端：被遗弃的会话永不回收**（`nova.session.store`）。过期此前只在该 sid 被**读到**时
  才删除，而「被遗弃」的定义恰恰是没人再带着这个 cookie 回来 —— 于是每个创建之后又被忘掉的会话
  （不再回访的访客、不带 cookie 却持续 touch 会话的机器人）都留在进程内的表里直到进程退出：写入
  1 个存活 + 256 个已过期会话后 `count()` 仍是 257，增长完全由流量驱动，也就是由任何能发请求的
  一方驱动。现在 `SessionMemory.set()` 顺带清扫：每 64 次写入扫一次，表超过 4096 条时按 1.5 倍
  几何阈值再扫（摊销 O(1)，表全是活会话也不会每次插入都全表扫）；`SessionMemory.sweep()` 公开，
  「全部登出」这类场景可以立刻回收。存活会话不受影响（控制断言钉住）。同时过期改用单调时钟
  （`monotonic_ms`）计量：墙上时钟被回拨（NTP 校正、虚机快照还原、手工改时间）曾让已过期的会话
  继续有效 —— 过期是安全控制，不该跟着墙上时钟走；Redis 后端继续使用原生 TTL。
  由 `tests/test_session.mojo` 第 12 节钉住（`ttl_sec=0` 即「落地即过期」，无需 sleep 与时钟注入）；
  变异验证：去掉自动清扫后断言红（count=257）、清扫无差别删除时「存活会话仍在」断言红。

- **AsyncEngine 同步路径的死连接不会被淘汰**（MySQL `KILL CONNECTION` / PG 后端被杀后）：
  cursor 创建、执行、commit、事务路径中判定为连接失效的错误现在会关闭该连接并从跟踪列表移除，
  下一次操作重新连接；**已执行过的写不重放**（它可能已经落库，重放会写两次）。普通 SQL 错误
  （语法错、约束冲突）不会误淘汰健康连接。本地故障驱动回归无需真库即可执行
  （`test_async_orm_sqlite.mojo::test_dead_connection_recovery`）。

- **并发 TLS 的握手阻塞在 accept 上**：握手现在整段移到连接工作线程，静默/慢 ClientHello
  不再拖住后面的连接（此前一个不说话的对端能让 HTTPS 循环停摆）。握手与请求各自受一个绝对
  截止期限约束，在途连接数上限有限（可配），超限连接直接关闭。回归见
  `test_tls_concurrent.mojo`（含串行模式对照）与 `test_tls_timeouts.mojo`。

- **`ConnectionPool.release()` 归还一个「租借期间被杀掉」的 PG 连接时会抛异常**（故障注入发现的）：
  `_release_postgres` 无条件执行 `conn.rollback()`，而死后端上的任何语句都必然失败 ⇒ 请求已经熬过了
  故障（PG 重启、pgbouncer 驱逐、网络抖动），却在归还连接这一步 500，且错误信息指向 `release()` 而不是
  故障本身。现在 rollback 失败即视为连接已死：以 `close=True` 归还让 psycopg2 丢弃它、下次借出新建，
  而不是把异常抛回请求路径 —— 死连接放回池里只会被下一个请求拿到。由 `test_db_faults.mojo` 的两条断言
  钉住（归还不抛 + 再借出可用）。

  - **测试套件不再被一个崩溃用例卡死**：Mojo 用例用 `subprocess.Popen` 起的 Python mock
  （`openai_mock_server.py` / `mcp_mock_server.py` / `anthropic_mock_server.py` /
  `a2a_mock_server.py` / `retry_mock_server.py`）继承了父进程的 stderr —— 也就是
  `run_tests.sh` 里 `nova_run ... 2>&1 | tee` 的管道。用例一旦崩溃或触发 `timeout -s KILL`，
  mock 就变成孤儿并继续持有该管道写端，`tee` 永远等不到 EOF，整个套件挂死（此前只能手动 kill 才继续）。
  现在 Popen 一律带 `stderr=DEVNULL`，且每个 mock 启动时装入 `tests/mock_watchdog.py` 的父进程看门狗：
  父进程一死（SIGKILL / SIGSEGV / abort 都算，此时 `atexit`、`try/finally` 都不会执行）mock 自行退出。
  新增 `tests/mock_watchdog_check.py` 并登记为 `run_tests.sh` 第 118 段，去掉看门狗立即变红（已变异验证）。

  ## [5.0.1] - 2026-10-12 — 排掉 mojo 1.1.0(新人第一步的坑),以及 per-client 限流的槽位

### Added

- **裸 `assert` 门禁（`pixi run gate-no-bare-assert`，CI 同名 step）**：`scripts/check_no_bare_assert.py`
  扫 `src/` 与 `tests/` 下全部 `.mojo`，命中行首 `assert` / `debug_assert` 即红。Mojo 1.0.0 把两者编译成
  空操作 ⇒ 用 `assert` 写的断言恒过（假绿），Nova 的测试一律 `nova.testing.check`（打印 + `abort()`，
  exit 132）。匹配刻意收窄（要求同行是调用或比较形式），以免把注释/文档里的英文散文当代码误报；确有
  非测试用途可在行尾写 `# allow-bare-assert`。已做变异验证：造一个真 `assert` 的文件确认变红，造两行
  散文确认不误报。顺带把 `src/nova/security/hash.mojo` 的 docstring 示例从 `assert` 改成 `check` ——
  那处是会被下游照抄的坏榜样（对应已知缺口第 10 条）。

### Fixed

- **根治「新人第一步就踩」:解析器装上 mojo 1.1.0 直接编译失败**:发行包的 `requirements.run`
  写的是 `mojo >= 1.0.0,<2` —— 上界太宽。2026-10-12 实测官方通道 mojo 的版本集合为
  `[0.25.6.0, 0.25.6.1, 0.25.7.0, 0.26.1.0, 0.26.2.0, 1.0.0, 1.0.0b1, 1.0.0b2, 1.1.0, 25.5.0]`,
  **1.1.0 final 已发布**,`<2` 放行它;而 nova 5.0.x 是拿 mojo 1.0.0 预编译的 ⇒ `pixi add nova`
  装完编译不过。约束收紧为 `mojo >= 1.0.0,<1.1,!=1.1.0.dev*`(`!=` 那半保留:conda 把
  `1.1.0.dev*` 排在 1.0.0 之前、且 dev < 1.1,光有 `<1.1` 拦不住它)。**这是发行包侧的修复** ——
  已经装了 5.0.0 的人照 README 显式写 `mojo >=1.0.0,<1.1` 即可,不必等这个版本。顺带更正旧
  注释:它把 `26.5.0` 当成 mojo 的版本,那是 `max` / `max-core` 的,mojo 没有 26.5.0。
- **per-client 限流在真实客户端规模下形同虚设**（已知缺口第 9 条）：`RateLimitMiddleware(per_client=True)`
  的桶表固定 **64** 槽，同时活跃的不同客户端超过槽位时，新来的客户端发现 4 步探测全被占，就被塞进 base
  槽、把原租户挤走 —— 而挤走走的是 `_stock()`，**把桶重新装满**，于是双方都拿回满配额而不是刚花掉的那一个，
  限流实际失效。槽位抬到 **1024**（24 KiB，`install()` 里一次性分配，不进请求路径 ⇒ 无每请求成本）。
  新增回归测试 `test_ratelimit_per_client_table_outgrows_the_old_64`（`tests/test_middlewares.mojo`）：断言
  200 个不同客户端要占 ≥150 条槽位；变异验证 —— 槽位改回 64 时实测只占 80 条，测试如期变红。跨进程配额
  仍要 Redis（第 2 条不变，本条只修进程内的挤占）。

### Fixed
- **README「诚实的局限性」第 3 条与实现相反**：自 4.0.0 起（V2-17 结算）`TaskBroker` 的 `reliable` 默认已是 `True`，`enqueue` / `consume` 这组朴素 API 由可靠路径提供服务（reserve → ack，租约超时回收重投），而旧文案仍以现在时写着「默认那条路（`consume`）仍然会丢」——读者照它做会以为默认会丢任务。已改为陈述当前语义，并保留「`reliable=False` 那条路仍然会丢」（这才是本条留在清单里的理由）、两条诚实限制（at-least-once、崩溃残留的是租约不是任务）以及「升 4.0.0 前先排空旧队列，两条路径键空间不互通」。代码、测试（`tests/test_broker_reliable_switch.mojo`）与 roadmap 三处原本都已跟上，只有 README 没跟上。
- **`docs/support.md`「当前已知限制」标着「当前版本（1.0.0）」**，已更正为 5.0.0，并说明该清单自 1.0 起维护、此后每条按当前版本复核。
- **`docs/support.md` 的 gRPC 条仍写着「按拍板 DS-2 排 1.1」**，该排期已过期——至今（5.0.0）仍是手写 wire codec（`src/nova/grpc/__init__.mojo` 明说本项目无 `.proto` 编译器）。已改为标注排期过期、需要请提 issue 重新排期，避免读成「下一版就有」。
- **README「演进路线图」把 WASM 技术验证（方向五）与迁移指南与版本化文档（方向六）写成「剩余低优先项」**，而 `PLAN.md` 收尾清单里两项均已结算（WASM 经评估关闭；`docs/migration-guide.md` 与 `docs/version.md` 已交付）。已改为陈述结算结果。
- **`.github/workflows/ci.yml` 里两个从未被执行过、因此从未暴露的 bug**（第一次真跑才现形）：① `uses: prefix-dev/setup-pixi@v0.8` —— **该版本不存在**（实际有 `v0.8.1`…`v0.8.14`、`v0.11.0`），GitHub 报 `unable to find version v0.8`，除 `docs-build`（唯一不用 setup-pixi 的 job）外 7 个 job 全部在 `Set up job` 阶段失败；已改 `v0.8.14`（v0.8 系列最新补丁，参数兼容性风险最小）。② setup-pixi 默认把 pixi 装到 `~/.pixi/bin/pixi`，而自托管 runner 与开发机是同一台机器、那里已经有了一个 ⇒ `Destination file path ... already exists` 直接失败；已加 `pixi-bin-path: "${{ runner.temp }}/pixi-bin"` 装到 runner 专属临时目录，并设 `post-cleanup: false`（否则默认清理会删 `~/.cache/rattler` 上万文件，在本机被批量删除保护拦下并报错）。⚠️ ② **尚未被实跑验证**：改完后 Compile gate 每次都在前一步 `checkout` 的 `git fetch` 上被网络掐断。
- **`.github/workflows/ci.yml` 第三个从未暴露的 bug：Compile gate 的 `mojo build` 缺必需的链接参数** —— `pixi run mojo build -I src src/main.mojo -o /tmp/nova` 少了 `-Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3`，ld 报 `undefined reference to PyGILState_Ensure / PyGILState_Release` ⇒ `failed to link executable`，**这个 job 从未有可能通过**（CI 从未跑到这一步，是本地照抄命令行实跑才现形的：不带必失败，带上 16s 编出 1.9M 产物）。三处 `mojo build`（application entry / 3 个 representative tests / benchmark 的 Build server binary）一并补齐；representative tests 另加 `-o /tmp/...`，原先不带 `-o` 时产物会掉进工作区根目录（实测生成 `./test_router`）。验证方式：从 ci.yml 解析出 `run` 原文后在本地 bash 实跑，两条均 exit 0。
- **更正上一条**：② 已部分验证 —— `pixi-bin-path` 确实生效（run 37869575357 中 `_work/_temp/pixi-bin` 一路长到 41MB），但那次下载随后在本机网络下 `aborted`、重试 `ETIMEDOUT`。故 7 个 job 改为**自托管时跳过 setup-pixi、直接把本机 `~/.pixi/bin/pixi` 放进 PATH**（没设 `vars.CI_RUNNER` 即 GitHub-hosted 时行为不变）；本机那份 pixi 曾在回收站里，已于 2026-10-09 恢复到 `~/.pixi/bin/pixi`（0.81.0）。

- **`.github/workflows/ci.yml` 第四个从未暴露的 bug：`downstream-verify` 的 lock 校验表达式抓空 ⇒ 这个 job 必然 FAIL** —— `pixi.lock` 里 nova 那一行实际是 `- conda: https://prefix.dev/mojo-force/linux-64/nova-5.0.0-hb0f4dca_0.conda`，而 ci.yml 找的是 `url: "https://repo.prefix.dev/mojo-force/..."`：宿主少了 `repo.`、字段是 `conda:` 而非 `url:`，两处都不符 ⇒ `LOCKED_URL` 为空 ⇒ `case` 落到 `*) ` 直接 `exit 1`。装包本身一直是对的（首次真跑即正确锁到 nova-5.0.0，与 `VERSION` 一致），错的只是这条校验。已改成不依赖宿主前缀与字段名的写法，并用 run 37887964422 留下的真实 `pixi.lock` 复验走到 OK 分支。
- **`.github/workflows/ci.yml` 第五个 bug：`downstream-verify` 生成的下游 `pixi.toml` 没给 mojo 上界 ⇒ smoke 编译必崩** —— 干净下游解析到 `mojo 1.1.0-release`，而 nova 5.0.0 是拿 `mojo 1.0.0` 预编译的 ⇒ `Mojo precompiled file is incompatible with the current version of the Mojo compiler`。根因是 nova recipe 的 mojo 上界写的是 `<2`，拦不住 1.1（⚠️ **真实用户 `pixi add nova` 同样会踩到**，目前只能靠文档教的 `mojo>=1.0.0,<1.1` 自救）。已在 gate 生成的 `pixi.toml` 里按文档写法钉住 `mojo = ">=1.0.0,<1.1"`；recipe 上界本次不动。
- **`.github/workflows/ci.yml` 第六个 bug：`benchmark` 无条件执行 `sudo apt-get install -y wrk`** —— GitHub-hosted 有免密 sudo，自托管 runner（与开发机同一台）**sudo 要密码** ⇒ `sudo: a password is required` 直接 exit 1，而本机 `wrk` 早就装在 `/usr/bin/wrk`。已改为「已有 wrk 就直接用；没有且能 `sudo -n` 才装，否则报一条可操作的 error」。
- 上面三条修完后按「命令先实测」在本地照抄 ci.yml 的 `run` 原文复跑：`downstream-verify` 三步全绿（解析出 mojo 1.0.0、输出 `nova smoke test: ok`）；`benchmark` raw-connect 9,058 QPS（门槛 5,000）、wrk keep-alive 156,222 QPS（门槛 60,000）均通过。 随后 dispatch 在真实 runner 上复验：两个 job 均转绿，CI 实测 raw-connect **11,506 QPS**、wrk keep-alive **283,119 QPS**（与本地数字分属不同时刻的测量，**不可互比**）。
- **`docs/support.md`「当前已知限制」缺一条用户会直接踩到的 Mojo 版本上界限制**：nova 5.0.0 的 `nova.mojoc` 由 Mojo 1.0.0 构建，而发行包约束是 `mojo >=1.0.0,<2,!=1.1.0.dev*` —— 排得掉 `1.1.0.dev*`、**排不掉 1.1.0 final** ⇒ 不照快速上手那样显式写 `mojo>=1.0.0,<1.1` 的用户，`pixi add nova` 会装上 Mojo 1.1.0，编译即报 `Mojo precompiled file is incompatible with the current version of the Mojo compiler`。已把这条与该怎么写补进已知限制清单（由 CI `downstream-verify` 首次真跑实证）。
- **`docs/ci.md` 第六节仍把 `downstream-verify` 当成「只在手动下跑过」**：该 job 已于 2026-10-09 夜间的 `schedule` 触发运行（run 37918721211）中**首次无人值守执行并通过** —— 干净下游锁到 `nova-5.0.0-hb0f4dca`、smoke 输出 `nova smoke test: ok`，全程 58 秒（pixi 包缓存命中，验证一步没少）。已补上这一事实，并记下两条新坑：① **定时不定点**（cron 写 UTC 03:17，实际三次 `schedule` 运行都在 UTC 10:18–10:38 才启动，`gh run list --event schedule` 才是实际时间，别按 cron 时间去等）；② 至此**只剩 `benchmark` 从未在定时路上跑过**（其 `if` 只认 `workflow_dispatch`，nightly 里必然 skipped），「它是对的」的证据仍只有手动那一次。
- **`.github/workflows/docs-pages.yml` 用了 mkdocs 并不存在的 `--site-url`**（该 workflow 只由 `workflow_dispatch` 触发，而「暂不公开发布」的决定让它**一次都没跑过** ⇒ 错误从未暴露）：2026-10-10 首次执行即红在第一步 —— `Error: No such option '--site-url'. Did you mean '--site-dir'?`（mkdocs 1.6.1 实测 exit 2；`mkdocs build --help` 里只有 `-d, --site-dir`，没有 `--site-url`）。⚠️ 这意味着**启用 Pages 那天就是它第一次运行的时候，届时必然第一步红**。已改为生成一份只多出 `site_url` 的覆盖配置（`mkdocs.yml` 里没有 `site_url` —— 站点地址未定，不想先写死一个不存在的），owner / repo 从 `GITHUB_REPOSITORY` 切分。修好后同一 workflow 的 `Build docs` 已绿（run 38011902684），停在 `configure-pages` 报 `Get Pages site failed` / `HttpError: Not Found` —— **Pages 未启用**，属该文件头部清单第 2 条前提未满足，**不是 workflow 写错**，「暂不公开发布」的决定不变。ℹ️ 顺带澄清一个原先的担心：`${{ github.event.repository.name }}` **是有值的**（日志里确实展开成 `mojothon/nova`），坏的只有 `--site-url` 这一个选项。这是第 7 个「没跑到过 ⇒ 正确性为零」的同类 bug。
- **三处 user-facing 文档仍在说「CI 从未跑起来」，与实现相反**（2026-10-09/10 的 CI 整治已推翻它们）：`README.md` 已知缺口第 14 条（「job 从未真正启动」「这些没有一处被第二个执行点验证过」「`vars.CI_RUNNER` 未经实跑验证」）、`docs/support.md` 第四节（「CI 绿勾当前不等于门禁跑过」「不要看 Actions 页面下判断」）、`docs/release.md` 5.0.0「已知未结案」第一条。已改写为当前事实：8 个 job 每次 push 都真跑、夜跑 `37918721211` 里 `downstream-verify` 首次无人值守执行即通过、`vars.CI_RUNNER` 已实跑验证；**仍然成立的那一半保留** —— runner 装在开发本机，严格说不算第二个执行点，hosted runner 仍被账单挡着。⚠️ 反向的误导同样有害：按旧文案去「别看 Actions」会漏掉现在真实存在的第二个信号源。同节里另一条「`.docs-venv` 未被 `.gitignore` 忽略」**也已修**（现已忽略），标注结案。另把两个决定写进文档：`docs-pages.yml` **维持暂不公开发布**（不启用 Pages）；`benchmark` **保持手动、不挂进 nightly**（schedule 实际触发在本地 18:18–18:38，忙时负载撞固定 QPS 门槛会给夜跑埋偶发红灯）。
### Added
- 教程 `docs/examples/bookmarks-tutorial` 的 ch1 / ch2 / ch3 / ch6，`_recovery` 兜底中间件现在打印异常详情（`except e:` + `String(e)`，与框架自带的 `src/nova/middlewares/recovery.mojo` 同法），不再只打印一句固定文案——此前排查教程失败时看不到真正的异常是什么。

- **自托管 runner 保活 cron（`docs/ci.md` 第三节新增「保活」小节）**：前台 `nohup ./run.sh` 停了不会自己回来，而这件事**不会让 push 变红** —— 只有 `gh run list` 看得出夜跑断了（与第一节那种沉默失败同类）。现已加一条每 10 分钟的 cron：`pgrep -f 'Runner[.]Listener'` 没在跑就重新拉起，覆盖重启与崩溃两种情况（不写 `@reboot`，避免开机时两条同时触发、互相抢着启动）。⚠️ 模式必须写成字符类 `Runner[.]Listener`：写成 `Runner.Listener` 会匹配到 cron 自己的 `sh -c`，判定恒为「已在跑」⇒ 保活**永不触发**（已做 A/B 实跑对照：错写法匹配到 `sh -c pgrep -af 'Runner.Listener'` 自身）。实测：杀掉进程后 GitHub 侧转为 `offline`，**5.5 分钟**后被 cron 拉起并 `√ Connected to GitHub`。
### Changed
- `.gitignore` 忽略 `.docs-venv/`：该目录由 CI `docs-build` 与本地 docs 构建生成，此前未被忽略，每次 `git add` 都要手动绕开。
- **CI 第一次完整跑绿（run 37875138677）**：8 个 job 中 6 success、2 skipped（`downstream-verify` 仅 nightly/manual、`benchmark` 仅 manual）；`Compile gate` 七步全绿，含最慢的 `Zero-deprecation-warning gate`。**门禁闭环至此已被证明** —— `docs/ci.md` 里「本仓库的门禁尚未被任何一次成功的 CI 运行证明过」这句已作废并改写。⚠️ 仍未被任何一次运行覆盖的只剩 `downstream-verify` 与 `benchmark` 两个 job：它们只在 `schedule` / `workflow_dispatch` 下执行，push 触发的 run 里**必然** skipped，而 **skipped 不等于它们是对的**；想验它们用 `gh workflow run ci.yml`。 同一天后续 run **37894874333** 里 **8 个 job 全部 success** —— 第一次 8 个 job 都被执行且通过、一次 skipped 都没有。
- `docs/ci.md` 第六节「尚未验证的部分」已不成立：`vars.CI_RUNNER` 于 2026-10-09 **实跑验证可用**（run 37816868292 —— Compile gate / Docs build gate / Downstream package verify 三个 job 的 `runner_name` 均为 `nova-ci-1`，即 `runs-on` 里可以用 `vars` context）。该节改写为「已经验证的 / 仍然没验证的」，并明确区分：**验证的是 job 能起来，不是 job 会过** —— 至今仍无一次完整跑绿（首次真跑两个 job 在 `Set up job` 失败于网络 `SocketException`，Docs build 卡下载 20 分钟以上）。第一节同步更新：自托管 runner 已就位，但 hosted runner 仍因账单被拒，自托管只是绕开计费分钟。第三节补两个实测坑：`~/actions-runner` 已被 nostos 项目的 runner `nostos-dev` 占用（照旧命令装会**覆盖掉它**，且 `config.sh` 不拦），以及 GitHub release 单连接下载仅 26 KB/s（16 路 `curl --range` 分段并行可到 ~500 KB/s）。另补：`sudo ./svc.sh install` 要密码时改用 `nohup ./run.sh`（普通用户运行，符合第五节安全要求），代价是开机不自启。

### Fixed

- **10 条非弃用编译告警清零**（`src` 5 条 + `tests` 5 条）。零警告门禁只扫 `deprecat`，这些告警一直没被看见：
  - `cache/types.mojo`（3 处）、`orm/relationships.mojo`（2 处）的 `^` 后缀落在一个**已经是 owned 右值**的调用
    结果上（`return self._local.live_keys()^`、`return _group_by_fk(rows)^`），编译器明说 transfer 没有作用 ——
    删掉，语义不变。
  - `tests/test_multiworker.mojo` 的 `_stop()`、`tests/test_async_orm.mojo` 的 `eng.close()` 都包了
    `try: … except: pass`，而两处调用的签名里**没有 `raises`** ⇒ except 分支永远走不到（编译器原话：try body
    doesn't raise an exception）。这种兜底比不兜更坏 —— 它让人以为关闭/回收失败已经被处理了。已改为直接调用。
  - `tests/test_agent_toolkit.mojo` / `test_mcp_oauth.mojo` / `test_multiworker.mojo` 三处 `var x = <初始值>`
    在 try / except 两条分支里都被覆盖 ⇒ 改为声明不初始化（如 `var leaked: Bool`），否则编译器报「赋值未使用」。
- **docstring 告警与文档失配全部清零（43 条）**，`mojo precompile nova` 与 139 个测试文件的全量编译
  现在都是 **0 warning**：
  - tests 32 条风格告警：摘要以标识符开头 19 条 ⇒ 标识符包反引号（反引号算「非字母字符」，能过编译器的
    summary 规则）；摘要以中文句号 `。` 结尾 13 条 ⇒ 换 ASCII 句号 —— 编译器只认 `.` `!` `?` 反引号。
  - src 11 条里藏着三处**文档与签名失配**的真问题：`app.any` 路由的 `python_free` 参数从未写进 Args；
    `McpClient.__init__` 的 Args 顺序与签名相反（`retry` 文档在第 4 位、签名在第 5 位，编译器逐条点名）；
    `schema_json_fragment` 把 comptime 参数 `T` 写在 `Args:` 下（应为 `Parameters:`，`orm/pg/_ffi.mojo`
    已有先例）。另有 `http/client.mojo` 一处 no-op `^`（只在 precompile 现形，测试编译不触发）。
  - 顺带一条实证：反引号能过「首字符须大写或非字母」的检查，但**只包标识符不够时编译器看的是第一个
    字母**——第一轮脚本漏写 12 处，重编立刻现形。

## [5.0.2] - 2026-12-08 — 出站 HTTP/1.1 客户端的协议正确性收口

> **范围说明（发布决策，2026-12-08）**：本节逐条列出 404–410 轮的协议修复。
> 版本从当前 `main` 打包，因此包内也含 5.0.1 之后累积的全部提交（详见仍保留的
> `[Unreleased]` 段）；这批提交已在此前开发过程中同步到源码树，本次是首次以版本
> 形式固化。版本号按用户决策取 PATCH，不逐条重述其余内容。

### Fixed

- **池路径补重定向跟随**（404 轮）：`KeepAliveConn` 路径此前不跟随 3xx —— 非池路径
  跟随、池路径停在重定向响应上，同一段代码两种行为。现在池路径按同一策略跟随，
  方法/状态改写与体语义复用既有的重定向逻辑。
- **响应 `gzip` 透明解压**（405 轮）：`Content-Encoding: gzip` 的响应体此前原样返回，
  调用方拿到压缩字节却看不到编码标记的含义。`_maybe_inflate` 在 `request()` 与
  `request_pooled()` 出口统一解压，并把 `Content-Encoding` 改 `identity`、
  `Content-Length` 改为解压后长度。
- **`deflate` / `brotli` 透明解压**（406 轮）：同一出口补 zlib-wrapped deflate 与 br
  两编码，未知编码仍原样放行；`mutate.py` 固定 `CONDA_PREFIX`，消除 flare 内置
  brotli 在 anaconda base 下的 dlopen 假红。
- **1xx / 204 / 304 无体判定**（407 轮）：这些状态按 RFC 9110 永无响应体，即使带着
  `Content-Length`。此前会按长度等待/读体导致挂起；现在 `_status_forbids_body` 在
  头块即停，体提取对越界 `Content-Length` 做钳制。
- **重复响应头全部保留**（408 轮）：头解析从 `set` 改为 `append`，多个 `Set-Cookie`
  不再互相覆盖；`get` 仍返首值，`get_all` 可取全部。
- **1xx 中间响应跳过**（409 轮）：`100 Continue` / `103 Early Hints` 此前被当最终响应
  返回，真 200 滞留在连接里使后续请求全部错位。现在按头块丢弃中间响应并保留同
  TCP 分段中的余量字节；`101 Switching Protocols` 作为终结交换返回且永不回池。
- **全量测试红与发布前旧语法清欠**（410 轮）：还原误提交为源码的 mutant 形态
  （GraphQL `_validate_input` 的 `>=` → `>`），补齐 agent-toolkit 测试工作区缺失的
  静态文件并清理残留的测试服务器；全量测试纳入 `gates.sh --full`；清掉 402 轮
  遗留的 Mojo 旧语法手写 `__moveinit__(owned ...)` 与 20+ 条无效转移/中文句号
  docstring 告警，`mojo precompile` 与零警告门禁恢复通过。

### Docs / Process

- 变异测试台账新增 404–410 段：每个修复都注册了 curated mutant 并验证转红；
  auto 行号随源码漂移重定位，完整性校验与白名单审计全程 0 stale。
- 发布前门禁：`gates.sh --full` 13 道全过，全量 268 OK / 0 FAIL；教程无破坏性
  变更，本 PATCH 不触发教程复核。

## [5.0.0] - 2026-10-08 — 缓存条目搬离 Python，以及一场全站的 Python 接触面清零

> 判定为 MAJOR 的依据是项目自己在 1.0 写下的承诺：不兼容变更只在 MAJOR 引入，冻结面以 `nova` 顶层导出面为准 —— 而 `ResponseCache` 正在那份导出面里。（影响面其实很小：删掉的方法在仓库内只有测试用，变类型的那个成员至今零调用点 —— 但「影响小」不是「没破坏」，层级按承诺走。）

### Breaking Changes

- **`ResponseCache.get()` 删除**（原返回 Python dict 或 None），读缓存改用 `lookup()` —— 纯 Mojo，返回 `Optional[CacheEntryData]`；`CacheEntryData` 随之成为导出类型。它是「这个类型还要碰 CPython」的**唯一**理由，也是缓存中间件无法承诺 `python_free` 的最后一处。
  - **迁移**：`store.get(k)` 判 None ⇒ `store.lookup(k)` 的真假；`store.get(k)["etag"]` ⇒ `store.lookup(k).value().etag`（另有 `body` / `status` / `content_type` / `ttl_s`）。
  - **迁移**：`lookup()` 与 `set()` 一样是 `mut` 方法（命中会刷新「最近用过」的顺序）⇒ 需要一个**具名变量**，`ResponseCache().lookup(k)` 这种对临时值的调用不合法。
  - **不受影响**：`RedisResponseCache.get()` 原样保留 —— 跨进程取条目本来就要碰 Python。
- **导出类型 `CacheEntry` 删除**：它至今零调用点（`is_expired()` 从没被调用过），又和真正的条目类型 `CacheEntryData` 只差一个后缀 —— 两个名字并排摆着，正是 `docs/cache.md` 多年来警告的「别照着类型名字推断后端在做什么」。
  - **迁移**：无代码可迁（零调用点）。若你确实持有它 —— 改用 `CacheEntryData`，也就是 `lookup()` 返回的那个。
  - **背景**：它那个 `cached_at` 也随条目换载体由 `Float64`（秒）变成了 `Int`（纳秒），类型既已删，此条仅作记录。
- **深度迁移**：[迁移指南 5.0.0](docs/migration-guide.md)。

### Changed

- **`gateway` 每请求的 Python 接触面收窄**：`_req_to_python_dict`（WSGI/ASGI 每请求必走）里 8 处
  `Python.evaluate` 全部消掉 —— dict / list 改用 `Python.dict` / `Python.list` 与 `__setitem__` / `append`
  直调；`body` 由 C API `PyBytes_FromStringAndSize` 一次成型（原先是 `bytearray()` + 逐字节 `append`
  再 `bytes()`：每个字节一次跨界，还附带两处 evaluate）。
  实测（256 B body + 3 header，三个二进制**交替 6 轮、6/6 同向**）：**194 µs → 106 µs → 4.5 µs / 调用**
  （原始 → 只改 dict/list 那一批 → 再把 body 改成 O(1)），最后这一步是决定性的一环。
  挑目标用的是「归属函数」而不是文件计数：同文件里 `__init__` / 注册 / DDL 那些 evaluate 每进程只跑一次，
  把它们搬进一个文件只会让调用方计数归零，真实跨界一次没少。
  - ⚠️ **`external_call` 的返回类型必须与既有声明一致**：`PyBytes_FromStringAndSize` 在
    `orm/sqlite_ffi.mojo` 已用 `UInt64` 声明过，这里写成 `PythonObject` 会编译失败
    （`existing function with conflicting signature`）—— 而且**只在某些编译单元失败**：单独编
    gateway 通过，一编测试就红。所以统一取 `UInt64` 地址，再用 `PyDict_SetItemString` 放进 dict。
  - 引入 `std.ffi` 到 `gateway.mojo` 前担心的 mmap 符号冲突，**实测没有触发**：`gateway` +
    `CacheMiddleware` 实例 + `app.run()` 的场景编译通过（此前只在 CHANGELOG 里记为「风险待评估」）。
  - **响应体一侧同一轮也收掉了**：`gateway` 里那份 `_py_bytes_to_list` 其实是
    `http/streaming.mojo` 同名函数的**重复实现**，而且还是逐字节写法 —— 已删除，改用后者。
    实测（256 B，**新旧二进制交替 6 轮、6/6 同向**）**65 µs → 0.5 µs / 调用**。
    `gateway.mojo` 的 `Python.evaluate` 至此 **10 → 0**，基线上限同步收紧到 0。
  - ⚠️ 给它补 `bytearray` 支持时踩到两点（Python 3.14 特有）：① 库里**没有导出**
    `PyByteArray_AsStringAndSize`（只有 `PyByteArray_AsString` 与 `PyByteArray_Size` 两个，故两次调用）；
    ② `PyByteArray_AsString` **不做类型检查** —— 对 `str` / `bytes` 同样返回非 NULL 的**垃圾指针**，
    用「返回非空」判断会直接崩，必须先问类型。
  - ⚠️ 类型判断最终没用 C API `PyObject_IsInstance`：它在 `std/ffi/__init__.mojo` 已声明过，重复声明
    同样 `conflicting signature` ⇒ 改用 Python 层的 `isinstance`。
    **这是同一类坑第二次踩到** —— 引 C API 前先确认 `std.ffi` 有没有已声明的同名符号，且验证必须编到
    会拉进它的那个单元（单独编模块不红：第一次是编测试才红，这次是 zero_warning 编全部测试才红）。
- **`StreamChunk.from_openai_chunk` 每帧的 Python 接触面收窄**：这是给调用方解析 OpenAI SSE 帧的公开
  API（仓库内部没有调用点，**每收到一帧由调用方的循环走一次**），原先 7 处 `Python.evaluate`
  每次都现编译一段源码（编译比调用贵约 209 倍）⇒ 单帧一度要 ~75 µs。现在类型判断走 Python 层的
  `isinstance`、`len` 走 `__len__` 直调、`str()` 换成直接 `String(...)`，全部消掉。
  实测（两种真实帧形状，新旧二进制**交替 6 轮、6/6 同向**）：**75 µs → 4 µs / 帧**（带内容的帧）、
  **62 µs → 3.3 µs**（只有 role 的帧）。
  - ⚠️ `'content' in d` 没有走 C API `PyDict_Contains`（虽然它在 `a2a` / `graphql` / `mcp` 里各有一份现成
    的同名 helper）：那样要给 `llm/types.mojo` 引入 `std.ffi`，而 `std.ffi` 与 `trace`/`cache` 里的
    `external_call["mmap"]` 有**尚未修复**的符号冲突，不想新增一条通往它的依赖边 —— 让 llm 依赖
    `observability/trace` 同样会踩。改用一个 `Ellipsis` 哨兵当 `get` 的默认值：`delta["content"]` 只可能
    是 `str` 或 `null`，不可能等于 `Ellipsis`，所以一次 `==` 就区分了「键不存在」与「键存在但为空」。
    这两者必须分开，否则 `content: ""` 的真实帧会被当成流结束丢掉。
  - 等价性**没有只靠自己的测试**：新增的 `test_stream_chunk_parse_null_content` 先在 **HEAD 旧实现**上
    跑（17/17 绿），再在新实现上跑（17/17 绿）—— 哨兵换掉了 `'content' in d` 的**机制**，两种机制在这
    条边界上都得同答案才作数。
  - 同文件剩下两处顺手收掉（`ChatResponse.from_openai` 的 `isinstance`、`Message.to_dict` 的
    `json.loads`）：`llm/types.mojo` 至此 **9 → 0 处**，基线上限同步收紧到 0（棘轮 367 → 358）。
  - ℹ️ 顺带发现：`gate-hotpath` 数的是**字面出现次数**，**注释里提到 `Python.evaluate` 一样被计数** ——
    仓库里已有 6 处这样的注释（含上一轮 gateway 那两条），基数里躺着这些噪声；新注释一律不再写字面串。
- **SSE 每帧的用量 / 文本提取改走纯 Mojo**：`llm/provider/sse.mojo` 里 `_extract_openai_usage`、
  `_extract_anthropic_usage`（开了 `want_usage` 时**每帧**一次）和 `_text_of`（Anthropic 的
  `content_block_delta` **每帧必走**）原本各自编译一段嵌套 lambda 再交给 Python 的 `json.loads`：
  实测**单帧 77~107 µs**。现在用 nova 自己的 `json`（`loads` + `Value`）解析并直接取值，**完全不过 Python**。
  实测（4 种真实帧形状，新旧二进制**交替 6 轮、6/6 同向**）：OpenAI 用量帧 **77 µs → 3.2 µs**、
  OpenAI 内容帧 **77 µs → 1.2 µs**、Anthropic `message_start` **105 µs → 2.0 µs**、
  Anthropic `content_block_delta` **106 µs → 3 ns**。
  - ⚠️ 最后一行不是「同一件事做得更快」。旧实现对**每个**内容帧都要先编译 lambda、跑一遍
    `json.loads`、最后才回答「这帧没有用量」；新版先看事件名，不相干就返回 —— 收益来自**不再做那件事**，
    而不是干活更快。同理带用量的帧，原来还要再编译一次 `lambda d: int(len(d) > 0)` 才能问出
    「这帧有没有用量」，那一问现在是一个结构体里的 Bool。
  - 返回值从「Python dict」换成 struct `_FrameUsage`（`present` / `model` / `prompt` / `completion`）。
    这些函数都**不在** `provider/__init__.mojo` 的导出面（那里导出的是 `_parse_*` 与 `_tool_acc_*`），
    所以这是内部表示的替换，不是接口变更。
  - `_usage_wire` 顺带改掉（原来是又一次 lambda + `json.dumps`）：那里本来就有 `_json_escape`，
    JSON 手拼即可，并复用了 `_str_to_bytes` 取代一段手写的字节拷贝循环。
    ⚠️ 输出由此从 Python `json.dumps` 的默认格式（`", "` / `": "` 带空格）变成**紧凑型**（无空格），
    与同文件的 `_delta_wire` 一致。对 `JSON.parse` 的消费者无差异；做**子串匹配**的消费者会看到空白变化。
  - ⬜ `_tool_acc_*` 那 3 处**留着没动**：它们在导出面（改签名即破坏性），且要逐字复刻
    `ensure_ascii=False, separators=(',',':')` 的输出，风险明显高于收益 —— 只有 tool-call 流才每帧走。
  - 这三个函数此前**零直接覆盖**（`test_llm_anthropic` 走的是非流式路径，`from_openai_chunk` 那批测试
    也碰不到它们），所以补了 3 个单元测试，并做了变异验证：`present` 反转、取值字段取错
    ⇒ 3 个新测试**全部变红**，恢复后 20/20 绿。
  - 端到端的等价保障是 `test_agent`（20/20）：它起 mock SSE server、`run_stream` 每轮用量 12/6，
    汇总断言 24/12 —— 用量汇总路径没被这次替换改动。
  - `llm/provider/sse.mojo` 至此 **9 → 3 处**，基线上限同步收紧；棘轮 358 → 352。
- **`/agent/stream` 与 `/agent/events` 的每帧 SSE 读取收窄**：起点是 `agent_stream_handler`（7 处
  `Python.evaluate`），但**先问它属于哪条路径**就发现这 7 处全是**每请求一次**的 setup / teardown
  （建 subscriber、收尾写 done / error 帧、置 closed）—— **没有一处落在每帧路径**；每帧真正执行的是它交给
  `run_stream` 的那个 Python 闭包，而闭包体本身是普通 Python 调用，不再编译。
  顺这条边往下，**每帧的编译在 `AgentEventSource.next()`**：它同时服务 `/agent/stream` 和 `/agent/events`，
  每取一帧（以及每次 keep-alive）都要编译 3 段 lambda。改成 `dict.get` + `__len__` + `pop(0)` 直调后，
  实测（两种路径、新旧二进制**交替 6 轮、6/6 同向**）：**有帧可取 33.5 µs → 3.0 µs**（~11×）、
  **空队列 keep-alive 36.2 µs → 0.8 µs**（~45×）。
  - 后者才是被走得更频繁的一条：队列空着的时候 reactor **每个 writable edge 都要问一次**，而旧实现为了
    「队列是空的」这个答案付了 36 µs。⇒ 又一次印证：**先问这次调用有没有必要发生**，别只问怎样让它更快。
  - handler 那 7 处里 **6 处**有 Python 层等价物（`__setitem__` / `__getitem__` + `append`，帧文本改成
    Mojo 侧拼接），一并换掉；**留下 1 处**：`on_delta` 必须是 Python callable（`run_stream` 的签名如此），
    builtins 里没有能构造这个闭包的东西 —— 它每请求编译一次，不在每帧路径上。
  - 顺手把 `__deinit__` 里 refcount 探测的 `__import__('sys')` 换成 `import_module`。
  - 等价性：`AgentEventSource` 的四条分支（keep-alive / 取帧 / 取完再 keep-alive / closed 排空 + cancel）
    **本来就有** `test_agent_event_source` 覆盖（改前绿、改后绿）；handler 的异常分支（`event: error`）
    **此前没有覆盖**（端到端只测了成功路径）⇒ 补 `test_agent_http_stream_error`（LLM 指向会拒绝连接的端口）。
  - 变异验证：error 帧前缀改错 ⇒ 新测试**红**；取帧阈值改成 `n > 1` ⇒ `test_agent_hitl` **红**；恢复后全绿。
    ⚠️ 另一发变异（把 `closed` 的默认值反转）**没被抓到** —— 两个 handler 都显式写了这个键，默认值不可达，
    属于**等价变异**，不是测试缺口。
  - `agent/http.mojo` **8 → 2**、`agent/http_events.mojo` **19 → 14**，基线上限同步收紧；棘轮 **352 → 341**。
- **`agent/http_events.mojo` 归零（14 → 0）**：这一批**没有一处是每帧的**（`_emit_frame` 的锁、`_build_frame`、
  `_sse_register` / `_sse_close`、`agent_events_handler` 都是**每事件或每连接一次**），所以收益不在延迟数字上，
  而在于这个文件不再有任何一处现编译 —— 上一轮清掉的是每帧那一处，这一轮把剩下的清完。
  - 锁的 acquire / release、`__setitem__`、queue 的 `extend` 改直调；identity 判断（`a is b`）改
    `builtins.id()` 比较（同 `trace/store.mojo` 的既有写法）；`conn is None` 直接用本文件已有的 `_is_none`。
  - ⚠️ **`_build_frame` 差点改错，而测试抓不到**：旧 lambda 外层还有一层 `if v is not None` ⇒ 空字段是
    **键缺失**，不是 `null`。第一版写成了 `null`，6 个既有测试**全绿** —— 对 JSON 解析和 `find()` 式断言
    这两者无法区分，只有逐字节比较整个 payload 的客户端才看得出 ⇒ 已改回「空则省略键」。
  - 对照实验：把旧实现原样复制出来与新实现在 6 组输入上比对（全填 / 只有必填 / Unicode / 含引号、反斜杠、
    换行、制表符 / 只有 tool / 只有 error）⇒ **逐字节相同**。
  - 棘轮 **341 → 327**。
- **已测量但否决：`on_delta` 改成 Mojo 闭包**。它每帧跑一次（把 delta 格式化成 SSE 帧并 append），是这一带
  剩下的最后一处每帧 Python 接触，看起来正是该改的对象 —— 但实测 6 轮中位数：Python 闭包 **222 ns/delta**，
  Mojo 直译（同样无条件 `replace`）**215–290 ns ⇒ 零收益**，只有「delta 里没有换行就跳过 `replace`」才降到
  132 ns，也就是**最多省 ~90 ns/帧**（约每帧总成本的 3%）。
  - 代价却跨了模块：`on_delta` 一路传进 `ChatRequest`（**导出类型，字段是 `PythonObject`**），要 Mojo 化就得
    给它加闭包字段，并让 `provider` 的流式循环分两条路径走。收益 3%、风险不对称 ⇒ **不做**。
  - 原因留档：Python 侧 `str.replace`（无匹配时返回原对象、不复制）与 `list.append` 都是 C 实现；Mojo 侧
    `String.replace` + `List.append` **每帧各一次堆分配** —— 省下的那次跨界被分配吃掉了。
    **「去掉 Python」本身不构成收益，先量它。**
- **MCP SSE 的每帧读取收窄（`mcp/session.mojo` 23 → 18）**：`McpEventSource.next()` 与上一轮改掉的
  `AgentEventSource.next()` **完全同构**（同样的 `get` / `len` / `pop(0)` / `closed` 四连），却一直没被动 ——
  它是在盘点剩余量、按「归属函数」重新扫一遍时才浮出来的：每帧（以及每次 keep-alive）编译 4 段 lambda。
  实测（新旧二进制**交替 6 轮、6/6 同向**）：**有帧可取 35.8 µs → 2.9 µs**（~12×）、
  **空队列 keep-alive 37.1 µs → 0.77 µs**（~48×）。
  - 变异验证：取帧阈值改成 `n > 1` ⇒ `test_mcp_sse` **红**；恢复后 14/14 绿（另有 `test_mcp` 28/28）。
  - 棘轮 **327 → 322**。
- **健康检查端点收窄（`observability/health.mojo` 18 → 10）**：readiness 是被频繁探测的端点，而
  `_ready_payload` **每个 check** 都要编译 4 段 lambda（是否 tuple、取 detail、取 bool），支撑它的
  `_health_store` / `_checks` 又各带几处 —— 3 个 check 时**一次 readiness 约 160 µs**。
  换成 `builtins` 的 `isinstance` / `str` / `bool` / `hasattr` / `setattr` / `getattr`，加上 `keys` /
  `__len__` / `__contains__` / `__getitem__` 直调后：**~160 µs → ~27 µs**（**~5.9×**，新旧二进制交替 6 轮、
  6/6 同向）。
  - 变异验证：把 `isinstance(r, tuple)` 换成 `list` ⇒ `test_observability` **红**（"tuple false → unready"），
    即 tuple 形态的 check 本来就有覆盖。
- **GraphQL 解析收窄（`graphql/parser.mojo` 14 → 0）**：14 处里 **12 处只是在「返回 None」**
  （`lambda: None` 现编译一段只为造一个 `None`），另有 2 处 `list(a) + list(b)`。前者一律换成直接构造，
  后者换 `__add__` ⇒ 该文件代码里不再有任何一处现编译。
  - ⚠️ **但只拿到 ~1.27×（~124 µs → ~98 µs / 查询）**：剩下的成本**不在编译**，而在 AST 本身是用 Python
    dict / list 表示的 —— 一个查询要造出成百上千个 Python 对象。要再降就得把 AST 换成 Mojo struct，
    那是重写 parser，不是替换调用。⇒ 又一次印证：**先问这次调用有没有必要发生，再问它快不快**；
    这里「必要」的那一层已经清完，剩下的不是 compile 问题。
  - 变更依据：`PythonObject(None)` 已验证**确为** Python 的 `None`（`is None` 为 1、`type(...)` 是
    `NoneType`），不是「看起来像」。
  - 变异验证：丢掉 trailing directives ⇒ `test_graphql` **红**。
  - 顺手把本文件注释里那一处字面写法改掉。（**更正**：`hotpath_evaluate_gate.sh` 的计数**跳过整行
    `#` 注释与 `"""` docstring**，只数代码与**行尾**注释 ⇒ 那处并未虚增基数；改它是因为写法误导。）
    ⇒ 口径更正：`hotpath_evaluate_gate.sh` 计数时**跳过整行注释与 docstring**（只数代码与行尾注释），且
    `logger.mojo` 在脚本里是**硬零文件** —— 它的上限 0 不是「棘轮压到 0」，改不掉也不该改。
- **「只为造一个常量」的编译：清掉 28 处**：上一轮的清点是 6 处，这次按**形式**（无参 lambda）重新扫出
  **29 处** —— `lambda: None` 16、`lambda: dict()` 5、`lambda: {}` 5、`dict(poll_ms=…)` 1、`dict` 旁一处
  `hasattr` 1，另 `lambda: id(None)` 1 处因语义特殊单独处理。教训：**按记忆点数会漏，按形式扫**。
  - 两处真有收益（同一二进制里新旧写法交错各 300 次 × 3 轮）：
    - `_tool_acc_new`（每条带 `tool_calls` 的 SSE 流一次）：**~410 µs → ~67 ns**。
    - `_gql_http_cfg`（每次 GraphQL-over-HTTP 请求）：**~26 µs → ~4.3 µs**。
    - `broker._build_envelope` / `history._build_record` 同理处在每消息/每记录路径，未单独立 bench。
  - ⚠️ **其余绝大多数收益为零**：它们落在 `__init__` / `stop()` / `disable_*()` / 注册任务时，每进程最多跑
    几次。清掉它们不是为性能，是因为那段代码看着像「这里有一段 Python 逻辑」，其实只是造个空字典。
  - `sqlite_ffi` 的 `id(None)` 换成 `builtins.id(PythonObject(None))` —— 取的是 None 单例地址，语义不变。
  - 变异验证：`_tool_acc_new` 改返回 `list` ⇒ `test_agent` **19/20 红**（覆盖在这一个测试上；
    `test_llm_provider` / `test_llm_extra` 的探针走不到这条路径）。
  - 门禁变异：在 `tasks/history.mojo`（上限 0）注入一处 ⇒ **FAIL 并指明文件与数字**，恢复后 PASS。
  - 棘轮 **297 → 268**；受影响文件的上限按门禁自己的口径重算收紧（`tasks/history` 20→16、
    `tasks/broker` 4→1、`orm/sqlite_ffi` 20→16 等）。
- **MCP 服务端会话路径收窄（`mcp/session.mojo` 18 → 0）**：这个文件是「每连接 / 每通知 / 每轮询」三条
  路径的汇合点 —— 建一个 SSE 订阅者、广播一条 server→client 通知、轮询一次 sampling 结果，各自都要现
  编译若干段 lambda。全部换成 Python 层直调（`__setitem__` / `append` / `get` / `pop` / `setdefault` /
  `__len__` / `__getitem__`）后，实测（新旧二进制**交替 6 轮、6/6 同向**）：
  - 建立一条 SSE 连接：**~142 µs → ~3.4 µs**
  - 广播一条通知：**~123 µs → ~5.6 µs**
  - 轮询一次 sampling 结果（走的是「客户端还没回答」那条分支）：**~40 µs → ~2.0 µs**
  - 处理一个 POST 回来的响应帧：**~44 µs → ~3.1 µs**（剩下的几乎全是 `loads` / `dumps`）
  - ⚠️ **`PythonObject.copy()` 不是 Python 的 `list.copy()`**：它是 Mojo `Copyable` 的拷贝，拿到的是
    指向**同一个** list 的另一个句柄 —— 照原样写「先 `copy()` 一份快照、再原地删」等于没复制，第二次按
    下标访问就 `list index out of range`（`test_notify_prunes_closed` 抓到）。改成**倒序原地剪枝**：
    只有被删下标**之上**的元素会移动，倒着走就不会踩空。（`sub.copy()` 那类写法同理取到同一对象 —— 现有
    代码正好要这个语义，未动。）
  - 「键在不在」用哨兵 + 一次 `==` 替掉 `int(k in d)`：轮询那处用 `builtins.Ellipsis`（结果值只会是
    JSON 字符串，`Ellipsis` 绝不可能是真值）；订阅者池那处直接用 `None`，因为池子只有本函数写、只可能
    是 list。
  - 变异验证三条各自精准转红：剪枝条件反转 ⇒ 4 条广播相关测试红；轮询永远走「未命中」 ⇒
    `test_sampling_poll_via_response_frame` 红；订阅者池的存在判断反转 ⇒ 12 条红。
  - 棘轮 **268 → 250**；`mcp/session.mojo` 的上限同步收紧到 0。零警告 PASS。
- ⚠️ **钉住一条已知缺口：出站 HTTP 的池化 transport 目前并不复用连接**（文档承诺没做到 ⇒ PATCH）。
  - `request_pooled` 那条断言原本是「第二次调用复用第一次开的连接」，它**从未成立**：直接用 flare 0.3.1 的
    `with_pool()` 裸测（nova 不在调用链里），每次 `send` 都开一条新连接 —— 显式 `Connection: keep-alive`、
    读完响应 body、给 `with_pool()` 传池大小，三种都试过，都不复用。mock 服务端无责：Python 客户端对它
    能复用（1 / 2 / 3）。
  - ⇒ 这条断言**故意反过来**：钉住当前实测到的 `1`，而不是期望的 `>= 2`。上游一旦开始复用，它会**先红**，
    届时把断言翻回 `>= 2` 并同步 `PooledTransport` 的 docstring（写在断言消息里了）。
  - `PooledTransport` 的 docstring 不再声称「keep-alive 池省掉握手」：它今天买到的是 transport 这条缝
    （同一个 client、同一组 client 级设置），**不是**省下来的握手。MCP 的 `use_pool=True` 同理。
  - 变异验证：把哨兵值改成 99 ⇒ 红，消息写明期望值与翻转方式。全量由此回到 **131 passed / 0 failed**
    （此前本机是 130/1）。
- **5.0.0 的破坏面在 README 提前预告**：`### Breaking Changes` 块此前只存在于 CHANGELOG 与迁移指南 ——
  而 README 是升级者看仓库的第一入口，那里一个字都没有。已在「版本与兼容性承诺」章节补上：明确**下一个版本
  是 5.0.0（未发布），不是 4.2.0**，逐条列出删 `ResponseCache.get()`（改用 `lookup()`；⚠️ 它是 `mut` 方法，
  需要具名变量）与删 `CacheEntry`，并写明 `RedisResponseCache.get()` 不受影响。
  判定理由一并写进 README：影响面确实很小（`get()` 仓库内只有测试用、`CacheEntry` 零调用点），
  但**冻结面的形状变了** ⇒ 按 1.0.0 起自己写下的承诺就只能走 MAJOR，不因为「用的人少」降 MINOR。
- **CI 的 runner 改为可切换**：`ci.yml`（8 个 job）与 `docs-pages.yml`（1 个）的 `runs-on` 由固定的
  `ubuntu-latest` 改为 `${{ vars.CI_RUNNER || 'ubuntu-latest' }}` —— **不设 `CI_RUNNER` 时行为与改动前完全一致**，
  设了才走自托管。起因是查实的一件事：截至 2026-09-29 本仓库每一个 job 都是 `0s` / `not started`，GitHub 给的
  失败原因是账号账单 / 支出限额（`...account payments have failed or your spending limit needs to be increased`），
  **不是配置问题** —— 于是棘轮门禁、零警告门禁、教程逐章 smoke、131 段测试这些**从未被第二个执行点验证过**。
  自托管 runner 不消耗 Actions 计费分钟，所以账单挡不住它，是当前唯一能立刻恢复绿灯的路。
  ⚠️ 该表达式**未经实跑验证**（写下它时 CI 因上述原因无法启动任何 job）；不生效时把
  `vars.CI_RUNNER || 'ubuntu-latest'` 换回固定标签即可。步骤见当时新增的 CI 文档，
  缺口本身记在 README 已知缺口第 14 条。
- **cache 中间件：每请求命中 99 µs → 1.0 µs（约 99×），并解锁 `python_free`（条目搬出 Python）**：这是换**载体**的一步 —— 上一项消掉的是"每请求编译 Python 源码"，这一项消掉的是"每请求碰 Python"本身。
  - 条目现在住在纯 Mojo 的 store 里（`nova/cache/store.mojo`）：**`mmap` 家里只存一个指针**，真正的条目是 Mojo 堆上的普通值（跟 `observability/trace/native.mojo` 的 span store 同一个手法，也是从那儿学的）。这样 `String` / `List[UInt8]` 想多长就多长 —— **没有 chunk allocator 要写，也没有响应体大小上限**。进程级共享靠固定地址，线程安全靠家里那个 `pthread_mutex_t`（`mmap` 零填充正好等于 `PTHREAD_MUTEX_INITIALIZER`），不再借 `threading.Lock`。
  - **两种住处按你定的保留**：`ResponseCache()` 仍然是实例自带（互相隔离），`_mem_cache()` 才走进程级共享。⚠️ 但**实现是双分支，不是两套**——本想用一个"取当前 store 指针"的方法统一，可 Mojo 里 `Pointer` 没有 `address_of`（`UnsafePointer` 已废弃、且与 `Pointer` 不同型），取不到字段地址 ⇒ 改成每个方法先判住处。副作用是好的：非共享实例**完全不付锁的代价**。
  - **`python_free` 只对内存后端承诺**：Redis 是跨进程说话，必然碰 Python ⇒ 它沉默（沉默不是承诺）。已钉进 `tests/test_python_free_lane.mojo` 的两个方向，**并做了变异验证**（把承诺临时撤回 ⇒ 断言当场红，证明它不是装饰）。
  - 实测：两版二进制**交替跑 6 轮，6/6 同向** —— **99 µs → 1.0 µs**；命中数均 2000/2000。注意这是**超线性的**：上一项把 100 降到 15.6 时还剩一处 `is None`，这一项去掉它之后，剩下的跨界也跟着便宜了（15.6 → 1.0 又是 15×）—— 别拿微基准外推"值不值得改"。
  - **兼容性（已按上面的 Breaking Changes 结清）**：请求路径改走新增的 `lookup()`（纯 Mojo，返回 `Optional[CacheEntryData]`），并已随 `CacheEntryData` 一起导出 —— `get()` 曾是「这个类型还要碰 CPython」的唯一理由，既然它不再需要存在，留着只是给 `python_free` 的承诺拖后腿，故在本次 MAJOR 删除（Redis 后端不受影响）。`CacheEntry` 这个零调用点的空壳类型一并删除（它和真正的条目类型 `CacheEntryData` 只差一个后缀，留着就是误导）。
  - 棘轮：新增 `cache/store.mojo` 已登记并**逐行复核**（无一行被抬高）；`cache/types.mojo` 18 → 2，合计 401 → 385。零警告 PASS；全量 **131/131**。

- **cache 中间件：每请求命中 100 µs → 15.6 µs（6.4×）—— 每请求编译的 Python 源码从 18 处降到 2 处**（行为等价，纯性能）：`ResponseCache` 的每个方法原先都在进入时编译一段 lambda —— 而中间件是**每请求新建**它的，所以这段编译每请求都重付一次 —— 实测一次命中 ~100 µs，大头就在这里。
  - 能改成方法调用形式的都改了：`__contains__` / `get` / `pop` / `__setitem__` / `__len__` / `clear`，以及 `import_module("builtins").list(...)` 代 `list(d.keys())`。时间基准从 `__import__('time').time()` 换成纯 Mojo 的 `core/clock.wall_clock_ns()`，miss 哨兵从 `evaluate("lambda: None")` 换成 `PythonObject(None)`。
  - **ETag 不再需要 `hashlib`**：改用纯 Mojo 的 `security/sha256.sha256_hex`。ETag 是线上契约（客户端拿 ``If-None-Match`` 比对），所以验证不是「测试通过」而是**与 `hashlib.sha256(b).hexdigest()` 逐字节相同** —— 探针跑了 5 个用例（空串 / 单字节 / 短串 / 长句 / ETag 形状），全部一致。
  - ⚠️ **踩到的坑值得单独说**：我顺手把「TTL ≤ 0」理解成「永不过期」，而原来的语义是 `(now - cached_at) > ttl` —— **负数 TTL 是「立即过期」**，测试正是靠 `ttl=-1.0` 来表达过期而不用真的 `sleep`。两个 TTL 用例当场红（`test_expired_entry_is_a_miss`、`test_purge_expired_reports_count`），其余 19 个绿。**这次又是测试把错误摁住的，不是我读代码读出来的**：跨语言重写时「我以为等价」不算证据。
  - 实测：两版二进制**交替跑 6 轮**（消除负载漂移），**6/6 同向** —— 每请求命中 **100 µs → 15.6 µs**；两版命中数都是 2000/2000（确认不是在测空跑）。
  - **还剩 2 处 evaluate，都不是漏改**：① `_cache_fn` 里的 `v is None` —— **Python 身份比较没有直调形态**（`Py_IsNone` 得用 `external_call`，那会让发布包在 JIT 物化时 `Symbols not found`，正是 4.1.1 修过的坑；dlopen 又要 41 µs/次，比 evaluate 还贵）⇒ 要消它得让 `get` 改成返回「带命中标记的结果」而不是「dict 或 None」，那属于换容器那一档改动；② Redis 后端的 `getattr`（非默认后端）。
  - **还不承诺 `python_free`**：容器本身仍是 Python dict + `threading.Lock`，只是不再编译源码。剩那 15.6 µs 里绝大部分就是这个 **载体**的钱，不是编译的钱 ⇒ 再降要换载体（下一步）。

- **六处 `datetime.now().isoformat()` 与一处 `uuid4()` 换成纯 Mojo（7 处，行为等价）**：`cache` 之外最容易捡的一批 —— 每处都是一次 lambda 编译换一个字符串。
  - ⚠️ **替身是 `core/datetime.now_local_isoformat_naive()`，不是 `now_utc_isoformat()`**：被替换的 Python 表达式给出的是**本地时间且无时区后缀**，而 `now_utc_isoformat()` 是 UTC 且带 `+00:00` —— 选错就静默改了语义（ORM profiler、DevTools、A2A、agent 四处记录的时间戳会整体偏一个时区）。这次先写了探针逐字符比对形状再动手（`YYYY-MM-DDTHH:MM:SS[.ffffff]`，无后缀，200 条全合规）。
  - 换掉的六处：`orm/engine.mojo` 的 profiler entry、`devtools/types.mojo` 三处（请求日志 / ORM 日志 / 时间线）、`a2a/types.mojo`、`agent/store.mojo`、`agent/http_pipeline.mojo`。`a2a` 里那个函数原本叫 `_py_now_iso` —— **现在不碰 Python 了，名字会骗人**，连带改名 `_now_iso`。
  - 实测：**14.61 → 0.53 µs/次（约 27×）**。
  - `http/sse_fanout.mojo` 的 worker 身份从 `uuid4().hex` 换成 `core/rand.random_hex(16)`（都是 16 字节的十六进制；两者背后都读 OS CSPRNG）。实测 **3.63 → 3.15 µs** ⇒ **几乎没收益**：`uuid4()` 本来就是 CPython 的 C 实现，不像 `evaluate` 那样要编译 lambda。留它是为了少一处跨界，不是为了快 —— 这里不夸大。
  - **没动的两处**：`llm/max_engine.mojo` 与 `tasks/scheduler.mojo` —— 它们出现在**注入给 Python 执行的代码块**里（那边本来就该说 Python）。
  - 验证：热路径棘轮 **407 → 401**（-6 处，与改动数吻合）；零警告门禁 PASS；全量 **131/131**。

- **trace：每 span 87 µs → 2.0 µs（约 44×）—— 住处从 Python 容器换成进程内 mmap，再把每 span 11 次映射降到 2 次**（行为等价，纯性能）：span 的一生每一步都要读改写两处状态，原先每处都是一次 Python 往返（GIL + 编译 lambda），一次 start+end 实测 **87 µs**。
  - **换住处**：Mojo 没有模块级可变全局，于是 `mmap` 固定地址 `0x200000000000`（`MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE`）当住处 —— 匿名映射零初始化正好是 `PTHREAD_MUTEX_INITIALIZER`，所以锁与槽位直接落在里面；每线程上下文走 pthread TLS key。Python 只在**导出时**出现一次（`_span_records_to_py`）。
  - **降次数**：每个公开操作都在入口 `mmap` 一次以确保住处存在，而一个 span 要过 **11 条**这样的链（start 5 + end 6）—— 11 × 444 ns ≈ 4.9 µs，与「6.8 µs 扣掉 id 生成」的余额吻合。住处访问拆出 `_unchecked` 变体（「住处已知存在」，**只在本模块内使用**：漏掉 `_arena()` 会段错误，所以不对外），其上合成 `native_start` / `native_finish` 两个操作，各付一次映射 ⇒ **6818 → 1996 ns**。`span.mojo` 因此只剩编排。
  - 实测：start+end **87 µs → 1 980 ns**；`hex_id(16)+hex_id(8)` 一并 1785 ns；全量 **131/131**，零警告 + 热路径棘轮双门禁 PASS。
  - 热路径棘轮基线补登 `trace/native.mojo`（重构新增的文件此前漏登记 ⇒ 门禁红）。复核过：`--update` 后**无一行被抬高**，18 个文件下降，新增登记只有这一条且为 0 处。

- **trace：`_arena()` 不再把「地址被别人占着」当成住处就绪**（行为修复）：`_arena()` 一直忽略 `mmap` 的返回值，而 `MAP_FIXED_NOREPLACE` 把「已映射（第二次起的常态）」与「地址被宿主的别的映射占着」都报成 `MAP_FAILED`；Mojo 无处记录发生过哪种 ⇒ 后一种被当成住处就绪直接用了 —— **每个 span 都写进宿主在那块地址上的内存**。这不是崩溃，是**静默破坏**。
  - 判据改成「地址上是什么」：自己建的写有 magic（`_MAGIC` 定义了却从没人写过，正好派上用场），别人的没有；认不出来时才用 `msync` 问一次 —— 它报告未映射返回 −1，而**不像读内存那样触发段错误**。认出之后记进 `_SLOT_VERIFIED` ⇒ **检查不进热路径**，常见情况只是两次内存读（实测 1996 → 1980 ns，噪声内）。
  - errno 那条路走不通：`__errno_location` 与标准库已有声明冲突（`failed to legalize 'pop.external_call'`，换 `UInt64` / `Int` 返回都一样）。社区解法（`modular/modular#3921`）用的是 `external_call[loc, UnsafePointer[C.int]]` 返回指针，而本版本 `external_call` 的返回类型必须 `RegisterPassable` ⇒ 指针被禁，该解法不适用。而 magic 反而多抓一种 errno 方案漏掉的情况：**「映射存在但不是我们的」**。
  - 验证（按规矩故意造坏输入）：先用 `mmap` 占住 `0x200000000000` 再开 span ⇒ 报错退出 exit 0，既不段错误也不静默写入。
  - **已知残留缺口**：地址彻底映射不了（如 ENOMEM）时快路径仍会读未映射地址 ⇒ 仍会崩。已评估接 `native/nova_native.c` 的方案：AOT 实测可行（990 ns 且缺口一并消失），但 `mojo run` 下 `external_call` 符号在 JIT 物化时才解析 ⇒ `Symbols not found`，而 JIT 是文档主推入口 ⇒ **不采纳**，已回退。缺口本身写进了 `_arena()` 的 docstring，没有假装解决。

- **其余模块：循环体内的 `Python.evaluate` 一并改直调（20 处，行为等价）**：第一批清完 agent 后，把扫描清单上剩下的循环体也清了 —— `gateway`（每请求 × header 数）、`worker`、`health._ready_payload`、`orm/migration` 与 `migration_scripts`、`relationships`、`otlp`。同样是 `l[i]` / `d[k]` / `__setitem__` / `o is None` 这类本可直调的操作；`gateway` 里顺带删掉 `_pget`（定义之后从未被调用过）。棘轮 433 → 413（当前数以 `pixi run gate-hotpath` 输出为准）。
  - **保留**的是没有等价直调形态的那些：`isinstance` / `str()` / `bool()` / `format(f, '.6f')` / `a is b` / 一次构造 `[a, b, c, d]`（拆成 4 次 `append` 反而更多接触）/ `tasks/types.mojo` 的大段源码块。它们不是漏改。
  - `migration_scripts` 里两处字符串处理改成 Mojo 字节切片与逐字节判数字（迁移文件名是 ASCII），行为不变。
  - **收益同样不在 QPS 上**：这些循环都不在 HTTP 请求主干（主干仍是 0 处）。清它们是为了消掉「一律 evaluate」的旧惯例。
  - 验证：全量 **131 passed / 0 failed**，零警告门禁 PASS。

- **agent 模块：循环体内的 `Python.evaluate` 改直调（24 处，行为等价）**：扫「循环体内的 evaluate」时发现，agent 这批（`session` / `pipeline` / `multi` / `http_events` / `engine_tools` / `tool` / `http_approval`）卡在**按数据规模循环的循环体里**：`estimate_tokens` 每条消息、`pipeline.run` 每步、`_emit_frame` 每个订阅者，都要重新编译一次 lambda 才取到一个元素。形态全是 `l[i]` / `d.get(k, '')` / `s['key']` / `append` 这类**本可直调**的操作 ⇒ 改 `__getitem__` / `get` / 直接 `.append()`，语义一字不变。
  - 三处**故意保留**：`int(a is b)`（Python 身份比较）、`[a, b, c, d]`（一次构造 —— 拆成 4 次 `append` 反而更多接触）、`int(o is None)`。它们没有等价的直调形态。
  - **收益不在 QPS 上**：这些循环不在 HTTP 请求主干里（主干仍是 0 处）。清它们是为了消掉「一律 evaluate」的旧惯例，顺带把棘轮往下压（当前数以 `pixi run gate-hotpath` 输出为准）。
  - 验证：9 个 agent 测试段全通过。

- **GraphQL tokenizer 不再逐字符编译 lambda**（行为等价，纯性能）：`_tokenize` 的主循环对每个**非空白字符**都要查一次 ASCII 标点表，而这次查询原先是 `Python.evaluate("lambda c: {...}.get(c,'')")` ⇒ 一次文档分词 = **每字符一次编译 + 调用**。实测一个 51 字符的 query，`_tokenize` 要 **1259 µs**（≈ 28 µs/字符 —— 比同一句 lambda 孤立单测的 ~10 µs 还贵，又一次「链上更贵」）。真实 query 一般 100–500 字符 ⇒ 光分词就 **2.8–14 ms/请求**，比整条 trace 链（~85 µs）还贵一到两个数量级。
  - 修法：查表搬进 Mojo（新增 `_punct`），字符级 **0 次 Python 接触**；其余 `Python.list` / `append` 一字未动。改后同一 query 实测 **20.7 / 51.8 µs**（两轮），**25–60×**。
  - 剩下这 20–50 µs 是**载体**的成本而不是编译：51 字符切出 17 个 token，每个 token 一次 `Python.list()` 加两次 `append`（约 34 次接触）。要再降就得换容器，属于另一档改动。
  - 验证：graphql 段 **43/43**、GraphQL-over-HTTP 段全通过；探针两轮切出的 token 数一致（850/50 = 17，确认不是在测空跑）。

- **中间件可以为自己担保 `python_free`（HTTP/3 免 GIL 的判定放宽一档）**：中间件先于 handler 跑，所以从前只要装了**任何**中间件，路由的 `python_free=True` 承诺就作废 —— 闭包看不进去，`app_handler.mojo` 原注释写得明白：*cannot be inspected*。现在 `MiddlewareHandler` 带 `python_free` 标记（默认 `False` —— **沉默不是承诺**），Nova 自带的八个中间件全部打上，于是：
  - 装的中间件都承诺过 ⇒ 声明 `python_free=True` 的路由**照旧免 GIL**，HTTP/3 反应器不再为它取 GIL；`serves_python()` 对这类应用回答 `False`。这是原来三档判定里第二档卡住的那半句。
  - 第三方中间件不打标记仍按「可能碰 Python」算；hook / 静态挂载 / 自定义异常处理器依旧无条件作废 —— 它们没有任何可担保的通道。
  - 承诺的依据是**静态核验**而非观感：八个中间件自身、以及它们所在的调用链（`core/` / `http/` / `routing/` 的 Python 接触计数全为 0）**一处 `Python.*` 都没有**。错判的代价是段错误而不是 500，所以这份核验是这次改动的前提，不是附注。
  - 放宽到哪为止，钉在 `tests/test_python_free_lane.mojo` 末尾三个用例上：**装了自带中间件仍免 GIL**、**沉默中间件立刻回到 Python-bound**、**八个里有一个沉默就回到 bound**（不是多数表决）。变异验证过：摘掉 `RequestIDMiddleware` 的承诺，测试当场红（退出码 1）。

- **`trace_span_end` 不再扫全表：每请求 36 ms → 0.6 ms**（行为等价，纯性能）：span store 在导出之前**从不清理**，而 `trace_span_end` 靠线性扫描定位要关闭的那条 span ⇒ 代价随进程**记录过的 span 总数**增长，**每个请求都比上一个慢**。实测：跑过几千个 span 之后，一次带 `TraceMiddleware` 的请求要 **36,392 µs**，而同一个请求不装 trace 只要 **1.04 µs**（差 35,000 倍，且还在继续变坏）。
  - 修法：span 启动时把自己的下标记进上下文，关闭时按下标直接取（**O(1)**）；下标**先校验再用** —— 导出成功会清空 store，那时下标已经失效，校验失败就退回扫描。父 span 的下标随 record 传递（`parentIdx`），所以嵌套也是 O(1)：否则子 span 一结束，父的下标就丢在被覆盖的上下文里，最外层反而退化成扫描。
  - `parentIdx` 是记账字段而不是 trace 数据 ⇒ `trace_export_ndjson` 的排除列表加上了它（原来只排除 `endNs`），**导出格式一字未变**。
  - 顺带把 9 次「一次写一个键」合并成一次 `dict(zip(...))`（新增 `trace/pyops.mojo` 的 `_build_dict`）⇒ 一条 span record 的 9 次往返降到 2 次。
  - ⚠️ **钉子的形状值得单独说**：语义用例在优化**前后都会通过** —— 扫描本来就是正确的回退（只是慢）。所以另有一例断言「当前 span 记着自己的下标」：把下标去掉，只有它转红。变异验证过：摘掉 `_set_context(..., idx)` ⇒ 该例当场红（退出码 1），其余全绿。**性能改动必须有一条能观测机制本身的断言，否则测试永远绿而优化早已失效。**
  - 门禁：热路径棘轮 **PASS**（`context 19` / `span 12` / `store 8` 都回到原上限内，新增的 `pyops.mojo 4` 已登记）。为做到这一点，Python 小操作（`len` / `get` / `[k]`）集中到 `trace/pyops.mojo`，每处只留一份字面 `evaluate` —— 门禁数的是**字面出现次数**，而调用点才是真正付代价的地方，这两者不是一回事。

- **再降 ~31 µs：span record 从 dict 改 list**（127 → **96 µs**/请求，本次 bench 口径）：
  - 交替 6 轮、**6/6 全更快**，中位 -30.6 µs —— 比前两项加起来还大，且方向与预期相反：
    上一项「键名缓存后仍 zip 成 dict」省 18 次往返，实测**测不出**（中位 -2.8 µs）；
    这项省的是 dict 本身（构造要 zip+slice 两趟、读取要按字符串哈希、回填要 update
    一个补丁 dict），每 span 省 ~27 次接触 ⇒ **省「造对象」没用，省「用字典」才有用。**
  - record 改乘九个槽位的 Python list，槽位由 `comptime _REC_*` 常量命名（`rec[7]`
    不说明任何事）；属性改乘平铺的 `[k, v, k, v]`，只有导出时才变回 dict。
  - 回填 `endNs` / `status` 用 `rec[i] = v` 下标赋值：直接调 `__setitem__(k, v)`
    **编译不过**（签名不接受），下标语法可以 —— 这个区别说明别处几处
    `Python.evaluate("lambda d,k,v: d.__setitem__(k,v)")` 是绕了远路（未动）。
  - 导出侧（`export.mojo` 的 fmt、`otlp.mojo` 的 Python 源码）改用位置访问，顺带清掉
    两处 evaluate，棘轮 460 → 458。**NDJSON 与 OTLP 输出逐字节不变**。

- **再降 ~10 µs：线程上下文从 dict 改 tuple**（125 → **~115 µs**/请求）：
  - 每 span 的 start/end 都要读写一次上下文：dict 的代价是「构造要 zip+slice 两趟、读取要按
    字符串哈希」。三个字段位置固定，tuple 构造只一次调用、读取是 `obj[i]`。新增 `_py_tuple`
    / `_py_str_at` / `_py_int_at` 三个助手（pyops），context / span / `__init__` / 测试里的
    读取点一并改成位置访问 —— 顺带清掉测试里两处 evaluate。
  - 上下文从不离开本包（`TraceContext` 是 Mojo struct，不受影响），导出格式不变。
  - ⚠️ 记一条**测量纪律**：本机 bench 噪声 **±20 µs**，单次测量说了不算 —— 我第一次只跑一次
    读到 142 µs 以为「改慢了」，实际是噪声。改成两份二进制**交替跑**、以「**是否每轮同向**」
    为判据（不是看均值）后：6/6 轮全更快，中位 **-10 µs**。用另一套 bench（每请求新建
    Pipeline）交叉验证，同样是 -10 µs。
  - 试过但**已回退**：把 record 的 9 个固定键名一次建好存 `sys`、每 span 只 zip 值（省 18 次
    往返）。10 轮交替对比中位仅 -2.8 µs（低于噪声、且混着 +25.7 的异常），却引入「键名顺序
    必须与值顺序一致」的静默错位风险 ⇒ 收益无法证实、风险确实存在，不留。
  - **合并构造这条路已接近上限**：剩下的都是 ~10 µs 量级，且开始低于噪声 ⇒ 再要数量级的
    差距只能换载体（Mojo 原生 store + TLS），也就是下一步的 4b。

- **再降 2.5×：清掉链上最后一处编译 + 合并写入**（312 → **125 µs**/请求，累计 **291×**）：
  - 归因是回退实测出来的，不是估的：把中间件里那一处 `Python.evaluate("lambda c: c['traceId']")` 改回 evaluate，基准从 125 掉到 266 ⇒ **那一处就值 144 µs/请求**；`trace_span_end` 的两次写合并成一次 `update` 再值 45 µs。
  - ⚠️ **一处 evaluate 的代价远超它自己**：单独测是 ~10 µs，在链上却是 144 µs —— 编译 lambda 要拿全局状态，把整条链**已有的 GIL 持有连续性打断**了，后面每次接触都跟着变贵。⇒ 清 evaluate 的收益是**超线性**的，别拿微基准的数字去判断值不值得改。
  - **更正上一条的判断**（实测推翻）：我原以为 4a 的大头是 tracestate 惰性化 —— 并不是。`_set_tracestate` 4.6 µs + `_current_tracestate` 4.4 µs，整条路只值 9 µs ⇒ **不值得做，已放弃**。`_trace_tls` 的「get + 判 None」同样放弃：`_is_py_none` 自己要 1.1 µs，省下的刚好被它吃掉（净收益 ≈ 0）。
  - 探针的坑：`PythonObject("str")` 单测 62 µs 是**假象**（循环里每次都要重新获取 GIL），与 `_build_dict` 内含的 ~0.3 µs/次不自洽 ⇒ 微基准脱离调用上下文会骗人，判断前先做自洽性检查。
  - 棘轮再下调（`__init__.mojo 3→0`），合计 463 → **460**。trace 链代码里的 `Python.evaluate` 现在是 **0**（只剩 docstring 里提到的字样）。
  - 余量：一对 `trace_span_start` + `trace_span_end` 仍占大头，性质是**接触次数**（每 span ~30–40 次）⇒ 再往下要合并构造（record 改 list、context 改 tuple）或换载体。

- **trace 链再降 2×：改用方法调用，不再每次编译 lambda**（36,392 → **312 µs**/请求，累计 **117×**）：上一条把 O(n²) 的扫描修成了 O(1)，剩下来的是常数开销 —— 而那个常数的真身不是「跨界」，是**编译**。
  - 实测：`obj.__len__()` **0.049 µs** vs `Python.evaluate("lambda o: len(o)")` **10.15 µs** ⇒ **209×**。所以「12–19 µs/evaluate」那个印象要更正：贵的不是进 Python，是**每次调用都重新编译一遍 lambda**。
  - 修法：每个 op 都改成对已有对象的**方法调用**（`append` / `get` / `__getitem__` / `setdefault` / `update` / `builtins.*`），并让 CPython 一次做完「取或建」—— `dict.setdefault` 取代「hasattr → setattr → getattr」的三连编译。`endNs` 也从 Python 的 `time.time_ns()` 换回**纯 Mojo** 的 `wall_clock_ns()`（本来就有，只是当时绕去了 Python）。
  - ⚠️ **原计划的「缓存 lambda」做不成，记下原因**：Mojo **没有全局变量**（`global variables are not supported`）⇒ 编译结果无处可存；而把缓存放 Python 侧的话，每次得先「取回函数对象」，取回本身又是一次编译 ⇒ 鸡生蛋。方法调用从根上不需要缓存，也没有初始化竞态。
  - 两个坑（下次直接抄答案）：`PythonObject.__setitem__` **调不动** —— 首参不叫 `key`，位置传参报「缺 value」、关键字传参报「没有 key」⇒ 写 dict 走 `dict.update`；`__getattr__` 要 `String`，而 `__getitem__` 吃 `PythonObject`。
  - 门禁：热路径棘轮 **PASS**，合计 506 → **463**（trace 链 `context 19→0` / `span 12→0` / `store 8→1`）。⚠️ **顺手把这四个上限下调到现值**：否则将来有人把 evaluate 加回 19 处也不会红，棘轮就成了摆设 —— 棘轮只在下调时才有意义。
  - 余量留给下一步：一对 `trace_span_start` + `trace_span_end` 现在 **92 µs**，而整个带 trace 的请求是 **311 µs** ⇒ 差额在 traceparent/tracestate 的处理上，性质已经变成**接触次数**（~60–70 次/span 对）而不是单次开销 ⇒ 再往下必须换载体，见下条。

- **把同一处修复的钉子换成真的（无行为变化）**：三个「不许误伤」的用例原本**判不倒任何变异**。它们先 `_read_until_eof` —— 那是要等到服务端挂断的 —— 然后往一条已经关掉的连接上写第二个请求，于是答复永远是空的：不论服务端保持沉默还是真的回了 `408`，断言都成立。停放那条还额外要求「事后连接仍可复用」，可诚实的行为本来就是把连接关掉，那条断言只能落在「什么都没发生」的空集里。
  - 改写之后，三条各有一条能杀死它的变异：等头部、以及大 body 之后等头部，都在「任何 deadline 到期都回答」下转红；后者还**单独**转红于「忘了把 `body_total` 归位」（`conn_handle.mojo:593` —— 上次改的是 714/1059 两处，都不在这条 path 上，这才有了那个错误结论）。停放那条改为停到 idle 过期为止，现在也转红。
  - nova 侧补 `case_a_parked_keepalive_is_not_answered`（段 100，12 例）：等到 idle 过期，答复必须只有一个 FIN。它在 nova 侧**没有便宜的敏感变异** —— 判定住在 flare 里 —— 所以它是配置组合下的回归哨兵，不是活钉子，这一点如实写明。

- **测试 runner：编译失败不再是「红了却不说话」**：`nova_build` 失败即把编译日志摊到 stderr。此前段里直接调 `nova_build` 的那 5 处（`if nova_build …; then`）不走 `nova_run`、也就吃不到它那条 `cat`，失败时只有一行 `[FAIL] xxx build`，一条具体错误都看不到；`nova_run` 里重复的 `cat` 随之去掉，日志统一由 `nova_build` 负责。起因是排查段 100 变红时为了看见真因（绕开 pixi ⇒ 少了 `MODULAR_HOME` ⇒ `unable to locate module 'std'`，与被测代码无关）白白绕了五轮。

- **文档：清掉几处「照抄就失败」与「自己跟自己打架」**（纯文档，无行为变化）：
  - README「验证安装」原写 `mojo run -e "..."` —— mojo 1.0.0 的 `mojo run` 只接受一个文件路径（`-e` / `-c` 都不存在），照抄必失败；换成已在干净环境跑过的 `mojo --version` + `ls "$CONDA_PREFIX/lib/mojo/nova.mojoc"`。`docs/getting-started.md` 方式 B 的 `-I ${PREFIX}/lib/mojo` 同理：pixi 环境里没有 `$PREFIX`（只有 `$CONDA_PREFIX`），且这个 `-I` 本来就多余 —— 发布的包已在 mojo 的默认搜索路径里。
  - 同一份 README 里两处 passed 计数打架（`109 passed`（2026-09-17） vs `129 passed`（4.1.3）），测试文件数写 112 而实际 142 ⇒ 计数改为只在表格里维护一处。`docs/testing.md` 的 pixi 任务数 53 → 61；`docs/support.md` 发布门禁与 `docs/migration-guide.md` 迁移自检清单里写死的 passed 数（92 / 84）改成「以 `pixi run test` 的实际输出为准」—— 会随版本增长的数不该写死。
  - README 补回 V2-09 的 h2c：当初删掉旧的错误结论之后，正面事实一直没同步回来，读者拿到的始终是那个过期结论。
  - README 里同为「1 worker TLS 100 并发串行」的两处数字（09-23 探针 3,011 / 09-24 探针 8,767）已写明两张表不可互相比较，只有同一张表内部的对照才有意义。
  - `CONTRIBUTING.md` 新增「文档」一节五条（写进文档的命令先在干净环境跑通、性能表并列必须写明不可互比、数字标版本且同一文件只写一处、roadmap 结算回头 grep README、改完当场复读），每条附本次的实测证据；「测试」节里无从核实的「95 个 section」换成 4.1.3 实测的 129 passed。
  - 修一处错别字与三处反引号未闭合（README 第 253 行，以及 `CHANGELOG.md` 与 `docs/plans/v2-release-scope.md` 里 `legacy $2a$/$2b$/$2y$` 那处）—— 反引号缺闭合会让紧跟其后的一整句被渲染成代码。

- **文档站点：`mkdocs build --strict` 此前是**直接失败**的**（此前从未被人跑过，所以没人知道）：
  - `mkdocs.yml` 里写的顶层 `site_favicon` 不是 MkDocs 的配置项（正确位置是 `theme.favicon`）⇒ favicon 一直没生效，而严格模式下这条 warning 会让构建 abort。之所以藏得住，是因为 CI 里根本没跑 mkdocs（`.github/workflows/ci.yml` 只有编译 / 零弃用警告 / 热路径 / 弃用台账四个 job，加核心测试与教程冒烟）。
  - `docs/support.md`、`docs/release.md`、`docs/version.md`、`docs/migration-guide.md` 里指向仓库根文档（`README.md` / `CHANGELOG.md` / `SECURITY.md` / `DEPENDENCIES.md`）的 13 条相对链接改成 `https://github.com/mojothon/nova/blob/main/...`。这类链接最阴：那份文件**确实存在**，所以按「目标在不在」的常规链接扫描查不出问题；但它们不在 `docs/` 里，站点生成之后就是死链 —— **检查的视角必须是「站点读者够不够得到」，不是「文件在不在」**。没有改成「复制一份进 `docs/`」，那会立刻种下同一份东西存两处的过期种子。
  - `docs/support.md`「发布门禁」那条写实：`mkdocs build` **不是** CI 强制项，是发布前的本地校验。上面那个 favicon 正是这个差距已经付过的代价。

- **文档站门禁进 CI，并连带处理掉 25 条此前静默的死锚点**：
  - `.github/workflows/ci.yml` 新增 `docs-build` job：`mkdocs build --strict`，装在独立 venv 里（`mkdocs>=1.6,<2` + `shadocs>=1.0,<2`）。CI 里仍走独立 venv 而不是 `pixi run mkdocs`：纯文档门禁不需要 mojo 环境，走 pixi 得先把整套环境装起来。⚠️ 若要改成 `pixi run mkdocs`，`pixi.toml` 里必须**同时**有 `mkdocs` 与 `shadocs` —— 主题 shadocs 只有 PyPI 上有，两个都放 `[pypi-dependencies]`（别混装 conda 的 mkdocs + pypi 的 shadocs，pip 会再拖一份 mkdocs 进来）。2026-09-28 当晚 pixi.toml 补上了这两个包，本句因此改写 —— 只有 mkdocs 没有 shadocs 时，`pixi run mkdocs build` 会以 `Unrecognised theme name: 'shadocs'` 直接失败。
  - `mkdocs.yml` 把 `validation.anchors` 提到 `warn`：页内死锚点默认只是 INFO，**严格模式也拦不住** —— 它就是下一个「静默失效的 favicon」。提到 warn 之后立刻暴露出 25 条：`plans/roadmap-v2.md` 里 21 条（链接按 GitHub 的规则保留了中文，而 mkdocs 的 slugify 会丢掉 CJK，于是 `…统一为-rfc-9457` 全部落空），外加 4 条跨文件的。
  - 顺带治「中文标题没有稳定锚点」：`mkdocs.yml` 启用 `attr_list`，给被跨文件引用的中文标题显式挂 id（`{#slow-lane-baseline}`、`{#static-mount-in-chain}`）。纯中文标题 slugify 之后只能拿到 `_9` 这类自增编号 —— 前面插一个标题就全体漂移，跨文件链接随之失效。
  - `docs/support.md` 的发布门禁那条同步（它此前写着「`mkdocs build` 不是 CI 强制」，现已成立），并写明**本地需用 mkdocs 1.6+**：1.5 见到 `validation` 这个不认识的键只会给一条 warning，而在 `--strict` 下那就是失败。

- **核实了 CI 的真实状态：本仓库的 GitHub Actions 从未成功启动过一次 job**（纯核实，无代码变更）：
  - 最近 200 次 run（2026-08-31 起）结论**全是 failure，零 success**。失败 job 的 `steps` 为 0、3 秒内结束、日志 blob 取不到（`BlobNotFound`）⇒ 既不是代码问题，也不是 workflow 写错，是 GitHub 根本没派发 runner。日志拿不到时，原因在 **check-run 的 annotation** 里（不是 log，也不是 output）：`The job was not started because recent account payments have failed or your spending limit needs to be increased` —— 账号付款失败 / 支出限额，只有仓库 owner 去 Billing & plans 处理。
  - 影响：发布门禁**只在本地生效**。`docs/support.md` 里「四项现在都是 CI 强制」照字面读会误导 ⇒ 已改写，写明账单修好前不要看 Actions 页面下判断。这是与上面 favicon 那次**反方向**的同一类失实：那时是「文档说 CI 有、ci.yml 里没有」，这次是「ci.yml 里有、实际从未跑起来」—— 两种情况文档照字面写都是错的。
  - `pixi.toml` 补上 `mkdocs` + `shadocs` 后，`docs/support.md` 里「这两个包都不在 pixi.toml 依赖中」当场过期（同一句当天在 CHANGELOG / ci.yml 注释 / support.md 三处各写了一遍，只修了两处，这是第三处）。
  - 文档站部署：`ci.yml` 的 docs-build 把站点挂成 artifact（`nova-docs-site`，30 天）—— 团队内部走这条；`docs-pages.yml` 备着手动发布 Pages，**当前决定暂不公开**，三条前提写进文件头（Pages 站点是公开的 / 私有仓库开 Pages 需付费计划 / 文档里 13 条指向私有仓库的链接对外部读者是 404）。

- **Ollama 真机联调**（新增 `tests/test_llm_ollama_live.mojo`，接进 `run_tests.sh` 第 115 段）：
  - 补的是什么：`nova.llm.extra` 的 5 个厂商工厂此前**没有一个与真实端点通过信** —— `test_llm_extra.mojo` 断言的只是 `base_url` / 默认模型 / 环境变量名三个字段。Ollama 不需要 API key、能在本机跑，是这批里唯一能补上的，现在补上了。
  - 真机实测（本机 ollama 0.1.30 + `llama2`）：非流式 `chat()` 返回 `content=OK`、`model=llama2`、`prompt_tokens=16 / completion_tokens=2`；`chat_stream` 真流式 31 个 chunk 拼接正确；`chat()` 对 `stream=True` 的强制关闭也验证了（拿到的是 JSON 而非 SSE 帧）。
  - **模型靠试探而不是硬编码**：依次试 `llama3.1 / llama3.2 / llama2 / qwen2.5 / mistral`，第一个真正应答的胜出 —— 没装的模型 404 很快，装了的才真的生成 token。装了什么就测什么。
  - **没装 Ollama 时跳过而非失败**：打印 `SKIP:` 退出 0。这条契约单独验过 —— 把 provider 指向一个没人监听的端口，连接失败是**可捕获**的而不是进程崩溃；否则任何没装 Ollama 的机器都会把这条变成红构建。
  - 顺带实测出：`ollama_provider()` 的默认模型是 `llama3.1`，**本机没装就直接失败** ⇒ 已写进 README 与 `docs/llm.md`。
  - README「未验证」清单里 Ollama 已移出（端到端跑过的现为 OpenAI / Anthropic / Ollama），未验证的只剩 Gemini / DeepSeek / Qwen / Mistral。

- **文档代码示例 ↔ 真实 API 签名对齐**（换视角的一轮：6 处示例照抄就编译失败 + 2 处源码里的坏 import）：
  - 视角的由来：`tutorial-smoke` 文件头明说「正文内嵌代码块不参与编译」⇒ docs 里 **267 个 mojo 代码块从未被核对过**。做法是写签名比对器（抽 src 的 `fn`/`def` 签名，比文档块里的调用，**只比顶层关键字参数**——嵌套调用与字符串字面量是前两版的主要误报源），12 条候选逐条人工核对，6 条实锤。
  - `docs/orm-query.md` / `orm-session.md`：**`with_engine()` 是虚构 API（src 与 tests 里都不存在）**，且全文按链式写 —— 而 `filter_eq` / `order_by` / `limit` 这些方法**返回 None**，`session.query` 的 docstring 原话就是 "Assign to a var before chaining"。已全篇改为分步 + `bind(engine)` / `*_with(engine)`；顺带修 `filter_ne`→`filter_neq`、`order_by(col, desc=)`→`order_by_desc(col)`、`get(id=)`→`filter_eq` + `first_with`、以及 `//` → `#`（Mojo 没有 `//` 注释）。
  - `docs/responses.md`：`set_cookie(resp, "sid", "abc", max_age=…)` —— 那些属性属于 `Cookie`：应为 `set_cookie(resp, Cookie("sid", "abc", max_age=3600, http_only=True))`。
  - `docs/websockets.md`：`run_ws_server_multicore("0.0.0.0", 8081, h, workers=4)` 三处都不对 —— 真实签名是 `(handler, SocketAddr, num_workers)`。
  - `docs/redis.md`：`CacheMiddleware.redis(url=…)` —— 预设收 `host` / `port`，没有 `url`。
  - `docs/llm.md`：`CostLedger.record(model=, prompt_tokens=, …)` —— 真实是 `record(resp, pricing)`，**返回 Float64（本次调用的 USD 成本）而非 CostEntry**；`total_cost` / `call_count` / `summary` 是**方法**不是属性；`default_pricing()` **不带参数**。
  - 源码侧：`src/nova/ws/app.mojo` 的 docstring 与 `src/nova/grpc/__init__.mojo` 都写 `from nova.net import SocketAddr` —— **`nova.net` 根本不存在**（正确的是 `flare.net`）。grpc 那处是死 import，靠 Mojo 的惰性解析一直没被解析过，所以从没报错，但用户照抄必失败。
  - 每条修正都编译/运行验证过：`Cookie` 片段、`CostLedger` 片段、`SocketAddr.parse` + `redis(host, port)` 片段、ORM 分步片段全部编译并运行通过。

- **文档↔实现一致性（第 2 批：方法存在性）**：把文档里点分调用的方法名拿去和 src 符号表比对。候选混着三类，**必须分开看**：Python interop 的方法（`.evaluate()` / `.import_module()` / `.dumps()` 等）是真的；flare 提供的方法（`.send()` / `.recv()` / `.serve_hub()`、grpc 的 `read_tag` / `read_string` 等）靠「nova 源码自己就在这么调」确认；剩下两个真失实：
  - `docs/orm.md`：`engine.create_tables(User)` —— 只有 `create_table[T]()`，**泛型参数**，没有 `create_tables` 这个名字。
  - `docs/di.md`：**`DIContainer` 没有 `resolve()`**（`get_current_di()` 更是全仓只在 di.md 里出现过一次 ⇒ 纯虚构）。真实形状：容器只有 `register_singleton(key, value)` / `register_scoped(key, factory)` / `build_scope_dict(req)` —— 单例存**已建好的值**、scoped 存 **zero-arg 工厂**，解析由 DI 中间件每请求做，结果落在 `req.di`（一个 **Python dict**，取法是 `req.di["key"]`）。整篇示例按这个形状重写，API 表与「Singleton 懒加载」那条说法一并改正。
  - 顺带确认**不是**失实的：`pipeline.current_config_key()` 出现在迁移指南里讲的是「前」（已被移除的旧 API）；`app.router.take()`、grpc 的 `set_status` / `append_text` / `call` 都在编译过的测试里有同款用法。
  - 两条修正同样编译并运行验证过（`create_table[User]()` + singleton 存值 / scoped 存 lambda）。
  - 门禁上完之后**验过它真的会拦**，而不是「看起来加了」：故意注入一个坏锚点 ⇒ 退出码 1；还原 ⇒ 退出码 0。两个 mkdocs 版本（1.5.2 / 1.6.1）生成的锚点一致，也对照过才动手改。

- **文档↔实现一致性（第 3 批：SQLite 驱动归属）**：`docs/orm.md` 的双驱动示例里，`SQLiteDriver`
  那一行仍注释为 "Python sqlite3" —— 但默认的（也是 `Engine.connect()` 实际走的）是
  `SQLiteFFIDriver`，**直接打 libsqlite3、不经 Python**；`SQLiteDriver`（真 Python）只剩三处
  结构性依赖连接对象的地方在用。注释已改（`+1 / -1`）。
  - 顺带把一条候选退路的**实测结论**写进同一处：想用「运行时 `dlopen` + 缓存函数指针」免掉
    `-Xlinker -lsqlite3`（并顺带救回 JIT）—— 开销一半没问题（缓存指针 **1.12 ns/次**
    vs `external_call` **1.61 ns/次**，200 万次调用），**正确性一半过不了**（同一机制调
    `sqlite3_open` 必崩，而 `strlen` / `strcmp` / `strtoul` / `sqlite3_libversion_number` 全对）
    ⇒ 缺的是「运行时地址 ⇒ 可缓存 C 函数值」的语言支持，**不采纳**。记下来是免得照同一想法重走。

- **`StreamChunk.from_openai_chunk` 判键存在改走 C 层 `PyDict_Contains`**：每帧一次
  `delta.get(key, 哨兵) == 哨兵` 换成一次 C 调用 ⇒ 整帧快 **10%~38%**（见下方数字）。
  - **这条 optimization 当初是被挡着的**：2026-09-29 那轮因为「`std.ffi` 与 trace/cache 的 mmap
    有未修冲突」而退用 Ellipsis 哨兵，并留下推论「非必需模块别引 `std.ffi`」。冲突已于 `9f98117`
    修掉（mmap 家族收成单一绑定点），本轮用**探针实证**那个组合（nova 全闭包 + `std.ffi`）现在
    能编译也能跑 ⇒ 那条推论的前提不成立，`llm/types.mojo` 至此引入 `std.ffi`。
  - ⚠️ **不要信这里的倍数有多大 —— 要看是单步还是整帧**。单步微基准（只测「判存在+取值」）是
    **2.85× / 7.2×**（键存在 / 不存在），看着很大；落到整帧只剩 10%~38%，因为每帧还有
    `Python.import_module("builtins")`、`isinstance`、`String()` 三笔账不被这一步覆盖。整帧实测：
    `content: ""` 空串真帧 **4.065 → 3.649 µs**（-10.2%）、`content: "Hi"` **4.787 → 3.643 µs**
    （-23.9%）、role-only 键不存在 **3.902 → 2.412 µs**（-38.2%，skip 分支省掉整段取值为何最快）。
  - **三分支语义逐条保留**（这是最容易改坏的地方）：键不存在 ⇒ skip；键存在但值非 str
    （真实流量里有 `content: null`）⇒ 产出 `content == ""` 的帧、**不** skip；存在且是 str ⇒ 取值。
    `tests/test_llm_provider.mojo::test_stream_chunk_parse_null_content` 正钉着中段。
    已做**变异验证**：故意把「非 str 也 skip」写进去 ⇒ 该段立刻由绿转红（1 failed）；还原 ⇒ 转绿。
  - ⚠️ **代价要说清楚**：这是全库第 5 份 `PyDict_Contains` 拷贝（graphql 2 份 / a2a / mcp / 本轮 llm），
    它们的返回已经漂移过一回（graphql 用 `> 0` 转 Bool，其余原样给 Int32 由调用点 `== 0`）。
    签名仍一致 ⇒ 编译不冲突、新的一致性静态检查也判合法，**但那是"能共存"不是"该共存"**。
    收敛需要一个放得下的位置：`nova.core` 的约定是 "no Python interop"（放不得），故本轮**没有**
    顺手扩范围去做收敛 —— 留给下一次单独一趟。

- **`StreamChunk.from_openai_chunk` 再快一轮：整帧 4.065 → 1.762 µs（两趟合计 −56.7%）**。
  上一趟只换掉「判键存在」一项，整帧只快 10%~38%，说明剩下的账在别处 ⇒ 本趟先把每帧剩下的
  **每一笔跨界单独标价**（ns/次，多轮取最小；同一 bench 程序，可互比），再按账改：

  | 跨界点 | ns/次 | 每帧 | 小计 |
  |---|---|---|---|
  | `Python.import_module("builtins")` | 397 | 1 | 397 |
  | `builtins.isinstance(x, t)` | 263 | 3 | **789** |
  | `builtins.list/.dict/.str` 属性查找 | 101 | 3 | **303** |
  | `d.get(k, default)` | 307 | 3 | **921** |
  | `String(pyobj)` | 72 | 1~2 | ~144 |
  | `lst.__len__()` | 37 | 1 | 37 |
  | `PyDict_Contains`（上趟换的） | 53 | 1 | 53 |

  三笔最贵的合计约 2 µs，占整帧一大半 ⇒ 改掉它们：
  3 处 `get(k, 默认)` → `PyDict_Contains + [k]`（307 → 53+20）；3 处 `builtins.isinstance`
  → `PyObject_IsInstance` C 调用（263 → ~2；**后者就是前者内部调的同一个函数**，只是不再付
  Python 层派发）。整帧实测：`content: ""` **4.065 → 1.762 µs**（−56.7%）、`content: "Hi"`
  **4.787 → 1.762 µs**（−63.2%）、role-only **3.902 → 1.167 µs**（−70.1%）；语义黄金（None 次数
  0 / 0 / 20000）逐一不变。
  - **新增常驻差分测试** `test_stream_chunk_matches_reference_impl`：把改动前那版（Ellipsis 哨兵 +
    Python 层 isinstance）**原样留在测试里当参照实现**，对 16 个坐在分支边界上的帧（键不存在／值是
    null／值非 str／容器类型不对／空容器／缺 `finish_reason`／`[DONE]` 哨兵）比对
    「是否 None + content + finish_reason」三项。逐个分支写断言既啰嗦又漏组合，差分一次罩住。
    ⚠️ 参照实现**故意维持旧行为**，包括把 `finish_reason: null` 读成字符串 `"None"`
    （`String(PythonObject(None))` 的老结果）—— 那是既有怪癖、非本趟引入；想改它得先同步改参照实现。
  - **变异验证过，且它被我自己真实犯的错检验过**：① 故意去掉 str 类型判定 ⇒ 差分红，精确报出
    2 帧（`content:null` want `[SOME||]` got `[SOME|None|]`；`content:123` want `[SOME||None]`
    got `[SOME|123|None]`）；② 我改这段代码时**误删了空 `choices` 的检查**，差分在
    「choices 为空 list」那一帧直接 `list index out of range` ⇒ 就是这一帧救了我。
  - ⚠️ **试过并撤回**：`__len__` 想换成 C 的 `PyList_Size`（37 → 1.5 ns），但
    `observability/logger.mojo:361` 已把该符号绑成返回 `c_int`（32 位），而它的真实返回是
    `Py_ssize_t`（x86_64 上是 64 位）。**一处不准确的声明会挡住别处的正确声明** —— 编译器按
    「符号名 + 签名」归档，两处签名不同即 `conflicting signature`（本趟被静态检查当场拦下）。
    这处只值 35 ns、占本趟收益 1.5%，不值得为此改另一个模块 ⇒ 撤回，改 logger 是另一张票。
    **该票已于 2026-10-08 完成：** `logger.mojo` 改用 `Int64` 后，`__len__` 随即换过去了，
    见本节下方 Fixed 那一条。

- **`StreamChunk.from_openai_chunk` 再快一倍：整帧 1.695 → 0.837 µs**（三趟累计
  **4.065 → 0.837 µs，−79.4%**）。机制与上方 Fixed 那条是同一次改动，这里只记数字：
  - 三个类型判断不再需要类型对象 ⇒ `import_module("builtins")` 与三次属性查找**整帧消失**
    （397 + 3×101 ≈ 700 ns/帧，是当时最大的单项）。实得 **858 ns**，比预估多 —— 省掉的还有
    围绕那三处的其它派发。
  - 实测：`content:""` **1.695 → 0.837 µs**（−50.6%）、`"Hi"` 1.694 → 0.856 µs（−49.5%）、
    role-only 1.134 → 0.339 µs（−70.1%）；语义黄金（None 次数 0 / 0 / 20000）逐一不变。
  - ⭐ **顺序值得记一笔**：这次不是"想优化 → 优化"，是**先撞出崩溃**才走到这里的 —— 为了
    省掉类型对象而去查"哪些 C 函数自带类型检查"，才测出 `PyDict_Contains` 不带。**换 C
    实现时，先问它做不做类型检查**，别默认它与 Python 层等价。

- **5 份 `PyDict_Contains` 拷贝收敛成 1 份（新模块 `nova/py_capi.mojo`）** —— 上一趟那条崩溃
  （见下方 Fixed）的同类风险从此**结构上**不可能再犯，而不是靠 5 处调用点各自记得加守卫。
  - **安放位置这次找到了**：`nova.core` 的 "no Python interop" 是为了**避免 import cycle**
    （原文："so that anything can depend on it without an import cycle"），不是"core 不许碰
    Python"。新模块只依赖 `std.ffi` / `std.python`、不依赖任何 nova 模块 ⇒ 同样无环，符合
    CONTRIBUTING 的单向分层。它不导出公开符号，所以不必登记进 `nova/__init__.mojo`。
  - **先查了这 4 份是不是活的崩溃 —— 都不是**：graphql 的 3 个调用点都落在 `_py_is_dict`
    守卫之后；a2a 的 `task_py` 是 nova 自己 `to_py()` 渲染出的 dict（**不是** handler 的返回值）；
    mcp 的 `mapping` 有 `Python.dict()` 兜底。**所以这一条是技术债而非缺陷** —— 但 llm 那份当初
    同样是"看起来安全"，漏一个守卫就把进程带走了。
  - 顺带删掉 graphql 的 `_py_contains_key`（**死代码**，只有定义行、无调用点）；`test_mcp.mojo`
    原先直接 import 了这个私有 helper，一并切到共享的。
  - 代价：整帧 0.837 → ~0.85 µs（**+1.5%，噪声量级**），换来一整类崩溃不再可能。
  - 棘轮基线同步：新增 `py_capi.mojo` 一行；顺带修正 `observability/health.mojo` 的过时上限
    **10 → 7** —— 那 3 处在文档字符串里，而门禁脚本早已改成忽略注释与 docstring，基线没跟上。

### Fixed

- **修掉 `_py_dict_contains` 对非 dict 的段错误（上一趟我自己引入的）**。
  ⚠️ **`PyDict_Contains` 不做类型检查**：给它一个非 dict，它把那些字节**当 dict 读**然后
  **段错误**（CPython 3.14 实测：`_Py_dict_lookup` → `dictkeys_get_index`），并不像名字暗示的
  那样返回 `-1`。
  - 上一趟按"出错返回 `-1`"来用它 ⇒ `{"choices":["我不是 dict"]}` 这一帧**让进程死掉**；而它
    替代掉的 Python 层 `.get()` 原本只会抛一个可捕获的 `AttributeError`。**可达性已复现**：
    该帧的 `choices` 是合法 list（过了 list 检查），但**它的元素**不是 dict。
  - 修法：先用 `PyDict_Size` 确认是 dict —— **它**做类型检查，非 dict 返回 `-1` —— 1.5 ns
    换来 `builtins.dict` 这个类型对象彻底不需要了。
  - ⚠️ **它是被人工复现逮到的，不是被测试逮到的**：差分那 16 帧**没有这一格**（漏了"元素类型
    不对"）。已补常驻用例 `test_stream_chunk_malformed_frames_are_skipped_not_fatal`，并做了
    **变异验证**：拆掉守卫 ⇒ 该段**直接段错误**（2 passed / 1 failed）；还原 ⇒ 转绿。
  - 顺带修掉同源的两点：① 顶层不是 dict 的 chunk（如 `[1,2,3]`）原本抛 `AttributeError`，
    现在一致地 skip；② `PyList_Size` / `PyDict_Size` / `PyUnicode_GetLength` 判错类型时都会
    **留下 error 标志**，helper 里已逐一 `PyErr_Clear` —— 否则调用方下一个 Python 层调用会
    捡到一个属于探测的异常。新用例的第三组断言钉着这一点。

- **修掉 `PyList_Size` 的声明宽度（`c_int` → `Py_ssize_t`，64 位），并把被它挡住的那处 `__len__`
  换过去**。`observability/logger.mojo` 把这个符号绑成返回 `c_int`（32 位），而它的真实返回是
  `Py_ssize_t`（x86_64 上是 64 位）。
  - **为什么一直无害**：列表元素数远小于 2³¹，读低 32 位恰好就是答案 ⇒ 行为上从没出错，
    也不会有任何测试能区分（要造 20 亿元素的 list 才能让它现形）。
  - **那为什么必须修**：**不准确的声明是污染性的** —— 编译器按「符号名 + 签名」归档
    `external_call`，一处错声明挡住别处**所有**正确声明（与 `mmap` 那个冲突同一类）。
    上一趟想把 LLM 的 `__len__()` 换成 C 的 `PyList_Size`，正是撞在这上面才撤回的。
  - ✅ **封锁解除是实证过的，不是推理**：现在 `logger` 与 `llm` 两处都以 `Int64` 声明该符号，
    编译通过、测试绿 —— 换在旧声明下会立刻 `conflicting signature`。
  - 顺带吃掉那笔账：整帧 **1.762 → 1.695 µs**（`content:""`；`"Hi"` 1.694、role-only 1.134），
    比上趟预估的 35 ns 更多（**67 ns**）—— 因为省掉的不只是 Python 层 `__len__`，还有
    `Int(py=...)` 那层转换。**两趟累计 4.065 → 1.695 µs（−58.3%）**，语义黄金（None 0/0/20000）不变。

- **`PooledTransport` 的「连接池不复用」是个错误观测 —— 它一直在复用**（修掉全量里唯一的失败，
  130/1 → 131/0）。2026-09-30 那次测量**直接对 flare 0.3.1 的 `with_pool()`** 下结论说"每次 send
  都开新连接"，于是把 `case_pooled_transport_reuses_its_connection` 的期望**反写成 `== 1`** 钉住这个
  "known gap"，并在 `PooledTransport` 的 docstring 挂上同一条 caveat。
  - **但那次反写从没被复跑** ⇒ 用例改完**立刻就是红的**，之后一直红，还被记成「既有失败，与当轮
    改动无关」。2026-10-08 在同一份 flare 0.3.1 上重测：**第二次池化调用是同一条连接上的第 2 个请求
    （`actual=2`，3/3 次稳定）**。错的是测量，不是 flare。
  - 修法：断言翻回 `>= 2`、docstring 的 caveat 删掉（同一 commit，正如原注释自己交代的）。
  - ⚠️ **教训**：反写的断言是对世界的一个断言，写完那一刻就必须复跑 —— 一个没人复核的
    "expected failure" 和腐烂没有区别。这次是「改了没跑」而不是「跑了没改」。

- **修掉 `app.run()` 与缓存/追踪处在同一个编译单元时的编译失败（`mmap` 符号冲突，此前记录为「未修」）**。
  根因不是 std.ffi —— 是同一个 libc 符号被两份**不同签名**的 `external_call` 绑住：`trace` / `cache`
  的 arena 把它写成 `Int64`，`graceful` 的 flag page 写成指针。Mojo 按**符号名 + 签名**归档
  `external_call`，第二份即不兼容 ⇒ `existing function with conflicting signature` +
  `failed to legalize operation 'pop.external_call'`。
  - **为什么拖了这么久**：只有两处同时落进一个编译单元才炸，单独编任一侧都绿；而测试走 `TestClient`、
    从不调 `app.run()` ⇒ **测试天然罩不住**。`docs/cache.md` 那段示例里的 `app.run(port=8080)` 之前
    是被注释掉的（旁注写着"真正启动时打开这一行"）—— 那是绕开不是修复，**现已还原**。
  - **修法**：`mmap` / `munmap` / `msync` 收进新模块 `src/nova/core/mmap.mojo`，全仓只剩一个绑定点，
    三处调用点（`cache/store.mojo`、`observability/trace/native.mojo`、`graceful.mojo`）改成调它。
    返回按其本来的语义取**指针**（失败是 `MAP_FAILED` = `(void*)-1`，既不是空指针也不是负数）
    ⇒ 判失败改用 `map_failed()`，不再靠返回值的正负。
  - **从此不会再发生**：新增 `scripts/check_external_call_signatures.py`，静态比对每个符号的返回类型、
    显式参数类型与实参个数（别名归一：`c_int`≡`Int32`、`c_size_t`≡`UInt64`、`c_long`≡`Int64`；
    `Pointer[...]` 一律归一 —— 降层后都是 `pointer<none>`；各文件自己的 `comptime` 别名也会解析）。
    挂在 `scripts/zero_warning_gate.sh` 上：**这类缺陷编译通过不代表没事，所以只能静态兜**，靠编译
    或测试都追不到。已按惯例**故意注坏验证它会红**：把旧的 `Int64` 写法塞回 `cache/store.mojo`
    ⇒ 门禁退出码 1 且列出冲突的两处签名；还原 ⇒ 恢复绿。当前 **107 个符号各绑一次**。
  - 顺带纠正一处错误归因：`graceful.mojo` 原先的注释说签名必须对齐「flare 的 io_uring 驱动」——
    flare 的 `.mojoc` 里**没有** `mmap` 字样，不存在那个对手方，注释已改正。
  - 文档侧：门禁清单（`docs/release.md`）加一条；`docs/cache.md` 还原后的示例现在同时是**活体哨兵**
    —— `docs-snippet-smoke` 会编这段，一旦 `app.run` + 缓存的组合再炸，文档门禁先红。

## [4.1.3] - 2026-09-28 — 上行停住会收到 408；CLI 不再自报一个没人有的版本号

### Fixed

- **CLI 一直在自报 `v0.3.0`**：`nova --help` 的方框标题和 `nova serve` 的启动横幅里那个版本号是手打的字符串，和 `nova.version` 没有任何关系 —— 于是 4.1.2 的包对着用户自称 0.3.0，落后 11 个 MINOR，而且没人发现，因为从来没有一处把这两个数字放在一起比过。现在两处都读 `nova.version.__version__`（顺势抽出 `version_string()` 与 `help_text()`，横幅文本因此能被测试直接读到），框宽按**字符数**居中计算，将来版本变长也不会把边框撑歪。钉子在 `tests/test_cli_unit.mojo`：横幅必须等于 `"v" + __version__`，且不得出现 `v0.3.0`；把 `version_string()` 改回写死的 `"v0.3.0"`，该段立刻转红。
- **上行 stall 不再是无声地占着连接**（README 原第 8 条，roadmap V2-09 里「剩下的半条」）：`Content-Length` 承诺的请求体没发完时，此前既不报错也不回 `4xx` —— 连接一直挂到空闲计时器把它收走为止，而 nova 的空闲窗口是 120 s。代价是可攻击的：客户端不必多发一个字节，只要停下来就能占住一整条连接，并且从头到尾拿不到一个状态码。现在这段等待有自己的期限（30 s），到期回 `408 Request Timeout` + `Connection: close`。
  - **判定刻意是窄的**：请求头没发完、或 keep-alive 上单纯闲着，依旧静默关闭 —— 一个还没被提出的请求，谈不上超时。这部分是刻意不动的，不是没做完。
  - 实现在 flare（`ConnHandle.on_body_timeout()` 与 reactor 的定时器收割），nova 侧把 `read_body_timeout_ms=30_000` 显式写在 `app.mojo` 与 `graceful.mojo` 的 `ServerConfig` 里：值与 flare 的默认一致，但另外两个超时本来就写在那儿，读这段的人不该只看到一半。`TransportClient.from_app` 多了同名参数，默认取 nova 的生产值。
  - 钉子两面各一份：nova 侧 `tests/test_wire_protocol.mojo` 的 `case_a_stalled_body_is_answered_408`，连同反面对照 `case_a_kept_promise_is_served_not_refused`（少了它，把超时调小和把上传改坏就分不出来），以及上游 `../flare/tests/test_body_timeout_408.mojo`（7 例）。把 `_impatient_server` 的 `read_body_timeout_ms` 改回默认 30 s，nova 这条立刻转红。

### Changed

- 依赖窗口收紧为 `flare >=0.3.1,<0.4`（上面第二条的修复随 flare 0.3.1 发布）。nova 自身的 API 面无变化，无 Breaking。

### Docs

- README 第 8 条由「得不到明确答复」翻为「等待到期即答复」，并记录判定为什么必须窄；roadmap V2-09 结算它的「剩下的半条」。

## [4.1.2] - 2026-09-25 — 多进程 worker 自己共享端口（V2-18 的进程模型那一半真正可用）

### Added

- **`Nova.run` 替每个 app 决定要不要开 `SO_REUSEPORT`**：带 worker 标记的进程在 bind 前自己打开，HTTPS 路径同样生效 —— 此前只有自己传 `reuse_port=True` 的 app 能多进程跑。标记有两种写法：`--worker`（`spawn_workers` 写在子进程命令行上）与 `NOVA_WORKER=1`（`nova serve --workers N` 留给子进程的 env 标记 —— 那些子进程是普通的 `./app`，argv 里看不出自己是 worker）。`is_worker_mode()` 此前没有任何调用点，这次接上。
- `worker.spawn_workers` 现在也给子进程留 `NOVA_WORKER=1`，两条编排路径同一个判据。

### Fixed

- **多进程这条路此前实际只对自带 demo 可用**：`src/main.mojo` 一直是自己传 `reuse_port=True` 的，于是 `nova serve --workers 4` 拉它自己的 demo 一切正常，而任何第三方 app 的第 2 个 worker 直接 `AddressInUse` 退出 —— 这个缺口因此藏了很久。钉子落在 `tests/run_tests.sh` **§114**：带标记的两个进程都会回答同一个端口（`/who` 应答 PID，是**数出来**的而不是推断的），不带标记的第二个进程连 bind 都做不到（这是对照，缺了它一个自己开了 reuse port 的 app 就能让前一条通过）；去掉 `app.mojo` 里那个 `or is_worker_mode()`，§114 立刻转红。

### Bench

- `scripts/bench_tls_lane.sh` 多了 `WORKERS=N`（多进程 × 三条派发车道）。100 并发 `-t4 -d10s`：串行 1→4 workers **3,612 → 7,636 QPS（2.11×）**，python lane **18,104 → 25,589（1.41×）**，raw lane 反而降（101,857 → 86,045，单进程已把这条车道跑满）。
  - ⚠️ **这批绝对值不可引用**：采集时同机 load average 冲到 **17.45**（8 核），同样的 python lane 单进程在机器空闲的日子测得 27,066（见 benchmarks 4.1.0 节）—— 差的就是噪声。本次数字只作**同轮内的形状比较**；干净的绝对 TLS 基线仍待空闲机器重采（V2-18「测量留下的两个待办」第 ① 条，未结算）。

### Docs

- `docs/benchmarks.md` 新增「4.1.2：多进程 × 并发派发」（含表格与上面那条污染说明）。
- `src/nova/concurrent.mojo` 里多进程用法的命令一直是错的（写的是 `nova run --workers N`，实际是 `nova serve`） —— 顺手更正，并补上 `SO_REUSEPORT` 由谁决定、谁需要自己传。
- roadmap V2-18 标注进程模型那一半已接线，并记下它为什么能藏这么久。

## [4.1.1] - 2026-09-24 — 修 4.1.0 的包在干净环境起不来（JIT 找不到 Python 符号）

### Fixed

- **4.1.0 的发布包里，TLS 并发派发直接退出**：`JIT session error: Symbols not found: [PyEval_SaveThread, PyGILState_Ensure, PyGILState_Release]`。三个 CPython C-API 是用 `external_call` 引的，而它的符号在 **JIT 物化时**解析 —— 那一刻还没有任何东西加载 libpython；源码树里 libpython 在链接行上，所以本地永远是绿的。改用运行时 `dlopen` 解析（那时 Python 互操作已经把它加载了）。
  - **影响面（干净环境实测）**：`ssl_concurrent=True` 的**全部**用法起不来，含 3.3.0 的 raw lane —— 对 raw lane 用户是 4.1.0 引入的**回归**。串行 TLS（`ssl_concurrent` 不传）与明文 app 实测均正常。
  - **教训**：源码树编译通过 ≠ 包能跑。发布后必须在干净环境（`pixi add nova` 的透明项目）里冒烟一次，这正是 4.1.0 漏掉的那一步。已写进 `docs/release.md` 第 6 步（含正确的 `pixi project channel add` 写法与 mojo 主版本钉住）。

### 流程

- 门禁：全量测试 **127 passed / 1 failed**，失败项是段 82 `Offloaded raw lane`（本机已知的负载下 flaky），单独重跑 2/2 绿 ⇒ 等价基线 128/0；零警告门禁 **PASS**（`external_call` 只剩 `setsockopt` / `poll` 这类 libc 符号，干净环境本就有，与 Python 符号不同源）。
- 干净环境复验（`/tmp/nova_smoke_41`，`nova 4.1.1 hb0f4dca_0`）：python lane 8 并发 **8/8 200**、raw lane 并发 **200**（回归已修）、串行 TLS **200**。
- 包 `nova-4.1.1-hb0f4dca_0.conda` 已上传 mojo-force 并进索引（`repodata.json` 中 `4.1.0` / `4.1.1` 并列）；tag `v4.1.1` 在远端。

## [4.1.0] - 2026-09-24 — 并发派发也能服务普通路由（V2-18 剩下的那一半）

3.3.0 的 `ssl_concurrent=True` 让 TLS 连接不再互相阻塞，但只放行「全部路由都是 raw」的 app：普通路由
要构造 `NovaRequest` 与 DI scope，两者都进 CPython，而连接线程里的 `PyGILState_Ensure` 会等一个 accept
循环从未放手的 GIL —— 表现是**永远不应答**，所以当时直接拒绝。这一版给普通路由一个出口。

### Added

- **`ssl_concurrent_python=True`：普通路由也能跑在并发派发上**（V2-18 剩下的那一半）。3.3.0 的
  `ssl_concurrent=True` 把每条已建立的 TLS 连接交给一个线程，但只放行「全部 raw 路由」的 app —— 普通
  路由要构造 `NovaRequest` 与 DI scope，两者都进 CPython，而连接线程里的 `PyGILState_Ensure` 会一直
  等一个 accept 循环从未放手的 GIL：**表现是永远不应答，不是变慢**，所以当时直接拒绝。现在加上这个
  开关，accept 循环在派发前 `PyEval_SaveThread()` 放手，每个连接线程自己取 GIL，普通路由于是也能
  离开串行循环（段 113 实测：8 个并发客户端 8/8 拿到 200）。
  - **默认不变**：不传这个开关，普通路由仍然在启动时被拒绝（错误信息会指向它），raw app 的行为
    一行没动。
  - **代价由调用方承担，Nova 检查不了**：处理会在真正进入 Python 的地方串行在 GIL 上；handler 是
    所有连接线程共用的同一个对象，凡是按请求改写的状态都得自己加锁。

## [4.0.0] - 2026-09-24 — 任务队列默认可靠（V2-17 剩下的那一半）

`TaskBroker` 的 `consume` 过去是 `BRPOP`：消息一弹出就离开队列，于是 worker 中途被杀、被 SIGKILL、
或 handler 抛错时，那条任务**永久消失** —— 队列、DLQ 和之后的每次 `consume` 都坚持它从不存在。**现在
默认换成 reserve → ack**：取走的任务留在服务端，ack 之后才真正离开；可见性超时到期仍未 ack 的，会被
回收并重新投递同一个 id。3.2.0 已经给出 `reliable=True`，这一次翻的是默认值。

### Breaking Changes

- **`TaskBroker` 的 `reliable` 默认由 `False` 翻成 `True`**（`__init__` 与 `connect` 都改了）。受影响
  的只有依赖「弹出即删」的那部分代码，而且影响的方向是「任务不再消失」：
  - **迁移**：`handler` 必须幂等。可靠路径自 3.1.0 起就是 at-least-once（未 ack 会被重新投递），这次
    只是让它成为默认；handler 已经幂等的代码升级后无感。
  - **迁移**：计数语义变了 —— `pending()` 不再因为「被取走」降到 0，在飞的任务改由 `inflight()` 观测。
    用 `pending()` 判断「是否已消费完」的运维脚本请改成 `pending() + inflight()`。
  - **迁移**：两条路径的键空间不共用（可靠路径用 `<queue>:r*`），升级瞬间旧队列里未消费的任务不会被
    新默认看到 —— 升级前先排空，或临时 `reliable=False` 把存量消费完再切过去。
  - **退回旧行为**：`TaskBroker.connect(host, port, reliable=False)`，语义与 4.0.0 之前完全一致。

### Fixed

- **`QueueWorker` 在可靠 broker 上补上 ack**：handler 返回 True 过去是「什么都不做」（普通路径下 BRPOP
  已经把消息删了），而可靠路径下任务只是被 reserve —— 不 ack 的话，它会在 lease 到期后被重新投递，或者
  在没有回收扫描者时永久卡在 in-flight。现在处理成功会调 `ack`，`QueueWorker` 的可观察语义一字不变
  （处理完即离开队列），同时拿到「worker 中途被杀不丢任务」。

### Changed

- `TaskBroker.__init__` / `TaskBroker.connect` 的 `reliable` 默认改为 `True`；模块 docstring 与两处
  docstring 同步。
- `QueueWorker` 的 docstring 写明：可靠 broker 上的「已确认」是一次真的 `ack`。
- `docs/redis.md` 的队列语义、`docs/worker.md` 的后端表格、roadmap V2-17 条目全部改到新默认。

### Tests

- §112（`tests/test_broker_reliable_switch.mojo`）：「不传参的 broker 是可靠的」是正向钉子；
  「`reliable=False` 消费后 `inflight()` 仍为 0」守住旧路径；新增「`QueueWorker` 处理后 `inflight()`
  归 0」钉住这次补的 ack。
- §103（`tests/test_known_gaps.mojo`）：BRPOP 丢消息那条缺口钉子已删除 —— 缺口闭合，事实搬进 §112。

## [3.3.0] - 2026-09-24 — HTTPS 并发派发（V2-18 的前一半）

`serve_tls` 一次只推进一条连接：accept → 握手 → 处理 → 下一个。一个慢的 —— 或者只是 keep-alive
上闲置的 —— peer 会拖住排在它后面的每一个客户端：2026-09-23 实测 400 并发 1,018 QPS，且并发越高
吞吐越低。**现在可以关掉这条串行循环**：`ssl_concurrent=True` 把 accept 与握手留在循环里（握手短、
已有超时兜底，也保证共享的 OpenSSL 上下文仍只被一条线程碰到），把**已建立的连接交给线程**。默认
关闭 ⇒ 老代码一字不变。

### Added

- `Nova.run(..., ssl_concurrent=True)` / `serve_tls(..., concurrent=True)`：连接派发到线程。raw
  lane 的 app 实测 **2,938 → 127,426 QPS**（1 worker，`-t8 -c400 -d10s`，中位数；同一台机器、
  同一张证书、同一支 wrk）。
- **闸门**：只有「全部路由都是 raw（`app.raw_get`）+ 没有中间件 / hook / 静态挂载 / 异常处理器」
  的 app 能开。普通路由要构造 `NovaRequest` 与 DI scope，两者都会进 Python，而 Mojo 线程里碰
  Python 是**挂死**而不是报错 —— 不满足条件时 `Nova.run` 直接抛错，而不是让服务起来之后永远不
  应答（这一条是实测出来的：去掉闸门的变异让 §113 挂死到被超时杀掉）。

### Tests

- 新增 `tests/test_tls_concurrent.mojo`（`run_tests.sh` §113）与 `tests/tls_concurrent_client.py`。
  同一探针跑两个子进程（一个并发、一个串行）：并发服务器上，一个 peer 卡在 2 秒 handler 里时，
  第二个客户端 **212 ms** 拿到应答；串行对照 **11,659 ms**。对照组是必须的 —— 否则「第二个客户端
  很快」在慢路由其实不慢时也会通过。两条变异各自转红：去掉派发 ⇒ 并发服务器也变 11.6s；去掉闸门
  ⇒ 本段挂死。
- 客户端 helper 只在**主线程**调用：被测的性质正是「连接线程不能碰 Python」。

### Changed

- 无。默认仍是串行循环；公开 API 只是多了两个默认关闭的参数。

> 读数字请注意：1,018 与 127,426 **不是同一个 app** —— 前者是普通路由的 harness app，后者是
> raw lane 的 app，而 lane 本身就快（同样串行：raw 2,938 vs 普通路由 1,073）。43× 说的是
> 「raw lane 内 并发 vs 串行」。见 `docs/benchmarks.md`「3.3.0 之后：并发派发」。

## [3.2.0] - 2026-09-24 — 任务队列：可靠路径可按 broker 选（V2-17 的剩下半边）

3.1 给队列加了一条并行的可靠路径（`enqueue_reliable` / `reserve` / `ack`），但「默认那条路仍然会丢」没有变
—— 换掉 `consume` 的默认语义是行为变更，本版本也不做。**3.2 做的是把「会不会丢」变成建 broker 时的一个
选择**：`TaskBroker(reliable=True)` 让 `enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` 这些
**同名方法**整条改走 reserve → ack，调用方一行不改；不传就与 3.1 逐字一致。新代码应当传它（配
`ReliableQueueWorker`），老代码看不到任何差别 —— 本次没有 Breaking Changes 小结块。

### Added

- **`TaskBroker` 的可靠开关（V2-17 的剩下半边）**：`TaskBroker(reliable=True)`，或
  `TaskBroker.connect(host, port, reliable=True)`；`is_reliable()` 可读回。开启后：
  - `enqueue` = `enqueue_reliable`（正文入库，就绪列表只有 id）
  - `consume` = `reserve`（取走但**不删除**；未 ack 的会被 `reclaim_expired` 回收重投）
  - `retry_or_dlq` = `fail_reliable`（同一套 DLQ 与记账规则）
  - `pending` = `pending_reliable`（数就绪列表，不含已取走的）
  - `flush` 连带清掉可靠那套键
- `consume` 新增 `visibility_timeout_sec: Int = 30` 参数（只在可靠模式下生效，默认值与 `reserve` 一致）。

### Tests

- 新增 `tests/test_broker_reliable_switch.mojo`（`run_tests.sh` §112，25 条断言，自带一次性 redis）。
  最关键的是那条**反向钉子**：默认 broker 消费后 `pending()` 归零且 `inflight()` 仍为 0 —— 即默认没有被
  悄悄翻掉；其余钉住委派生效（未 ack 的任务超时后以**同一个 id** 回来、`retry_or_dlq` 进共享 DLQ、
  `flush` 清两套键、两条路径的键空间互相看不见）。两条变异各自精准转红：去掉 `consume` 的委派 →
  `consume returns the task`；把默认改成 `True` → `default broker reports not-reliable`。

## [3.1.0] - 2026-09-23 — 跨进程扇出的三块拼图补齐（事件总线 / SSE 重放 / WS 房间）+ 可靠任务队列

3.0（四条安全默认值翻转）之后的第一个 MINOR，装的是「多 worker 下跨进程那半边」的收口：事件总线有了能出
本机的 Redis 后端、SSE 的重放缓冲能把别的 worker 见过的事件补齐、**WS 房间第一次能跨 worker 扇出**
（`WsRoomBus`，为此上游 flare 0.3 给 hub 加了周期回调），外加任务队列的可靠 reserve → ack 路径。四者
都是加法：既有 API 一行未改，不启用就与 3.0 逐字一致 —— 本次没有 Breaking Changes 小结块。

### Added

- **可靠任务队列：`TaskBroker` 的 reserve → ack 路径（V2-17 的加法半边）**。`enqueue` / `consume` 是 `BRPOP`
  —— 消息弹出即离开队列，worker 中途死掉任务就永久消失。要修它有两条路：换掉 `consume` 的默认语义（行为变更，
  留给下一个 MAJOR），或新增一条并行的可靠 API（加法）。**本次做的是后者**：
  - 新增 `TaskBroker.enqueue_reliable` / `reserve` / `ack` / `reclaim_expired` / `fail_reliable`
    / `pending_reliable` / `inflight` / `flush_reliable`，以及驱动它们的 `ReliableQueueWorker`
    （成功自动 ack，失败走 attempts 递增直至 DLQ）。
  - `RedisClient` 相应新增 `BRPOPLPUSH`（原子搬运，这是「不丢」的支点）与 `HSET` / `HGET` / `HDEL`。
  - 键是独立的 `<queue>:r*`（`<queue>:dlq` 两条路径共用，既有 DLQ 工具无需改动）；`consume` 与其调用点
    **一字未改**，所以本次 CHANGELOG 没有 Breaking Changes 小结块。
  - 三条失败路径都接住了：handler 失败 → 重试 / DLQ；worker 被 SIGKILL → 可见性超时后自动回收；
    worker 死在「取出」与「写 lease」之间 → 无 lease 的 id 同样按可回收处理（否则永久卡住）。
  - 两条限制写在 [docs/redis.md](docs/redis.md)「可靠队列」：`reclaim_expired` 非原子 ⇒ **at-least-once
    而非 exactly-once**（handler 要保持幂等）；`ack` 三步 ⇒ 最坏情况在 flight 里留下一个无正文的 id
    （宁可残留不可重复投递）。

- **跨 worker 事件总线的 Redis 后端：`nova.events.RedisBus`（Pub/Sub 扇出）**。多 worker 下进程内
  `EventBus` 的事件到不了别的 worker。此前唯一的答案是 `CrossProcessBus`（UDP 组播），代价是它出不了本机
  —— 组播是 link-local 的，跨网段既不转发也不保证。现在多一条：**同一套语义，走 Redis Pub/Sub**。
  - API 与 `CrossProcessBus` 同形（`on` / `off` / `publish` / `handler_count`，处理器签名也一致），
    所以同一个回调可以三处共用，换运输方式只改构造那一行。
  - `RedisClient` 相应新增 `PUBLISH` / `SUBSCRIBE` / `UNSUBSCRIBE` / `PUBSUB NUMSUB`，以及
    `read_subscription(timeout_ms)`（服务端推送的唯一读口）与 `poll(2)` 支撑的非阻塞等待。
  - 两条诚实的限制已写进 [docs/events.md](docs/events.md)：① **Pub/Sub 不留存任何东西** ——
    与 UDP 版同为 at-most-once，接收方不在场就永远收不到（测试里钉了「后加入的订阅者看不到历史」）；
    ② **没有后台线程** —— 接收端是 Mojo socket 而 Mojo 1.0 无 `std.threading`，投递由调用方
    `poll_once` / `drain` 驱动（也可用 `TaskScheduler`）。代价是延迟，收获是接收路径不碰 Python，
    且 fan-out 可以确定性断言而不靠 sleep。
  - `RedisClient` 的数组解析现在接受**整数元素**：RESP2 的 SUBSCRIBE 确认是
    `["subscribe", <channel>, :count]`，count 是整数而不是 bulk string —— 此前会抛
    "unsupported nested array element"，也就是说 Pub/Sub 在这个客户端上根本起不来。

- **SSE 重放缓冲的跨 worker 补齐：`nova.http.sse_fanout.SseJournalFanOut`**。`SseJournal` 要求一进程一文件
  （两个进程同时 append 一个文件会把记录写坏），代价是**每份 journal 只知道它自己那个 worker 见过的事**：
  客户端重连落到另一个 worker 时，那边的 journal 没听过其余 worker 的事件 —— 重放会静默地少一段，而这正是
  journal 存在的意义要避免的。现在各 worker 仍各写各的文件（没有并发写），但记录经 `RedisBus` 广播，其他
  worker 收下后追加到自己的文件，于是每份都收敛成完整事件流。
  - `replay_after` **先 pump 再重放**：先重放再补齐，就是拿一个还不完整的 journal 回答客户端。
  - `RedisBus` 相应新增 `read_envelope(timeout_ms)`：只读不分发。handler 表是 Python 的，而投递终点要回到
    一个 **Mojo 对象**（journal），`poll_once` 那条分发路径够不着。
  - 绑定 `RedisBus` 而不是 UDP 那条，不是偏好：`CrossProcessBus` 的接收在 Python 线程里、直接调 Python 回调，
    没有能把消息交回 Mojo 的环节。
  - 两条限制照旧：**拉取式**（没人 pump 的这个 worker 会一直落后）、**at-most-once**（宕机期间发出的记录
    之后也补不回来，那个洞是永久的）。保留上限对远端记录一样生效 —— 它是有上限的兜底，不是完整历史。
  - **WS 房间当时没有一起做**：房间成员表只活在回调里，而回调之外 hub 没有任何周期出口 —— 一个完全静止的
    房间连「去看一眼」的机会都没有。本版 `WsRoomBus` 把这块补上了（见下一条）。顺手更正了一条会让人写出
    崩溃代码的文档建议：hub 回调跑在 flare 用 `pthread_create` 直接起的线程上，那里调 Python 会崩解释器
    （Python 3.14 实测），而 `CrossProcessBus` / `RedisBus` 的发送路径都走 Python socket / json ⇒ 两者都
    **不能**在 `on_open` / `on_message` / `on_close` 里用。原 `docs/websockets.md` 正是这么建议的，已改为
    回调里要用的得是纯 Mojo 通道（`RedisClient.publish` + `json.prelude`）—— `WsRoomBus` 走的正是这条路。

- **WS 房间的跨 worker 扇出：`nova.ws.WsRoomBus`**（本版主项）。房间成员表住在回调里，别处碰不到；而
  flare 的 hub 此前只有 `on_open` / `on_message` / `on_close`，**没有任何周期出口** —— 于是「别的 worker
  的房间有人在说话」这件事没有一个时刻能被观察到：回调只在有帧到达时发生，一个完全静止的房间连 pump 的
  机会都没有，而「A 房间的用户在说话、B 房间的用户在听」恰恰是聊天室的常态。要闭合它得先让 hub 有周期回调，
  所以这一条是跨仓库做的：
  - **上游 flare 0.3.0 给 `WsHubHandler` 加了 `on_tick`**（带默认 `pass` 实现 ⇒ 现有 handler 一行不用改，
    上游也不是 Breaking），由 owner 线程的 poll 循环按 `WsHubConfig.handler_tick_ms` 调用。**hub 级限流**：
    N 个 peer 共用一份 deadline，否则每周期回调 N 次（实测 3 peer 下 8 个 tick 从 408 ms 缩到 12 ms）；
    落在 handler 锁内所以能安全读写房间状态；抛出的异常被吞掉并打印（逃出循环等于断开一条无辜的连接）。
    ⚠️ **hub 没有 peer 时不 tick** —— 没有 owner 线程，就没有人去看 deadline。
  - nova 侧 `WsRoomBus` 包住一个 `WsRoom` 加两条 Redis 连接（RESP2 的订阅连接不能发命令，所以一条订阅、
    一条发命令），全程纯 Mojo：`RedisClient.publish` + `json.prelude` 写出，接收侧在 `on_tick` 里 `pump()`。
  - `say()` 本地先广播、再 publish；消息带 origin（`CLIENT ID`），`pump` 丢掉自己发的 —— 否则每条消息
    在本进程翻倍。
  - 必须 `WsHubConfig(handler_tick_ms=N)`：**默认 `0` = 关**，此时退化为普通房间，与 3.0 的行为逐字一致。

### Tests

- `tests/test_reliable_queue.mojo`（41 条断言），编排为 `tests/run_tests.sh` §66c、`pixi run test-reliable-queue`；
  其中「reserved 后不 ack → 可见性超时后同一个 id 被重新投递」即是 V2-17 原来的完成判据。
- `tests/test_redis_bus.mojo`，编排为 `tests/run_tests.sh` §66d、`pixi run test-redis-bus`：两个 worker 实例各自
  收到同一条广播（fan-out）、glob topic 匹配、`off` 与抛错处理器的隔离、`subscriber_count` 随 worker 进出变化、
  **后加入的订阅者看不到历史**（at-most-once 的钉子）、以及安静总线的轮询必须有界。
- `tests/test_redis_reply_parsing.mojo`（52 条断言），编排为 `tests/run_tests.sh` §108、`pixi run
  test-redis-parsing`：**不需要 redis-server** —— 回复是按字节伪造进 `socketpair` 再经 `RedisClient.from_fd`
  读回的，所以真服务端不会主动给你的那些形状（截断的 bulk、非法的长度、嵌套数组）恰好都能覆盖。钉住六种
  RESP2 形状、数组内各种标量元素的展平（就是 Pub/Sub 那个坑）、**嵌套数组必须报错而不是被误读**（静默误读会
  让连接错位，把下一条命令的答复算错）、畸形输入抛错、以及同一条流上两个回复按序读出。不完整的输入一律先
  挂断对端再解析 —— 读是阻塞的，否则「钉住抛错」的用例会变成挂住整个套件。已做变异验证（把整数展平改成空串，
  `integer element flattened to text` 如期变红）。
- `tests/test_sse_journal_fanout.mojo`（21 条断言），编排为 `tests/run_tests.sh` §109、`pixi run
  test-sse-fanout`：两个 journal 文件 + 两条总线代表两个 worker —— 记录从 A 到达 B、**重连落到 B 时能重放出
  A 的事件**（本模块存在的理由）、自己发的不会被重复追加、无 id 事件不广播、别的 topic 不会串进来、保留上限
  对远端记录同样生效、不 pump 就收不到、以及**宕机期间的记录永久补不回来**。

- `tests/test_wsroombus.mojo`（10 个用例），编排为 `tests/run_tests.sh` §110、`pixi run test-wsroombus`：
  **既不需要 redis-server 也不需要真 hub** —— 订阅侧与命令侧的 RESP 回复都是按字节伪造进 `socketpair` 的，
  于是「远端来一条消息」可以确定性断言而不靠 sleep。钉住：远端消息落到房间、自己发的被丢掉（否则翻倍）、
  别的房间与畸形载荷不进、多条消息保持顺序、空 socket 立即返回、**pump 必须有界**（否则一次 `on_tick` 会被
  一条安静的流拖住）、`say()` 只 publish 一个文档、以及 `WsHubConfig(handler_tick_ms=...)` 真的传到了 hub
  配置上 —— 最后一条是「默认 0 = 关 ⇒ 退化为普通房间」的钉子；以及 `connect()` 在没有 Redis 时抛错而不是
  返回一个坏总线 —— 它同时也是唯一实例化 `connect()` 的地方：其余用例都用 `socketpair` 造总线，于是
  `connect()` 的 body 此前没有任何测试碰到过，一个「从 borrowed 参数转移」的编译错误就是这样一直藏到
  `mojo precompile nova`（不看调用方、只做类型检查）才现形的。

### Dependency

- 分发 run-dep 窗口 `flare >=0.2.0,<0.3` → `>=0.3.0,<0.4`：`WsHubHandler.on_tick` 是 `WsRoomBus` 的前提，
  hub 的周期回调只在这个版本里有。上游 flare 0.3.0 已发（prefix.dev `mojo-force`）；上游三个既有回调都带
  默认 `pass` 实现 ⇒ 加第四个不是 Breaking，本版也不是。

## [3.0.0] - 2026-09-23 — 四条安全默认值翻转（V2-15）

2.0（前一天）之后的第二个 MAJOR，只装一件事：四条「能开但默认不开」的安全默认值现在默认都开。四条退出开关
全部留在原地，角色从「开启」变成「关闭」—— 翻转不是单行道，这也钉在测试里（`_flipped_defaults_have_opt_outs`）。

### Breaking Changes

- **四条安全默认值翻转（V2-15）**：会话 cookie 的 `Secure`、`production()` 的 CSP、CSRF token 的常量时间
  比较、JWT 的 `nbf` 校验。四条过去都属于「文档没承诺、默认不开」，分开看每条都像可以直接改对的，合起来是
  「默认值翻转」这一类 —— 一次 MAJOR 说清四条怎么迁，比四条 MINOR 各震一次便宜。
  - **`SessionMiddleware` 的 `secure` 默认 False → True**（`mount_session` 与 `SessionConfig` 同步）：
    `HttpOnly` 与 `SameSite=Lax` 早就默认开，只有它例外。**迁移**：纯 HTTP 的开发环境（含 `localhost`）
    会收不到会话 cookie —— 浏览器不回传，表现为「登录不上」；本地开发显式 `secure=False`。
  - **`SecurityHeadersConfig.production()` 现在下发 CSP**：默认是 `DEFAULT_CSP`
    （`default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'self'`），
    即「不需要知道应用长什么样就能下发的最严策略」。**迁移**：内联 `<script>` / `<style>` 与 CDN 资源会被挡掉
    （`default-src` 覆盖 `script-src`，这是它值得发的那半边） —— 传自己的 `csp` 替换，或 `csp=""` 回到无 CSP。
    注意**只有 `production()` 预设带默认 CSP**：`SecurityHeadersConfig()` 与 `permissive()` 仍然空着。
  - **`CsrfConfig.constant_time` 默认 False → True**：比较不再随第一个不同字节的位置提前退出，计时测不出
    token。这一条改的**只是耗时** —— 两种写法对每个输入给出同样的答案，不是「某些 token 从有效变无效」。
  - **`jwt_verify` / `jwt_verify_json` 的 `verify_nbf` 默认 False → True**：`exp` 之外连 `nbf` 一起校验，
    于是「明天才生效」的 token 今天不再被接受（此前只有 `exp` 有人读）。**迁移**：要旧行为就传 `verify_nbf=False`。

### Tests

- `tests/test_known_gaps.mojo`：CSP / `secure` / `nbf` 三条钉子删掉（它们写着「修好了就删」），BRPOP 那条
  属 V2-17、留着；开关部分改名 `_flipped_defaults_have_opt_outs`，钉的是「退得回去」。
- 事实搬进各自模块的测试：`tests/test_security.mojo` 11 → 13（`test_sh_production_ships_a_csp_by_default`、
  `test_csrf_compares_in_constant_time_by_default`）、`tests/test_session.mojo` 新增第 10 组（cookie 带
  `Secure`，`secure=False` 摘掉）、`tests/test_jwt.mojo` 12 → 13（`test_nbf_is_enforced_by_default`）。
  **三组变异各自精准转红**（CSP 与常量时间翻回旧值 / `secure` 翻回 False / `verify_nbf` 翻回 False）。

## [2.1.0] - 2026-09-23 — 判据从「推断」改成「声明」（V2-10）+ `req.scope` 成为文档第一选择（V2-03）

### Added

- **路由可以声明自己是纯的（V2-10）**：`app.get` / `post` / `put` / `delete` / `patch` / `options` / `head` /
  `any(..., python_free=True)`，以及 `Router.add_route(...)` 上的同一个形参；`Router` 因此多了 `pure`
  （按 `handler_idx` 记承诺）、`undeclared_routes()` 与 `declares_pure(method, path)`。Nova 看不进一个随手写的
  闭包，所以「这条路由碰不碰 Python」只能由写它的人回答 —— 这是本条的设计决定，不是省事的写法。
- **`DEFAULT_CSP`**（`nova.middlewares.configs`）：`production()` 现在默认下发的那条策略（见 3.0.0 的 Breaking）。

### Changed

- **`serves_python()` / `python_free()` 不再是「有一个普通 handler 就真」**：应用级 `serves_python()` 现在是
  「装了中间件 / before-after hook / 静态挂载 / 自定义异常处理器，或存在没做承诺的普通路由」；每请求的
  `python_free(method, url)` 多一条出口 —— **该路由声明了纯、且应用没装那四类部件**（它们不管命中哪条路由
  都会跑，承诺管不到它们）。于是「只有普通路由的应用」第一次能拿到 `False`：改之前那是不可能的，除非整个
  应用只有 raw 路由。HTTP/3 反应器据此决定要不要取 GIL，所以收益是可观的每请求一次握手。
  ⚠️ **判错方向的代价没变**：在裸 pthread 上一个错误的「纯」是段错误而不是能捕获的异常，所以怀疑一律朝
  「持 GIL」那一侧倒 —— 承诺覆盖不到的部件一律让整个判定退回保守。
- **没有动的两处（`build_scope_dict` / `http/streaming`）**：前者只有**装了 DI 的请求**才跑，后者只有**用了
  SSE** 才碰 Python 的 `queue` / `threading`，两者都不在默认路径上；清掉它们得先把这两个 Python 模块换成
  Mojo 等价物（Mojo 1.0 没有 `std.threading` / `std.sync`），收益不在这里。

### Docs

- `docs/di.md`：开头就是「请求作用域：先选 `req.scope`」—— 两张袋子的对照表（碰不碰 CPython、什么时候建、
  典型用途），`req.di` 只留给「值本身就是 Python 对象」的那半边（V2-03 的文档半边）。
- `docs/sessions.md` 的默认表 `secure` 改 `true` 并写明本地开发的退法；`docs/http3.md` / `docs/openapi.md` /
  `docs/slow-endpoints.md` 里「何时持 GIL」的判据补上声明式纯度那一半。
- `docs/plans/roadmap-v2.md` / `v2-release-scope.md`：V2-03 / V2-10 / V2-15 结算为已落地，**V2-17（任务队列
  ack）与 V2-18（TLS 并发 accept）判定延后** —— 前者要改 `consume` 的默认语义、后者要动进程模型（与
  「`--workers` 的 TLS 形态」同一件事），都不属于 2.0，随下一个 MAJOR；README 已知缺口第 3 / 4 条同步措辞。

### Tests

- `tests/test_python_free_lane.mojo` 7 → 10（声明即纯 / 掺一条未声明的就把应用拉回 Python-bound 而声明过的
  那条仍然纯 / 挂一个 hook 则承诺作废）。**变异**（`add_route` 无视 `python_free`）精准转红。

## [2.0.0] - 2026-09-22 — 三条 🟥 必做收口：默认错误形状 → RFC 9457（V2-01）、A2A task 存储脱 dict（V2-13）、graphql resolver 返回值契约（V2-14）

自 1.0.0（2026-09-07）冻结 API 以来的第一个 MAJOR。三条 🟥 都是「默认形状与返回值契约」，可以合并讲成一次迁移：
**错误体默认换形状、A2A task 不再是 dict、graphql resolver 要声明返回类型**。迁移逐条见[迁移指南](docs/migration-guide.md)与 roadmap 的 V2 清单。

### Breaking Changes

- **中间件「配置键」通道整体移除**：`MiddlewareHandler` 的第三个 `config_key` 形参、
  `Pipeline.current_config_key()` 与 `nova.middlewares._config`（`_mw_config_store` /
  `_mw_config_get` / `_next_id`）一并删除，连同一个词未提地留下它们会让新手误以为还有两套
  写法。受影响面只限于**照 `docs/middleware.md` 旧小节写过的第三方中间件**——框架自带中间件
  的用法（`CompressionMiddleware()` 之类）一字未改。迁移是两行：`install()` 里把配置包进
  `middleware_config_<name>()` 交给 handler，请求侧换成 `pipeline.cfg()`（同样须在
  `next()` 之前读）；详见 `docs/middleware.md`「带配置的中间件」。之所以算破坏而不是顺手删：
  这三个名字曾在公开文档里出现。留它的代价是每次路过都要解释两句为什么不能用。

- **DI 的 `db` 通道不再复用 Python 连接**：`di_get_engine()` 原先拿 `di["db"]` 里的
  `sqlite3.Connection` 重建 Engine，现在只用其中的 `db_path` 自己开一条 FFI 连接（元组
  形状不变，第 0 个元素被忽略）。影响面：**文件库**仍能读到同一份数据，但事务不再跨
  scope 共享；**`:memory:`** 变成「每个 engine 一份」，第二个 scope 拿到的是全新的空库。
  依赖「多 scope 共享同一内存库」的代码要改成文件库（临时文件亦可），或改用自己的连接对象。

- **`req.di` / `req.di_overrides` 不再默认是空 dict（延迟物化）**：这两个字段过去在
  `NovaRequest.__init__` 里无条件建成 Python dict——**没装任何 DI 的应用也每请求照付两次 Python
  分配**，而 H3 的 raw 车道还得为这一行专门拿一次 GIL。现在它们初始化为 `None`，由
  `di_ensure()` / `di_ensure_overrides()`（DI 中间件走 `di_install`）在第一次真正需要时才建。
  受影响的是**绕过 DI、直接把 `req.di` 当日志/暂存字典用**的 handler：`req.di["k"]` 会撞在 `None`
  上（框架自带中间件不受影响——DI、session、i18n 都已改走 `di_ensure()`，且没挂 mount_session
  却调 `session_get()` 这类接线错误现在给的是具名错误而不是 `NoneType` 的事后崩溃）。迁移是一行：
  写之前先 `var di = req.di_ensure()`；只读不写的用新增的 `di_ready()` / `di_overrides_ready()`
  问一句。换来的边界写在 Performance 里：**不装 DI、不用 session/i18n 的应用，请求路径上的
  Python 调用为零**。

- **A2A 的两个纯 wire 响应改用 `json.Value` 构造，印刷形态随之变紧凑**：`POST {path}/tasks`
  的回复与 `GET {path}/tasks/{id}/stream` 的四个 SSE 帧，原本是 Python dict 拼好再经
  `json.dumps` 输出，现在是 `json.Value`。每条请求从零拼出、不承担存储职责，因此按 V2-13 的
  判定属于「可以早动的一半」。**打印出来的字节变了**：`dumps(Value)` 不带分隔符空白
  （`{"task_id":"x"}` 而非 `{"task_id": "x"}`），且非 ASCII 按 UTF-8 直出、不再转义成
  `\uXXXX`（Python `json.dumps` 默认 `ensure_ascii=True`）。两者是**同一份 JSON 文档** ——
  转义策略经实测逐字符相同（引号、反斜杠、换行、制表、U+0000–U+001F 的 `\u00XX` 全部一致，
  且均能 round-trip 回来），所以任何 JSON 解析器读到的数据一字未变。受影响的是把响应体当
  **字符串**处理的代码：`body.find('"status": "completed"')` 这种依赖 Python 分隔符的子串
  查找会落空。迁移是改为解析后比较（框架自己的测试就是这么改的，见 `tests/test_a2a_http.mojo`）。
  之所以计为破坏而不是实现细节：HTTP 响应体的字节是客户端可直接观测的面，而 1.0 起的行为
  承诺只允许在 MAJOR 上改它。task 详情（`GET .../tasks/{id}`）与 agent card 本次未动 ——
  它们由存储侧的 Python dict 序列化，留到 V2-13 的本体一起切换。

- **graphql 的三个 http 级错误响应改用 `json.Value` 构造（印刷形态随之变紧凑）**：空 body（`Empty request
  body`）、body 不是 JSON（`Invalid JSON body`）、缺 query 字段（`Missing 'query' field`）这三条 400 的响应体，
  原先是 Python dict 经 `json.dumps` 输出，现在是 `json.Value`。这是 V2-14 里能在 1.x 脱离 Python dict 的
  那一半 —— 信封每请求从零拼出、不含 resolver 数据；含 `data` 的那些信封本次未动，理由是实测会变慢 23%（见
  `docs/plans/roadmap-v2.md`）。**打印出来的字节只有一处变化**：分隔符不再带空白，
  `{"errors":[{"message":"..."}]}` 取代了 `{"errors": [{"message": "..."}]}`；这一路的 `_gql_json` 本就带
  `ensure_ascii=False`，所以非 ASCII 的处理与以前一致。同一份 JSON 文档，一串空白的区别。受影响的是把响应体当
  **字符串**处理的代码（子串查找依赖了 Python 的分隔符），迁移动作是改为解析后取值 —— 例见
  `tests/test_graphql_http.mojo` 里的 `_assert_error_envelope`。

- **`/docs` 与 `/openapi.json` 不再默认出现：`run()` 只挂载应用显式要的两条**（V2-04）。过去
  `Nova()` 一跑起来，这两条路由就在那里 —— 任何人都能访问到**应用根本没注册过**的路径，而它们在
  本地只是一句「已自动挂载」的日志。现在默认不挂，开启有两道门：`app.enable_openapi_docs()` 让
  `run()` 在绑定端口之前挂载（文档快照因此覆盖**全部**路由，与注册顺序无关），`app.mount_openapi_docs()`
  则在调用这一行时就挂载（快照只覆盖此前注册的那些，`TestClient` 不跑 `run()`，所以测试用它）。
  `app.disable_openapi_docs()` 保留下来作为开关的另一半 —— 默认已经关闭，它只是让这对 API 读起来对称。
  代价这次写在明处：这两条是**普通路由**，文档快照存在进程级字典里，挂上它们 `python_free()` 对整个
  应用转为假 —— 而那是 HTTP/3 反应器要不要取 GIL 的依据（[docs/http3.md](docs/http3.md)）。一个调试用的
  挂载点不该让这个判定默认失守，这正是把默认值翻过来的直接理由，两侧都由
  `tests/test_python_free_lane.mojo` 末尾两个用例钉住。**迁移**：依赖开箱即用 `/docs` 的应用在启动前
  补一行 `app.enable_openapi_docs()`；原本写着 `app.disable_openapi_docs()` 的，删掉即可；把这两条
  路径当作健康探针或监控目标的，要么改成自己挂一个 handler，要么明确开启托管。

- **限流的 `rate` 现在真的参与判定**（V2-06）：过去请求路径只读 `burst`，窗口固定 1 秒，`rate` 存进
  `RateLimitConfig` 却没有任何一处取用它 —— 那时真正的「每秒上限」是 `burst`，调 `rate` 不改变任何行为。
  现在是真正的令牌桶：令牌按纳秒记账，每次请求先按「距上次记账 × `rate`」补桶（补到 `burst` 为止），再用一次
  compare-exchange 花掉一个，花不掉才回 429。**稳态放行速度 = `rate`，背靠背能过多少 = `burst`**，于是
  `rate=100, burst=20` 的稳态从约 20/s 变成 100/s（突发仍是 20），而把 `rate` 调小的应用会更早被拒 —— 两个方向
  都是行为变更，因此随 MAJOR 出。同一条里 `per_client=True` 成为显式开关：默认仍是全进程一个桶，打开后按
  `client_ip()` 分桶（反代后面必须 `set_trusted_proxies(...)`，否则所有请求都是代理那一个 IP），桶放在固定 64 槽
  的表里 —— 同时活跃的不同客户端超过槽位就会有人被挤掉，所以按 API key / 租户的精确限流仍然要放到 Redis 或自己
  写中间件。**没有提供按请求头分桶**：中间件只看得见 `NovaRequest` 携带的那份头部白名单，一个没被抓进来的头部
  会把所有客户端悄悄塞进同一个桶，同时看起来是「配好了」。`Retry-After: 1` 的值没变，但这次是算出来的 —— 请求
  只在桶里不足一个令牌时被拒，而 `rate >= 1` 时一秒必然补回一个。**迁移**：一直把 `burst` 当每秒上限用的部署，
  把那个数字搬到 `rate`；反过来，如果依赖「调 `rate` 不起作用」而按 `burst` 调过，现在需要重新量一遍。断言见
  `tests/test_middlewares.mojo`（`rate` 那两条用手工时钟钉住快慢两侧）。

- **路径存在而方法没注册：从 `404` 改为 `405`，并必带 `Allow`**（V2-02）：路由 trie 命中失败时过去
  不区分两种未命中，都掉到 `dispatch()` 里同一句 `not_found(...)` —— 客户端读到的是同一个 404，既看不出
  是路写错了还是动词写错了。现在按「这条**路径**注册过哪些方法」分开回答：路径本身没注册仍是 `404`（且
  **不带** `Allow`），路径在而动词不在则是 `405` + `Allow: GET, POST`（RFC 9110 §15.5.6 让 `Allow`
  成为 405 的必带头部 —— 只说「不许」不说「哪些许」，客户端只能挨个动词试过去）。三条口径：`Allow`
  同时算上 raw 车道（`app.raw_get` 注册的路径也算存在）、同一动词只列一次（两条车道各注册一次 GET 不会
  列出两个）、顺序规范化为 `GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, TRACE` 而不是注册顺序 ——
  同一张路由表必须给出逐字节相同的头部。洋葱路径上 `Allow` 由管道**收尾**装上：中间件先看到请求（CORS
  预检就靠这个机会），所以 405 也照常穿过压缩 / 安全头 / after 钩子，而不是绕过它们直接返回。
  **迁移**：把「响应是 404」当作「动词写错了」来判断的客户端与测试要改判 —— 这恰恰是这次要说清的那件事；
  反过来，只想问「有没有这条路」的代码应当检查 `Allow` 是否为空，而不是假定 404 == 方法不对。服务端不用
  动，除了两处边界：`app.any` 注册的路径照旧（通配命中，轮不到 405）；**HEAD 是例外** —— Nova 没有隐式的
  `HEAD → GET` 映射（`app.head` 是单独注册，与本次无关），所以 GET-only 的路径挨 `HEAD` 拿到的是
  `405` + `Allow: GET`，与改之前拿 404 一致地「不满足」。这一条若要做，是另一次的活。

- **框架自己的错误默认改成 RFC 9457 `application/problem+json`（V2-01）**：过去不挂中间件时各处给的是
  各自手写的 body —— 异常处理器 `{"status":404,"detail":"..."}`、recovery `{"error":"Internal Server Error"}`、
  限流 `{"error":"Too Many Requests"}`、CSRF `{"error":"CSRF token missing or invalid"}`、校验
  `{"detail":[...]}`、路由不匹配的 404 连 body 都没有；`ProblemDetailsMiddleware` 能统一「流经它这一层」的这些，
  但装错顺序就有改写不到的响应。现在改的是**生产端**：四处各自产出 problem 文档，不挂中间件也是 ——
  404/405/413/503 走 `_default_error_response`，422 的字段数组挪进 `errors` 扩展成员（单条时 msg 也进 `detail`），
  500 由 recovery 产出（`include_detail` 依旧控制 detail 是否出现），429 与 CSRF 的 403 由拒绝它们的中间件自己产出。
  路由不匹配那条特殊：管道 terminal 是 `raises thin`，一次字符串拼接都干不了，body 只能在最外层中间件返回之后
  由 dispatcher 补上（`_ensure_problem_body`）——这也是为什么回退要一起把形状标志传给 handler。
  形状从此**不再由装配顺序决定**：CSRF 装在 problem 内侧或外侧，403 的 body 逐字节相同。
  **handler 自己写的响应体不会被改动**，要连它一起统一照旧挂 `ProblemDetailsMiddleware`（职责从「开启」翻转为
  「改写」，并新增「把 instance 事后擦掉」的能力：`strip_instance`）。**迁移**：客户端解析错误体的一处
  （三种字段统一成 `detail`），以及不想动客户端就一句 `app.use_legacy_error_bodies()` 回退 —— 诚实边界是 1.x
  从来没有单一形状，回退给的是统一形状 `{"status":N,"detail":...}`，逐字节复刻得自己接管那个状态码。
  测试：`tests/test_problem_details.mojo` 新增 3 例（裸应用四类错误同形 / 两种安装顺序逐字节相同 /
  回退后回到旧形状），并删除 `case_rejections_escape_when_problem_is_inside` —— 它钉的正是这次拆掉的顺序依赖。

- **A2A 的 task 存储不再是 Python dict（V2-13）**：`A2AAgent.tasks` 从「挂在 `sys` 上的一个 Python dict」
  换成 Mojo 的 `TaskTable`（`nova.a2a.types`：`unsafe_alloc` 出来的堆单元，拷贝共享同一个单元，进程期内不释放）；
  `Task` 的 `history` / `artifacts` 由 Python list 换成 `List[json.Value]`，并新增 `messages`（对话轮次 ——
  此前只有 HTTP 层建的 task 带这个键，现在 task 文档一律带上）。`get_task()` 返回 `Task`
  （**副本**：改它不会动到存着的那份；1.x 返回的是存储里那个 dict，调用方等于在改共享状态），
  `list_tasks()` 返回 `List[Task]`。**共享引用语义保留了**：`mount()` 交给 HTTP 层的不再是 dict，而是单元的
  地址（一个 Python int），请求创建的 task 照旧出现在 `list_tasks()` 里。技能 handler 拿到的 task dict 也
  是渲染出来的副本，而契约里允许它挑的那个 `status` 由 `execute_skill` 读回 —— `input-required` 这类自设
  状态照旧不被 `completed` 覆盖。**迁移**：`task["history"]` → `task.history`（`List[Value]`，取字符串要
  `.string_value()`）；拿 `Task` 当 dict 用、或靠就地改 dict 推状态的代码，改调 `update_task_status()` /
  `add_artifact()` / `record_message()`。SSE 帧与 HTTP 响应现在出自同一个渲染器（`Task.to_value()`），
  Python 的 `json.dumps` 在这条路上只剩 card 一处。测试：`tests/test_a2a.mojo` 21/21（新增
  `test_task_store_is_mojo`：agent 的拷贝共享一张表 / `get_task` 是副本 / 监听器看到的 dict 与服务的文档同源），
  `tests/test_a2a_http.mojo` 补「请求建的 task 出现在 agent 的存储里」；两处变异（mount 发一张新表、
  不读回 handler 写的 status）各自精准转红。

- **GraphQL 的 resolver 返回值契约 + 错误元素形状统一（V2-14）**：
  ① **契约**：resolver 现在**返回该字段的数据，形式是 JSON 文档的字符串**（`'{"name": "ada"}'` / `'[1, 2]'` / `'42'` / `None` 表示 null）。执行器 `loads` 一次把它变成要带出去的值，**这条路径上不再有 Python 序列化器** —— 数据以 `json.Value` 走完过滤与组包，响应体由 `dumps` 产出。返回 Python dict / list 的旧写法仍然支持（1.x 形状，经 `json.dumps` 转换，结果相同但慢）；一个不是 JSON 文档的字符串就是它自身的字符串值（`return "Ada Lovelace"` 照旧可用）。嵌套的类型级 resolver 拿到的 `source_value` 仍是 Python 对象 —— 那是这条路上唯一一处必然的跨界往返。**迁移**：想走快路径就把 resolver 改成返回 JSON 字符串，不改也能跑。
  ② **错误元素**：引擎此前在 schema 路径上拼**裸字符串**，而 HTTP 层的 400 与 SSE 的 error 帧用的是 `{"message": ...}` **对象** —— 一种概念三种形状，而文档写的是裸字符串那个。现在统一为规范要的对象，字段级失败另带 `path`（`{"message": "Resolver error for field: boom", "path": ["boom"]}`）。**迁移**：`errors[0]` 从字符串变成对象，读消息要取 `errors[0]["message"]`。
  ③ 响应体现由 `json.Value` 渲染，分隔符紧凑（`"name":"World"` 而非 `"name": "World"`）；语义等价，但按字节匹配 `: ` 的代码要改成解析后比较。新增 `GraphQLSchema.execute_document()`（返回 `Value`，执行主体所在），`execute()` / `execute_operation()` 变成它上面的 Python dict 适配器。测试：`tests/test_graphql.mojo` 40 → 43（新增 String 契约 / 错误对象 / `execute_document`），`tests/test_graphql_http.mojo` 的字节级断言改成解析后比较；两处变异（不接受 String 返回值 / 错误回到裸字符串）各自精准转红。

## [1.1.0] - 2026-09-22 — 非破坏性批次（112 条：Changed 24 / Added 44 / Performance 7 / Fixed 24 / Tests 13）

2.0 的同批非破坏性部分先行：MINOR 严格向后兼容，不含上面那 11 条 Breaking。

### Changed

- **tasks:作业 id 计数器从 Python int 回到 Mojo `Int`**（`TaskScheduler._next_id`）。调度器的 jobs 表本身
  **搬不动**——调度循环是 `exec` 出来的 Python 线程代码，在锁里直接读写 `jobs.items()`/`job['next']`，
  与 pipeline worker 同属「Python 线程够不到 Mojo 单元」；`tasks/history` 的记录 dict 是为了
  `json.dumps` 序列化（按既有 json 策略等 V2）；`events/bus` 的回调表被 Python recv 线程用 `fnmatch`
  读取、且回调本身就是 Python 可调用 ⇒ 同样留在 Python。`test_task_scheduler` 5/5、
  `test_background_tasks` 10/10。

- **Agent 共享状态:``sys`` 上的两个 Python dict → Mojo 单元**（新增 `nova/agent/state_cell.mojo`,
  照 `nova.observability.registry` 的 metrics 先例:`unsafe_alloc` 堆单元 + 地址挂 `sys._nova_agent_cell`,
  单元永不释放,``_agent_store()``/``_approval_store()`` 统一为 `agent_cell()` 返回指针,
  ``_get_str/_get_int/_set`` 调用形态不变)。搬进 Mojo:配置读写、审批表(`ApprovalEntry`)、SSE 帧历史与
  订阅者列表。**审批门也脱了 Python**:engine 每工具调用一次的那个捕获 store 的 lambda 换成
  `ApprovalGate`(持单元指针 + 一次 Mojo 扫描)。`Agent.approval` 的 `PythonObject` 字段**保留未动**
  (它是 nova 顶层导出的冻结面,用户可赋自己的闭包)——HITL 安装时改启用新增的 `approval_gate`,
  未启用时 engine 仍走原 Python 回调。`test_agent` 20/20 保留了「自定义闭包」用例。

- **仍留在 Python 的两处(刻意)**:pipeline 的 `steps`/`runs`/`worker` —— worker 跑在
  ``ThreadPoolExecutor`` 里、够不到 Mojo 单元(它改为接收 runs 的引用,不再读 `sys._nova_agent`);
  SSE 订阅者的 `queue` —— 由 reactor 消费。两者现在由单元**持有**,不再是 `sys` 上的散装 dict。
  测试探针随实现更新(`test_agent_hitl`/`test_agent_persist`/`test_agent_http`/`test_agent_pipeline_http`);
  `test_agent_persist` 的重启恢复仍走 SQLite 惰性恢复(先 get 触发回退再判存在)。全量 118/0。

- **``SQLiteDriver``（nova.orm 公共导出）改为委托 libsqlite3 FFI 驱动**：名字与 ``connect(url)``
  调用面不变（测试面已钉 ``Engine(SQLiteDriver.connect(...))``），内部不再开 Python ``sqlite3`` 连接，
  WAL/外键与「无隐式事务管理」语义由 FFI 驱动提供。保住了旧实现那条刻意的修复——语句失败时先
  rollback 再抛错（FFI 驱动本身失败不回滚），避免把脏连接交回调用方。``test_orm``/``test_di``/
  ``test_devtools``/``test_migration_v2``/``test_rel_mig``/``test_package_facade`` 全绿。

- **`orm/sqlite_ffi` 内残留的 `ctypes.string_at` 清零**：错误消息改从 C 指针裸读
  （`String(unsafe_from_utf8=Span(...))`），省掉 `string_at` + `.decode("utf-8")` 两次 Python 往返；
  与 Python `sqlite3` 的错误文案逐字节一致（含 UTF-8 表名不乱码，活体验证三种错误）。同时删除已被
  `_read_rows_capi` 取代、无调用点的 `_read_row` 死路径（它是行读取里唯一用 `string_at` 的地方）。
  `_check_rc` 随之不再需要 `_PyHelpers` 参数。`test_sqlite_ffi` 全绿。

- **事件订阅 glob 与脚手架驼峰转换脱离 Python**：``EventBus`` 的 ``_glob_match`` 改为手写贪心回溯
  glob（``*``/``?``，19 例与 ``fnmatch`` 逐例一致；``fnmatch`` 的 ``[seq]`` 区间无使用场景，不支持并在
  docstring 标注）；``scaffold`` 的 ``_to_snake`` 改为字节级驼峰转换，与 ``re.sub(r"(?<!^)(?=[A-Z])", …)``
  逐字符一致（含 ``APIKey``→``a_p_i_key`` 这类忠实转换）。``bus.mojo`` 内嵌 Python 常驻线程源码里的
  ``fnmatch`` 属 Python 域内部，随 V2 第二层（线程调度重写）再动。Mojo 侧 ``fnmatch``/``re`` import 清零。
  ``test_event_bus``（10/10）、``test_event_bus_cross_process``（6/6）全绿。

- **PKCE 脱离 Python ``secrets``/``hashlib``/``base64``**：新增 `nova.security.sha256`（纯 Mojo FIPS 180-4
  实现——不链 libcrypto：conda 环境只有 ``libcrypto.so.3`` 无无版本符号链接，绑它会给每个构建加链接
  依赖），NIST/RFC 6234 向量（``abc``/空串/448 位/640 字节多块）与 Python ``hashlib`` 逐字节一致；
  ``pkce_verifier``/``pkce_challenge`` 改走 ``nova.core.rand.random_bytes`` + 手写 base64url（RFC 4648 §5
  无填充），**RFC 7636 附录 B 官方向量逐字节通过**；``uuid.mojo`` 里临时自带的随机源删除、改 import
  ``nova.core.rand``（发现已有实现，消重）。``test_mcp_oauth`` 全绿。

- **新增 `nova.core.datetime`，任务时间戳脱离 Python `datetime` 模块**：`now_utc_isoformat()`（与
  `datetime.now(timezone.utc).isoformat()` 逐字节同形——微秒 6 位、整秒省略小数、`+00:00` 后缀，
  活体与 CPython 同机对齐）、`now_local_isoformat_naive()`（A2A 用的 naive 本地时间，走 `localtime_r`）、
  `iso_diff_ms()`（替代 `fromisoformat` 相减，civil↔days 用 Howard Hinnant 恒等式，与
  `nova.core.clock`/flare 共用同一日历实现）。迁移面：`TaskBroker`/`TaskHistory` 摘除 `_datetime` 字段，
  `_compute_duration` 纯 Mojo 化；A2A `_a2a_now` 同形替换。Mojo 侧 `import_module("datetime")` 清零。
  `test_redis_broker` / `test_redis_history` / `test_a2a_http` 全绿。

- **新增 `nova.core.uuid`（RFC 4122 v4），任务/A2A 标识脱离 Python `uuid` 模块**：`uuid_v4()`（36 字符
  带连字符小写，形状与 `str(uuid.uuid4())` 一致）与 `uuid_v4_hex()`（32 位 hex，对应 `uuid4().hex`），
  随机源直读 `/dev/urandom`（不走 fsio 的 fseek/ftell 定尺寸——对字符设备无意义），version/variant 位按
  RFC 4122 §4.4 强制。迁移面：`TaskBroker` 摘除 `_uuid` 字段、`a2a/http` 的 `task-` id 改走 hex 前 12 位。
  活体验证：1000 次生成全唯一、version=4、variant∈8..b、连字符位置正确；`test_redis_broker` /
  `test_a2a_http` 全绿。Mojo 侧 `import_module("uuid")` 清零（`llm/max_engine` 内嵌 Python 源码里的
  `import uuid` 属 Python 域内部，不涉及桥接，保留）。

- **新增 `nova.core.fsio`（libc FFI 文件 IO），模板/迁移/脚手架/worker 读取脱离 Python `open()`**：
  `read_file_text` / `read_file_bytes` / `write_file_text` / `read_file_split_nul` 直连 fopen/fread/fwrite，
  指针走 `nova.orm.sqlite_ffi` 的「地址即 UInt64」约定；读入用 `malloc` 缓冲 + `String(unsafe_from_utf8=…)`
  整体构造（逐字节 `chr()` 会把多字节 UTF-8 重编码——实测曾把 25 字节读成 33 字节，已钉死）。
  迁移面：模板 `add_file`/`load_dir`、迁移脚本 `_fs_write_text`/`_fs_read_text`、脚手架 `_py_write`、
  worker 的 `/proc/self/cmdline` 解析（`_read_arg_list` 改返回 `List[String]`，`is_worker_mode` /
  `parse_workers_arg` / `_binary_path` 三处消费方同步 Mojo 化，环境变量回退走 `std.os.getenv`）。
  活体验证：非 ASCII round-trip 字节精确、NUL 段切分（含空段丢弃与中文路径）、scaffold `create` 冒烟；
  `test_template` / `test_migration_scripts`（8/8）/ `test_worker_units` 全绿。

- **`Python.time` 桥接清零（调度时钟与三处 sleep）**：`TaskScheduler.add_every` / `add_cron` 的「下次执行时刻」
  改用 `nova.core.clock.wall_clock_ms()`（epoch 秒、毫秒精度，与调度线程内的 `time.time()` 同基准）；master 的 worker
  监控 / 优雅关停循环、dev 热重载轮询、agent peer 轮询里的 `time.sleep` 全部换成 flare 的 `libc_nanosleep_ms`。
  行为不变（`test_task_scheduler` 5 例、`test_agent_peers` 4 例钉住），`src/` 里 `import_module("time")` 从此清零。

- **分发包不再替你装 `jinja2` 与 `bcrypt`（`src/recipe.yaml`：从 `run` 依赖降为 `run_constraints`）**：这两个一直是「用到才 import」的
  可选能力 —— 现在包这一侧也一致了：装 nova 只拖它核心的四个依赖（mojo / max / json / flare），这两个 CPython 包**不再自动安装**。
  要用 Jinja2 模板或 legacy `$2b$` 校验时自己装（`pixi add jinja2` / `pixi add bcrypt`），缺了的话 Nova 会明确报出是
  哪个包、它负责什么、该怎么装（见 Added 段那道闸门），不再是一个认不出原因的 500。**这是一次下游可感知的变化** ——
  以前从 nova 顺带传递下来的环境会少两个包，所以把历史一起说清楚：0.13.1 正是为了避免「干净环境 import 失败 → 500」把它
  们补成 `run` 依赖（见 `docs/release.md` 的 0.13.1 段），现在反方向改回来，唯一的依据是缺包已经有了可读的错误。
  **回滚办法就写在 recipe 的注释里**：把那两行搬回 `run:` 即恢复 0.13.1 的形状，不用动任何源码。

- **指标注册表搬进 Mojo（`nova.observability.registry`）**：`metrics_counter` / `metrics_inc` /
  `metrics_render` 等公共签名一字未改，状态却不再是 `sys._nova_metrics` 那个 Python dict ——
  现在是一个进程一份的 Mojo 单元，地址挂在 `sys`、由中间件配置随身携带，于是**挂载 metrics
  不再让请求多碰一次 CPython**（旧路径每请求约 6-68 次桥调用，而且没法跑在拿不到 GIL 的线程上，
  比如 HTTP/3 反应器那条 lanes）。连带三件事：① 指标仍是**进程级**状态，同进程两个 app 挂
  metrics 累加到同一份；② `metrics_cache_hotpath()` 降级为空操作（早先它缓存热路径的 Python
  lambda，留着只为兼容）；③ 桶边界按**文本**保存与回显（注册 `"1e-3"`，`/metrics` 就是
  `le="1e-3"`），因此注册表自带十进制解析，不向 Python `float()` 伸手。

- **ORM 的 SQLite 默认驱动切到 FFI，`Engine` 泛型化（非破坏性）**：`Engine` /
  `Session` / `Query[T]` / `MigrationManager` 现在都带一个驱动参数 `D: DatabaseDriver`，
  默认 `SQLiteFFIDriver` —— 直接调 libsqlite3，带语句缓存、一次 GIL 取完行（实测
  1 万行查询 3.0ms vs Python 驱动的 5.3ms；批量插入仍慢约 2.5 倍）。**兼容性没破**：
  `Engine(SQLiteDriver(...))` / `Engine(PostgresDriver(...))` / `Engine(MySQLDriver(...))`
  照样编译并工作，驱动类型由实参推出。顺带修好一件旧事：泛型化之前 `Engine` 的字段写死
  是 SQLite 驱动，PG / MySQL 驱动其实**从来没编进过 Engine**（`docs/orm.md` 里的 PG
  示例此前编不过），现在真能用了。两处附带代价：① 构建须链接 libsqlite3
  （`mojo build -Xlinker -lsqlite3`，`pixi run test` 已全局带上；JIT/`mojo run`
  解析不了外部符号）；② `ConnectionPool`、`AsyncEngine` 的 sqlite 后端、Agent 持久层
  仍走 Python `sqlite3` —— 它们各自结构性依赖 Python 连接对象（池化的是连接对象 /
  同步驱动跑在 Python 线程池 / 共享连接存在 `sys` 槽里），不是漏改。另：未绑定的
  `Query[T]()` 不再为占位而开一个 `:memory:` 连接（改成 `Optional`），少一次
  `sqlite3_open`。驱动双轨说明见 `docs/orm.md` 与 `docs/orm-session.md`。

- **版本协商的 406 响应改用 `json.Value` 构造**：API 版本不符时由 `_version_check_fn` 直接产出
  `{"error":"API version '…' not supported. Expected '…'"}` —— 冒号后不再带空格，Python 的
  `json.dumps` 此前打成 `{"error": "…"}`。这是全仓最后一处「纯 wire 却用 Python dict 拼出来」的构造点，
  这类写法在 `src/` 至此清零（判据、以及沿途逐个排除的对象，记在 `docs/plans/roadmap-v2.md` 的 V2-14）。
  该 helper 未从 `nova.routing` 导出、目前也没有调用方，所以这一条**没有迁移动作** —— 登记它是为了说明
  「最后一处已经没了」这件事本身。

- **MCP OAuth 端点的响应不再用 Python dict 当 JSON 容器（`nova/mcp/oauth.mojo`）**：注册、
  OOB 授权、换 token 三条路径原本先 `Python.dict()` 拼 payload 再 `__import__('json').dumps`
  序列化；现在请求体用 `loads()` 进 `json.Value`、响应一律 `_new_object()` + `set()` +
  `dumps()`，注册端点连 `lambda b: ...loads(b or '{}')` 那层 Python 都不再需要。**唯一留着的
  Python 容器是存储侧**：`_oauth_authorize` 靠 `r in u` 判定 `redirect_uri` 是否在册，所以
  client 记录里的 `redirect_uris` 必须是一个真 list（新增 `_py_str_list()` 只做这一次转换）。
  ⚠️ **响应字节变了，解析结果没变**：Python `json.dumps` 的默认分隔符带空格（`{"a": 1}`），
  Mojo `dumps` 是紧凑格式（`{"a":1}`）；仓库里已迁移的路径（`nova/agent/vendor.mojo`、
  MCP tool result）早就是这个格式。**按字符串比较响应体的下游要复核**（用 JSON 解析的不受影响）。
  另外：过去的注册请求体非 dict、或 `redirect_uris` 不是字符串数组时会原样回显，现在按
  RFC 7591 取严格语义（非数组视作空数组）。顺便补上了这批端点的第一批测试
  （`tests/test_mcp_oauth.mojo`，8 个用例覆盖注册/授权/换 token 与四个负例 —— 此前一个都没有）。
  **这条路不比原来快**：探针测得构造同一个 6 键对象 2000 次，`struct + serialize_json` 1ms、
  Python dict 8ms、`json.Value` 16ms（`Value.set()` 每次都物化整棵树）。换的是「不再 GIL、
  构造按 JSON 语义而不是对象语义」；这几处在握手机阶段跑一次，真热起来时下一步是把固定形状
  的 frame 换成 struct。

- **中间件配置不再经 Python（`nova.middlewares.configs`）**：此前中间件把自己的
  Mojo 配置**序列化进 `sys._nova_mw_configs`**，每请求再从 Python 里读回来——一次
  `import_module("sys")`、若干次 dict 读取，而 bool 要 `Python.evaluate("int")(v)`、
  `eval len(p)` 取长度、`eval lambda d: s.join(p)` 做拼接，**每个跨域请求要执行四五段
  Python 源码字符串**。现在配置随 handler 走：`MiddlewareHandler` 持一份
  `ArcPointer[MiddlewareConfig]`，请求时 `pipeline.cfg()` 直接给出 struct 字段，
  每请求只剩一次引用计数增减。首轮迁移 CORS 与 RequestID，两者已完全不碰 Python。

  实测（`scripts/bench_middleware.sh`：默认路径 + 两条中间件 + 带 `Origin` 的请求，
  wrk 2 线程 / 8 连接 / 10 秒，各跑两次）：**约 14.5k → 41k QPS（2.9×），平均延迟
  594µs → 240µs**。同一份 bench 用 `git stash` 对改动前后各编译一次取得，
  不是推算。前提是：这不是「中间件变快了」，而是把每请求那一段 Python 移除的结果——所以收益取决于原来每请求要跑多少 Python，中间件越多、读的字段越多差得越多，单点微调测不出这个量级。

  两个设计取向：① 配置 struct 集中在 `nova/middlewares/configs.mojo` 且**不 import
  任何 nova 模块**，因为 `core.middleware` 要引用它们、而中间件要引用 `core.middleware`，
  分开才不成环；② 载体是 `ArcPointer` 而非每请求拷贝——一份含 `List[String]` 的配置
  每请求复制一遍就是纯垃圾。

  **四批迁完**（含 CORS/RequestID 共 15 个中间件），旧通道 `src/nova/middlewares/_config.mojo`
  已删除，配置项与其他 Python 读取方式不再存在于任何中间件的请求路径上。

  迁移过程中翻出**三处旧的常量 key 单例**（`"cache"` / `"sec_headers"` / `"csrf"`），
  是当年那份「后装覆盖先装、无报错、单 app 测不出」清单里漏下的：进程里任一处再装一次，
  第一个实例的 HSTS、方法白名单、缓存 TTL 就变成后来者的配置 —— security headers 与 CSRF
  尤其要紧。现已各自带着自己的配置，并补了守护用例（**做过变异验证**：改回忽略实例配置，
  用例确实变红）。

  **剩下的边界（不是一时懒）**：① `metrics` 的**埋点**仍在 `sys` 上 —— 指标是全进程累积
  状态（registry 要跨请求汇总），搬进来等于先用 Mojo 重写 registry，所以这条请求路径还不是
  零 Python；② `i18n` 的**翻译目录**同理仍在 `sys`，一个进程装两份不同目录仍是最后写 wins；
  ③ `NovaRequest` 的 DI 容器是 `Python.dict()`，DI 里存的本就是 sqlite3 连接这类 Python 对象，
  只要有 DI 就必然有 Python，只能延迟首次写入、根除不了。三者都不是「配置传递」这一步能带走的。

- **`std.os.stat` 前提更正**：此前记录「`std.os.stat` 一个时间字段都没有」，据此认定 `size-mtime` 校验器不可达——**这句是错的**。`stat_result` 有 `st_mtimespec`（类型 `_CTimeSpec`，可访问 `tv_sec`，纳秒字段取不到），所以一次 `stat` 同时给出 size 与**秒级** mtime，本版据此实现了 `Last-Modified` 与 `etag="size-mtime"`。没有 `getmtime` 的只是 `std.os.path`。

- **静态文件按请求真正需要的量读**：此前 `Range` 是「读完整个文件再切片」、304 是「读进来再哈希」，大文件的内存与时间都是全文量级。现在——`open` 的句柄**有** `seek`（没有 `getmtime` 的只是 `std.os.path`；`std.os.stat` **有** `st_mtimespec.tv_sec`，见下条更正），所以 `206` 只在那一段上读；`304` 与 `HEAD` 只算校验器、不构造 payload（命中 304 的那一趟不再把文件读进内存）；`416` 由一次 `getsize` 回答。默认的 `etag="content"` 仍然要让每个字节过一遍哈希——强校验器按定义描述整份表示——但**只保留**要发回去的那一段：内存是切片，不是整份文件。

- **`416` 不再带 `ETag`**：它由一次 `getsize` 回答，而买一个内容校验器意味着为「什么都要不到」的请求把整份文件哈希一遍——一个廉价请求换一次全量读，正是该堵住的放大。RFC 9110 §15.5.17 在这里要的是 `Content-Range: bytes */size`（照旧给出）。这是本条里唯一的可观察行为变化，已写进 `docs/static-files.md` 与 `tests/test_static.mojo:: _test_416_carries_no_validator`。

- **ready 日志行改到应用 import 成功之后打印**。`nova serve` 现在会探端口直到应用真的 accept（默认 10s 超时），期间 worker 若已退出则报 `Startup FAILED: … never accepted a connection (worker exit code: N)` 并不打印 "Nova is running"；`--reload` 模式同规则。在此之前这句正文会在应用尚未绑定时就谎报在线。

- **`nova serve` 退出码透传**：构建失败返回 `1`；正常运行期间 worker 的非零退出码原样返回，不再一律 `0`。

- **`--host` / `--port` 现在真的传给应用**：launcher 通过 `NOVA_HOST` / `NOVA_PORT` 环境变量下发给子进程，`src/main.mojo` 与 `nova create` 生成的入口模板均已读取（此前 `__host`/`--port` 被解析后丢弃，应用仍绑死 `127.0.0.1:8080`）。

- **构建命令补全链接旗标**（`nova/cli/interpreter.mojo::link_flags()`）：`Runner.build()` 现在加上 `-I src`（仅当 `src/` 存在）与 `-Xlinker -L<sys.prefix>/lib -lpythonX.Y`。此前任何一次 `nova serve` 的构建都会挂在 `undefined reference to PyGILState_Ensure`。

### Added

- **`GraphQLSchema.execute_document()`**：V2-14 落下来的执行入口，返回响应信封的 `json.Value`；`execute()` /
  `execute_operation()` 现在是它上面的 Python dict 适配器。resolver 按新契约返回 JSON 字符串时，数据从这里到
  wire 全程不碰 Python 序列化器 —— 也不需要 resolver 返回一个 dict 才能拿到正确结果。

- **A2A `Task` 的 Mojo 形状与 `TaskTable`**：V2-13 落下来的两个新东西。`TaskTable` 是一张「拷贝共享」的
  堆单元表（`has` / `get` / `put` / `remove` / `task_ids` / `all` / `len` / `clear`，按插入顺序列举 —— 与它
  替换掉的 Python dict 一样），`raw()` 给出地址句柄，供不能 import 本模块的 HTTP 层照原样重建。
  `Task` 一侧新增 `to_value()` / `to_json()` / `record_history()` / `record_message()`；`to_py()` /
  `to_status_py()` 现在**经 JSON 渲染**（此前是十几次逐键 `__setitem__`），所以监听器看到的 dict 与
  HTTP 服务的文档不可能漂移。

- **`LegacyErrorBodiesMiddleware`（配合 `Nova.use_legacy_error_bodies()`）**：V2-01 把默认错误形状改成
  RFC 9457 problem+json，这一件是它的出口 —— 装上后错误回到 `{"status": N, "detail": ...}`，
  供这次没法跟着改客户端的应用使用。`use_legacy_error_bodies()` 一次干两件事：装这个中间件（管链路上的错误），
  并把形状标志传给 handler（管 404 —— 它的 body 在最外层中间件返回之后才补上，链内碰不到）。
  转换走 `nova.http.problem.legacy_body()`：`detail` / `errors` 按 JSON 原样搬运，不做二次转义；
  校验回到 `{"detail":[...]}`，因为它在 1.x 里本来就是那个数组。

- **密码哈希的 KDF 换成纯 Mojo 的 bcrypt_pbkdf**：`hash_password()` 不再经过 `mojo_bcrypt` 垫片、也不再
  需要 Python `bcrypt`。新增 `nova.security.sha512`（FIPS 180-4）、`nova.security.blowfish_tables`（π 常量
  冻结，不依赖任何运行期数据）、`nova.security.blowfish`（EksBlowfish：expandstate / expand0state / blf_enc）、
  `nova.security.bcrypt_pbkdf`（OpenBSD `bcrypt_pbkdf.c` 的移植：64 轮状态展开 + 外层 *rounds* 次异或累积 +
  stride 散布输出）。哈希格式不变（`$nova-bcrypt$<rounds>$<salt_hex>$<hash_hex>`）。
  为什么不是 FFI libbcrypt：系统没有这个库，而 mojo-bcrypt 只产出预编译 `.so`、不在 nova 分发包内 ⇒
  FFI 只在开发机有效，发布环境仍会回退 Python，`bcrypt` 依赖去不掉。
  **legacy `$2a$/$2b$/$2y$` 仍走 Python `bcrypt`**：那是另一套 KDF，重实现有与库里已存哈希不一致的风险；
  该分支照旧经 `require_python_module()` 闸门，缺了给安装提示。
  `verify_password()` 对空密码现在返回 `False`（此前会把 KDF 的拒绝抛给调用方）——校验是谓词，不该抛。
  钉子见 `tests/test_bcrypt_pbkdf.mojo`（106 段）。

- **文件日志的轮转不再经过 Python `logging`**：`log_configure_file()` 原来挂的是 `logging.handlers.RotatingFileHandler`，
  现在换成 nova 自己的 `RotatingFileSink` —— 一个常开的 libc `FILE*` 加上自维护的字节计数，越界时按
  `rename`/`remove` 把当前文件推成 `<path>.1`（`.1` → `.2` ……），保留 `backup_count` 份。行为对齐 Python：
  事前判断（不会写出半个记录）、`backup_count=0` 丢弃不备份、最老的备份先滚出、重启进旧日志时按真实大小续写。
  状态仍然是 Mojo 单元 + `sys` 挂地址（与 metrics registry 同形），所以**只有地址这一个整数过 Python**，
  `logging` 模块本身不再参与。配套给 `nova.core.fsio` 补了 `file_size` / `file_exists` / `rename_file` /
  `remove_file` / `open_append` / `write_handle` / `flush_handle` / `close_handle`。
  钉子见 `tests/test_logfile.mojo`（新增 `rotation_preserves_records`：新记录在、记录不重复、每行仍是完整 JSON）。

- **MCP 的 RPC 现在能被统一出站策略配置**：`McpClient(..., retry=RetryPolicy(...))` —— 超时沿用 `timeout_ms`，重试沿用 nova 那套 `RetryPolicy`
  （**默认仍是不重试**，与历任版本一字不差），`use_pool=True` 的 keep-alive 池原样保留。两点必须说清：① RPC 是 POST，而 `RetryPolicy` 默认只重试幂等方法 ——
  要真的重试 `tools/call` 得自己开 `retry_non_idempotent`（客户端不替你翻，因为它可能有副作用）；② 池化路径的 `user_agent` / `max_redirects` 归那只 `HttpClient`，
  不归 `ClientConfig`。OTLP 导出与 MCP OAuth 的 token 请求仍在 Python 侧用 `urllib`，不在这一套里（理由见 V2-21）。

- **`nova.http` 的出站 transport 可注入**（`request_on` + `PerCallTransport` / `PooledTransport` / `request_pooled`）：以前「用统一的超时重试策略」
  和「复用自己的 keep-alive 连接」只能二选一 —— `request()` 每次都新建一只 `HttpClient`。现在循环只有一份，默认 `PerCallTransport` 与今天
  一字不差，持有池的调用方（MCP 的 `use_pool=True`）可以带着热连接一起接进来。**池化路径有两处真的不同**，别当成完全一致：每次 attempt 的
  deadline 无法重设（socket 的超时在建 client 时就定了，`Timeout.total_ms` 只在 attempt 之间生效），且 `user_agent` / `max_redirects` 归客户端
  不归 `ClientConfig`（实测池化路径发出去的是 `flare/0.1.0`，不是配置的 `nova/1.0`）。别的是同一套：重试次数、总预算、鉴权头、`Retry-After`。

- **缺失的可选 Python 依赖终于会说人话了（新增 `src/nova/core/optional_deps.mojo` 的 `require_python_module()`）**：
  jinja2、legacy `bcrypt`、psycopg2、mysql.connector 这四个包一直是**调用时才 import** 的 —— 好处是「装 nova」
  不等于「装完一个 CPython 全家桶」，代价是没装的时候抛上来的是 Python 原生的 `ModuleNotFoundError`，在 HTTP 上
  就是一个认不出原因的 500。现在这五个延迟 import 的入口统一走同一道闸：缺失时报的是「缺哪个包 / 它负责什么 /
  怎么装（`pixi add …` 或 `pip install …`）」，原始 Python 错误附在句末。**只换错误信息，不换判定** —— 装了的照旧
  工作，没装的仍旧在调用它的那一行失败。接入点：`template.mojo` 的 jinja2 两条、`security/hash.mojo` 的 legacy
  `$2b$` 校验、`orm/postgres.mojo` 与 `orm/pool.mojo` 的 `psycopg2(.pool)`、`orm/mysql.mojo` 的 `mysql.connector`。
  这是 V2-12（传递 Python 依赖可选化）缺的那一半 —— 有了它，「optional」才不只是「optional 到 500 为止」；钉子在
  `tests/test_optional_deps.mojo`（`run_tests.sh` 第 105 段，3 例，三轮变异各自致死）。
  （随后同批把异步 ORM 的 `asyncpg` 也接上了这道闸：起 worker 线程**之前**先在调用线程断定一次。）

- **`NovaRequest.scope`：请求级 Mojo 值槽（`nova.core.scope.RequestScope`）**：`string` /
  `int` / `bool` 三类具名槽 + 一个 `PythonObject` 逃生舱；读不抛错、写能穿过不可变 `req`
  绑定、拷贝别名同一份状态（中间件能在 `pipeline.next(req^)` 之后读到 handler 写的）。
  `di` 仍是 Python dict（1.0 兼容），但有 Mojo 形状的值请放 `scope`。

- **会话的 Mojo 那一半**：`session_get_str` / `session_set_str` / `session_del_str` /
  `session_data` —— 状态存在 `req.scope`，只用这几个函数时**请求全程不物化 `req.di`**
  （原先会话 id / 数据 / 修改标记都在 Python dict 里，"挂会话" 即等于 "碰 CPython"）。
  1.0 的 `session_get` / `session_set` 保留为架在同一份状态上的**桥**：读回来是文本
  （`"42"` / `"True"`，因为存储里存的就是文本）、写入会在持久化时折回（同样需要
  `session_touch`）、**通过它删的键不折回**（删除请用 `session_del_str`）。

- **2.0 待办清单（`docs/plans/roadmap-v2.md`，README「已知缺口」逐条挂 `V2-xx` 编号）**：1.0 起 API 与行为双兼容之后，凡是「知道该怎么改、但现在不能改」的东西都会变成半截状态——读代码的人看到一处保守行为，分不清它是还没做还是故意这样。这份文档把这类状态一次性收拢：先给冻结面的准确口径（响应体形状 / 状态码 / 默认挂载 / 默认开关这四类即使不动导出也算行为变更），再给三问判定规则（形状会变→2.0；只是加法或更快的内部实现→1.x MINOR；文档承诺了而实现没做到→1.x 缺陷修复），然后逐条落位。**V2-01 默认错误形状统一为 RFC 9457 是唯一的 🟥 必做**：默认错误体是 wire format，`ProblemDetailsMiddleware` 今天只能做成可选件，要让它成为默认值就得要求所有按旧形状解析的客户端同一版本改造，因此只能随 MAJOR。其余 11 条里有 4 条被明确判为**不必等 2.0**（WSGI/ASGI 缺的是路由注册入口、`Upgrade: h2c`、chunked 上行都是加法；内存缓存不过期是文档与实现不符的缺陷），另有 2 条（限流 `rate` 不参与判定、传递 Python 依赖可选化）标记为待判定并写下判定方向。**这条清单的价值在于把「是待办还是设计」留在仓库里**：i18n 的宽容回退（V2-05）被显式定为 ⬜ 设计如此、并写下为什么（`zh-CN` 能落到 `zh` 是更好的结果，改成严格过滤反而会让它掉回默认 locale），而不是让下一个读代码的人重新问一遍；V2-11 则提前订好「1.x 里任何 deprecated 面必须在本文档登记，否则视为未完成」的政策，防止 2.0 变成一次事后补账。README「已知缺口」第 1/3/4/6/7/8/9/10 条与新增的第 12 条（**未知方法打已存在路径回 404 而非 405**，唯一「连现状都没钉住」的一条）现在都指向对应编号。

- **测试 runner 改成「并行 AOT + 产物缓存」（09-18，`tests/run_tests.sh` + `pixi.toml` 里 53 个 `test-*` 任务）**：原先每个用例都 `pixi run mojo run -I src …`——JIT 每跑一次都要把 import 到的 nova 包从源码重新过一遍前端，冷跑半小时量级；而 JIT 路径本身还会偶发失败（旧 `unit_run` 里那段 "retrying via mojo build" 就是给它兜底的）。现在拆成「先并行预编译，再按序执行」：① 一律 AOT 编译成可执行文件再跑，JIT 假失败这条路径直接不存在；② 产物留在 `.cache/nova-tests/`，只要比依赖新就跳过——**改一个测试只重建那一个**，改 `src/` 才全量重建（tests/ 之间不互相 import，已核实）；③ 编译并行，默认 4 路（`--jobs`）；④ `--only <pattern>` 按段落文本筛、`--list` 只列不跑、`--clean` 丢弃产物重来。目标清单从脚本自身的调用点抽取（一份名单都不用另外维护），编译失败的完整日志先摊到 stderr 再 exit 3——不用为了看原因再 `--clean` 复现一遍。实测：同一套 112 段，冷跑 615s（其中预编译 82 个目标占 283s、4 路并行），**缓存全部命中后再跑一遍 155s**——改造前同一套内容是 467s；`--only test_static_range_wire.mojo` 从用户侧的 5–8 分钟降到 **22s**（只剩执行）。`pixi.toml` 里 53 个 `test-<name>` 任务随之改走 runner，因此它们也吃到了同一份缓存；用法表补在 `docs/testing.md`「运行测试」与 `CONTRIBUTING.md`。

- **文档补齐能力页 + 能力索引（09-18，`docs/cache.md` / `docs/validation.md` / `docs/sse.md` / `docs/events.md` / `docs/gateway.md` / `docs/rate-limiting.md` + `docs/index.md`「能力索引」）**：capability 比文档长得快，结果是"有这个能力但找不到"。这六处此前全没有独立页——缓存只在 `production-toolkit.md` 占一段，SSE 散在 `datastar.md` / `production-toolkit.md` 的片段里，`nova.validation` 的 `Field` / `Schema` 根本没有页面，`nova.events` 只在 `migration-guide.md` 的增量清单里被提过一行，限流则同时沉淀在 `middleware.md` 与 `index.md` 里且互相不一致。现在每份都写清"怎么装/怎么调/边界在哪"，并进 mkdocs 导航；`docs/index.md` 新增一张「能力 → 参考页」表（含尚无专页的能力指向的有效落点），`middleware.md` 里原本写错形参的限流示例（`limit=` / `window_seconds=`，都不存在）改成真实签名。`worker.md` 的跨进程表同步更正：限流**不是** shm 令牌桶（每进程一份）。

- **写这六页时逐条编译核对示例，查出三处"文档写了、代码没有"（README 已知缺口新增第 8/9/10 条）**：页面里的每段示例都用 `mojo build` 探针验过是否可以编译（校验页的 `enum_values(List(...))` 与 production-toolkit 的网关挂载就是这样被抓出来的，两者都照实现改正）。顺带发现三处"文档与实现不一致"：① `WSGIApp` / `ASGIApp` 今天**挂不上路由**——`Nova` 没有任意方法的注册入口（`app.any` 只存在于模块 docstring），且 `handle()` 要 request 所有权而路由 handler 只有借用引用，二者叠加导致文档里的用法不可编译（adapter 本身有单测，今天可用的是 `tests/test_gateway_wsgi_asgi.mojo` 那种自己持有 request 的调用方式）；② `nova.cache` 的内存后端**不过期也不淘汰**——`CacheEntry.expired()` 无人调用、`max_entries` 只存不用，Redis 后端靠 SETEX 兜住才正常；③ 限流是**全进程一个桶**且 `rate` 不参与判定（`burst` 才是每秒上限，`key_extractor` 只活在 docstring 里）。三条都先改正文档（含 gateway.mojo 的模块 docstring 与 `production-toolkit.md` 的示例），再在 README 缺口里留下口径，避免下一个读代码的人再"顺手照文档用"。

- **出站 HTTP 统一策略（`nova.http`：`Timeout` / `RetryPolicy` / `ClientConfig` / `request()` / `ApiKeyAuth`）**：此前每个 provider 自己 `new` 一个 `HttpClient`、自己拼 `Authorization` 头，超时只有一个 `timeout_ms`，重试一处都没有。现在一份 config 同时携带 base URL、**三重超时**（连接 / 读 / 总预算）、重试策略与凭据：凭据经 flare `Auth` trait 在**配置时套用一次**（新增 `ApiKeyAuth` 补上 `x-api-key`、`api-key` 这类 `BearerAuth` 表达不了的形态），`request(cfg, method, url, body)` 按它执行——退避取 `factor × 2ⁿ⁻¹` 并按 `max_backoff_ms` 封顶、默认「全抖动」以免同批 429 齐刷刷重试、认 `Retry-After`（只认 delta-seconds；HTTP-date 与垃圾值一律当 `0`，而不是误读成一个巨长的等待）、默认只重试幂等方法（`RetryPolicy.standard()` 为 LLM 显式放开 POST——429/5xx 意味着一个 token 都没生成）。**总预算按重试次数放大**，所以重试不会把调用拖过调用方的期限。默认 `RetryPolicy()` 是零重试，与接入之前逐字节一致。

- **协议矩阵与回落写进文档（`docs/http3.md` 新增「协议矩阵与回落」，README 已知缺口第 6 条）**：`--workers` 之外，另一个「读代码才知道」的地方是协议选择。现在一张表说清三条传输的前提与多路复用能力：H3（需 UDP/443 未被屏蔽）、h2 over TLS（ALPN 协商 `h2`，`ssl_certfile` 一给就有）、**h2c（明文 prior knowledge，实测可用）**，以及 **`Upgrade: h2c` 升级握手不被接受**（服务端回 `HTTP/1.1 200` 而非 `101`，flare 侧 `dispatch_h2c_upgrade` 存在但服务端循环没接）。结论是：**UDP 443 被屏蔽不会把应用打回 HTTP/1.1**，回落链是 H3 → ALPN h2 → h2c prior knowledge → H1；只有「TLS 在别处终止 + 客户端只做升级握手」这一格才真的只剩 H1。README 同时补上 h2 的互通面（只跑过 Python `h2` 包，未与浏览器 / 第三方栈互通，与 H3 同类）。

- **多 worker 边界写进文档（`docs/worker.md` 新增「跨进程状态边界」）**：`--workers N` 下哪些状态是全局的、哪些只有 1/N 视图，此前只能读代码才知道。现在是一张清单：限流（shm 令牌桶）、Redis 后端的会话 / 缓存 / 任务队列是跨进程的；**WS 房间、SSE 重放缓冲、进程内事件总线、指标计数器、`max_concurrent` 闸门是每进程一份**；`SseJournal` 是文件（可共享读，但一个文件只配一个写者）。并给出三条出路：有状态端点固定在单进程、交给 Redis/NATS、或用内置 `nova.events.CrossProcessBus`（UDP 组播，**at-most-once**）。`docs/websockets.md`、`docs/production-toolkit.md` 与两个模块的 docstring 同步指回该清单。

- **`NovaAppHandler.serves_python()` / `python_free(method, url)`**：回答「处理这个请求会不会碰到 CPython」。
  前者是应用级的一次性缓存判断：中间件、hook、静态挂载、异常处理器、普通路由 handler 都是**随手写的闭包**
  （DI / session / i18n / Jinja2 住的就是 Python 对象），任何一个都算「可能碰 Python」，所以只有在**整个应用
  只剩 raw 路由**时它才是 `False`。后者是按请求一次的回答：应用级为假时恒为真，否则**命中 raw 路由的请求
  也算纯 Mojo**——raw 车道绕开 `NovaRequest`、中间件链、DI 与 hook，跑的正是卸载车道已经依赖的那份契约。
  任何怀疑都朝「会碰 Python」这一侧倒：判错一次的代价是段错误，不是一个能 catch 的异常。给 HTTP/3 反应器
  用（见 Performance），也给任何「我能不能在裸 pthread 上跑」的判断用。

- **SSE 事件日志（`nova.http.sse_journal.SseJournal`，自 `nova.http` 导出）**：`SseReplayBuffer` 只在进程内存活——客户端断线重连能续传，服务重启就全丢。journal 把事件追加到文件（每行一条 `<id>\t<type>\t<retry>\t<data>`，反斜杠 / `\n` / `\r` / `\t` 转义），于是 `Last-Event-ID` 早于本进程的客户端也能被补齐。语义与 `SseReplayBuffer` 逐条对齐：不认识的 id 视为全量补全（宁可重发，不可漏发）、无 id 的事件不入库、超过 `max_events`（默认 1024）丢最旧的。两处刻意的宽容：被截断的尾行与解析不出来的行直接跳过（进程完全可能死在半行上），而不是让一个坏字节毁掉整份历史。它不是 WAL，也不做跨进程加锁——一个文件只配一个写者。

- **WebSocket 服务端心跳（`nova.ws.WsHeartbeat`）**：hub 按 `interval_ms`（默认 30 s）给每个 peer 发 PING，静默超过 `timeout_ms`（默认 90 s）就发 CLOSE、把 peer 从房间摘除并触发 `on_close`——死连接不必再等内核的 TCP 超时（默认两小时量级）。活跃时钟只在 `recv()` 真正解出一帧之后刷新：socket 可读只说明有事件（对端半关时的 POLLHUP 也「可读」），不等于对端还活着。PONG 与数据帧同样算存活，所以一个只收不发的客户端不会被误杀。配置用 `WsHeartbeat(interval_ms=..., timeout_ms=...).to_hub_config()` 交给 `serve_hub`；`WsHeartbeat.off()` 显式关掉。`to_hub_config()` 会把 poll tick 压到 `min(1000, interval_ms)`（flare 的 poll 上限是 1000 ms：心跳比轮询还密就没有意义）。不变量拒绝三类配置——有超时没间隔、期限短于两个间隔（一次抖动就误杀）、负数。行为由 `tests/test_ws_heartbeat.mojo` 钉住，其中包括一个只 `recv()` 从不发送的 peer：它证明 PONG 单独就能续命，而不是「恰好有数据在流动」。

- **`url_for` 反向路由（`nova.routing.url_for`）**：给路由起名字（`app.get(path, h, name="post")`，`RouterGroup` 的六个方法同样收 `name=`，`include_router` 透传），之后用 `app.url_for("post", params)` 反查 URL，路径模板只写一遍。值按 RFC 3986 **逐组件百分号编码**（未保留字符之外全部转义，含 `/`、`?`、`#`、`%`），因此值不可能改变所在 URL 的形状：`id` 为 `../admin` 得到 `/users/..%2Fadmin`。多余的值进查询串并**按键排序**（同一调用永远同一 URL，这些字符串会落进缓存与 ETag 之类的地方）。三处「不可构造就报错」而不是拼出半截 URL：名字重复（注册时）、名字不存在、缺少某个路径参数的值。配套 `encode_uri_component` / `build_path` / `build_query`。

- **`nova.http.httpdate` + 静态文件的 `Last-Modified` / `If-Modified-Since`**：`http_date()` 输出 IMF-fixdate，`parse_http_date()` 接受三种法定格式（IMF-fixdate / RFC 850 / asctime），读不出来返回 `-1` 而**不是** `0`——把读不懂的条件头当成 epoch 会对服务器上每一份资源回答「已修改」。`StaticFiles` 每个响应带 `Last-Modified`，`If-Modified-Since` 命中返回 `304`（`<=` 而非 `<`：客户端说「我有这一秒的」就是同一个表示）。日期与大小同出一次 `stat`，不额外花代价。两轴的优先级集中在 `negotiation.not_modified()`：**有 `If-None-Match` 就由 ETag 独裁**，日期不救；非 `GET`/`HEAD` 不看条件头（一个要改东西的请求回 `304` 等于把请求吞掉）。新增第三档校验器 `etag="size-mtime"`（`W/"<size>-<hex(秒)>"`，同长改写只有落在同一秒内才看不见），`etag="size"` 留给 mtime 会撒谎的文件系统（归档恢复、`cp -p`、保留时间戳的构建缓存）。

- **统一 JSON 转义模块 `nova.core.json_escape`**：移植 gld-json 的 `scan_plain_string` 思路——先 SIMD（32 字节/次）扫出第一个需要转义的字节，再把前面的整段原样拷走，字符串里没有特殊字符时只有「一次扫描 + 一次拷贝」，没有逐字节分支。对外 `scan_plain_string` / `scan_plain_bytes` / `needs_escape` / `json_escape` / `json_escape_bytes`（后者对**原始字节**做 UTF-8 走查，非法序列 → U+FFFD，覆盖代理对/过长编码/超 U+10FFFF）。**已收编此前散落的四份实现**：`recovery._escape_json`、`security.jwt._json_escape`、`llm.provider.wire._json_escape`、`core.exception._default_error_response`。其中前两份按字节 `chr(b)` 重建字符串，会把 `café` 变成 `cafÃ©`（JWT 的 `sub`/`email` 声明**签名的是一个值、token 里装的却是另一个值**）；第四份只转义引号/反斜杠/换行/制表符，detail 里带回车时直接产出**非法 JSON**。回归由 `tests/test_json_escape.mojo`（19 例）守住：非 ASCII 逐字节精确、`json.loads` 真实解析往返、跨 SIMD 窗口、三处调用点必须给出同一结果。

- **RFC 9457 `application/problem+json`（`nova.http.problem` + `ProblemDetailsMiddleware`）**：`ProblemDetail` 结构体（type/title/status/detail/instance + 扩展成员，**扩展成员按已渲染 JSON 存放**，数组不会被压成字符串）、`problem()` / `validation_problem()` / `problem_from_body()` / `title_for_status()`。`ProblemDetailsMiddleware` **可选启用**，装在出站层把 4xx/5xx 统一重写为 problem 文档：原 body 是 JSON 时 `detail`/`error`/`message` **按 JSON 原样搬运**（不二次转义），422 的 `{"detail":[...]}` 转成 `errors` 数组成员，`Retry-After`/`WWW-Authenticate`/`Allow`/`Vary` 保留，已是 problem+json 的响应原样放行（幂等），`include_instance=False` 可关掉 `instance`（路径可能带 id/token）。**默认错误形状不变**——1.0 之后行为不可在 MINOR 里改，`tests/test_problem_details.mojo` 有一例专门钉住「不装中间件时旧形状必须原样」。

- **README「诚实的局限性」一节**：按 bellows 的做法逐条列出**已验证**（命令可复现 + 数字）、**未验证**（只有 Linux、只有单机 wrk、无第三方安全审计、PG/MySQL 仅 docker 冒烟、LLM 仅 OpenAI/Anthropic、H3 未做互通）、**已知缺口**（默认路径仍有 Python interop、多 worker 无共享内存状态、无 `url_for`、静态文件无 Range、错误体未统一、内容协商不完整、出站客户端无 `Timeout`/`Retry`/`Auth` 抽象、WS 无服务端心跳、SSE 无事件日志、**Mojo 1.0.0 的 `assert`/`debug_assert` 被编译成空操作故 Nova 一律用 `nova.testing.check`**）与**不适合的场景**（WSGI/ASGI 生态、Windows、纯 Python 团队）。

- **传输层测试客户端 `nova.testing.transport.TransportClient`**：把测试接缝从「应用层合成 `Request` 直接调 handler」下移到**套接字**——`from_app()` 用与生产相同的 `handler_from_app()` 组合 fork 出真实 reactor 子进程，之后每个请求都是手写的 HTTP/1.1 字节写进真实 loopback 连接，再按 `Content-Length`/chunked 把状态、头、体解析回 `WireResponse`。应用边界以下的东西（报文分帧、头解析、keep-alive、idle/write 超时、背压）这才真正被测到——`TestClient` 对这些一行都执行不到。配套：`WireRequest` / `WireResponse` / `parse_response` / `read_response_bytes`。用法见 `docs/testing.md`。

- **`event_hooks`**：`TransportClient.on_request(RequestEventHook(fn))` / `on_response(ResponseEventHook(fn))`，分别在**序列化之前**与**解析之后**接管再交还请求/响应（沿用 Nova 既有的 hook 约定，因此钩子也能改写请求，例如补 token、盖 trace id）。钩子无法捕获外部变量，所以客户端自带 `request_log`（`"GET /path"`）与 `response_log`（状态码序列）供断言读取。每次交互都带套接字级 `timeout_ms`，卡住的路由会**失败**而不是挂住 CI。

- **凭据脱敏 `nova.security.redact`**：`is_sensitive_header` / `redact_value` / `redact_header_value` / `redact_headers` / `redact_headers_in_place` / `redact_header_summary` / `redact_wire`。`Authorization`、`Cookie`、`Set-Cookie`、`X-Api-Key`、`X-CSRF-Token` 等（大小写与空格不敏感）一律打印为 `[secret, N bytes]`（N = 字节长度，保留"确实发了凭据 / 有多长"的信息但不泄露内容）；其余头原样放行。`redact_header_summary` 服务中间件的 `Dict` 视图（单行日志），`redact_wire` 服务原始字节（粘贴件式 trace，宁可多遮：body 里长得像凭据头的行也一并遮掉）。**已接入 observability**：`LoggerMiddleware` 的 DEBUG `HDR` 行走 `redact_header_summary`，`TransportClient(trace=True)` 的报文打印走 `redact_wire`。

- **Cookie jar 抽出为 `nova.testing.cookies.TestCookieJar`**：`TestClient` 与 `TransportClient` 共用同一份实现（含"多条 `Set-Cookie` 全部吸收"、`Max-Age=0` 删除语义），`TestClient` 的公开方法不变，新增 `cookie_header()`。此前只有 `Set-Cookie` 的第一条会被吸收。

- **`nova serve --doctor` 部署前预检**（`src/nova/cli/doctor.mojo`）：一次调用输出一份 JSON 报告（`platform` / `interpreter` / `app` / `topology` / `checks[]` / `summary`），`checks[]` 每项都带 `detail` 与 `fix`，覆盖 entry-file、app-declared、app-served、routes-registered、interpreter、interpreter-version、libpython、link-path、pixi-env、compiler、port-range、port-free、host-exposure、workers、reuse-port、graceful-shutdown、offload-pool。**不 bind**（端口只用一次出向 `connect()` 探测）、**不 fork**（连 shell 都不起）、**不二次 import**（应用从不被编译或执行，入口只当文本读，`app.imported` 恒为 `false`）。退出码与真实启动一致：`0` = 所有阻塞项通过，`1` = 至少一项会让 `nova serve` 停下；`warn` 不影响退出码。

- **`nova serve` 子命令**（与 `nova run` 等价），以及 `run_cli()` / `parse_and_run()` 现在返回进程退出码，CLI 可执行文件经 `std.sys.exit` 透传，因此 `nova serve --doctor` 可以直接用作部署门禁。

- **内容协商与条件请求原语 `nova.http.negotiation`**：纯函数、纯 Mojo（无 Python interop），把五种同构的「客户端给出一组可选项、服务端挑一个、谁都不合适就说明白」的判断实现一次——`Accept`（`media_quality` / `best_media_match`，**特异性优先于更高的 q**：`text/*;q=0.5` 胜过 `*/*;q=1.0`）、`Accept-Encoding`（`select_encoding`，`gzip;q=0, *` 不会「用通配符复活」被显式否决的编码）、`Accept-Language`（`best_language_match`，RFC 4647 基本过滤：`de` 匹配 `de-DE`，反之不成立）、`If-None-Match`（`parse_etag_list` / `etag_matches`，弱比较、去 `W/` 与引号、`*` 匹配任意表示、`content_etag` 强校验器）、`Range`（`parse_range` / `RangeResult` / `content_range_value` / `unsatisfied_range_value`，含 `bytes=100-` 与后缀式 `bytes=-100`，**越界或 `N > M` 是不可满足而非「返回截断的 200」**，多区间与非字节单位按 RFC 许可整体忽略）。q 值统一按**千分数整数**比较（`q=0.5` → `500`）而非浮点：两个看起来相等的偏好不该因二进制舍入分胜负。模块 docstring 写明了两处有意的 RFC 偏离（编码协商永不失败请求，因为 Nova 总能发 identity；多区间拒绝假装支持）。

- **`StaticFiles` 支持条件请求与字节范围**：每个响应都带 `ETag` 与 `Accept-Ranges: bytes`；`If-None-Match` 命中返回 `304`（含 `*`）且不传 body；单区间 `Range` 返回 `206` + `Content-Range: bytes start-end/size`；越界返回 `416` + `Content-Range: bytes */size`。**判定顺序是 range 先于 validator**——命中 `If-None-Match` 但 range 越界时给 `416` 而不是 `304`（信息量更大，客户端缓存副本与这个问题无关）。两处诚实说明已写进代码注释与 `docs/static-files.md`：validator 是**内容哈希**（FNV-1a/64）而非常见的 `size-mtime`，因为 Mojo 1.0 的 `std.os.path` 没有 `stat`/`mtime`（也因此 304 仍会读一次文件）；`Range` 是「读完再切片」，因为 Mojo 1.0 无可移植 seek——行为正确，内存非最优。

- **`negotiate()` 去 Python 化**：`nova.http.responses.negotiate` 原先每请求用三次 `Python.evaluate` 构造 lambda 来拆 `Accept`（`py_strip`/`py_split_media`/`py_parse_q` 三个闭包 + `float` 比较），现改为调用 `nova.http.negotiation.parse_accept_list`，只保留「哪个 media 对应三种内建表示」的策略部分。**行为不变**：空头 / `*/*` → `application/json`，q 值决定胜负，同 q 时按客户端书写顺序取第一个（`tests/test_negotiation.mojo` 原样通过）；新增的正确性：`q=0` 视为否决，三种全被否决时退回默认 `application/json` 而非返回第一个被拒的类型。

- **慢端点隔离之并发闸门（背压，`nova.core.backpressure.ConcurrencyGate`）**：`Nova.get/post/put/delete/patch/options/head` 与 `Router.add_route` 新增可选 `max_concurrent` 参数（默认 0 = 不限制，行为与之前完全一致）。在飞请求达到上限时后续请求直接返回 `503` + `Retry-After: 1`，不再排队——一个 60 ms 的端点最多占用 N 个槽位而不是占满整个 reactor。闸门在 handler 抛异常时同样释放槽位（不会出现「一个 500 把路由永久降到 limit-1」）。注意：单线程 reactor 上请求本就不重叠，因此闸门只在 handler 真并行的场景（卸载车道）触发；多 Worker 下每进程独立计数。

- **慢端点隔离之卸载车道（raw route，`app.raw_get` / `app.raw_post` / `app.raw_route`）**：注册为 raw 的路由按 `METHOD /path` 精确匹配，不构造 `NovaRequest`、不跑中间件/hooks/DI，整条路径纯 Mojo，因此可安全地在 worker pthread 上执行（`NovaAppHandler.wants_offload` 只对显式注册且 `offload=True` 的 raw 路由返回 True，其余一切照旧）。配套 `Nova.set_offload(threads, capacity)`；依赖 flare ≥ 0.2.0 build 2 的 `OffloadHandler` / `HttpServer.serve_offload`（已在 `nova.http` 再导出，勿直接 import `flare.http`）。实测单进程下快路径 p99 从 **360.51 ms 降到 5.50 ms**（约 65×，方法与数据见 `docs/benchmarks.md`）。约束与用法见新增 `docs/slow-endpoints.md`。

- **`Nova.build_handler()`**：把 `run()` 内部的 handler 构造暴露出来，`TestClient` 之外的传输层测试（fork 真实服务 + socket 驱动）可复用它；`run()` 改为调用它（行为不变）。

- **`nova.testing.fork_server` / `fork_offload_server` / `kill_forked_server`**：再导出 flare 的 fork 助手，测「handler 跑在哪个线程」这类问题不必再直接 import `flare.testing`。

- **混合慢/快端点基准**：`scripts/bench_slowlane.mojo`（`/slow` 60 ms + `/fast` 双 raw 路由服务，支持 `--offload` / `BENCH_OFFLOAD=1` 与 `--workers N`）+ `scripts/bench_slowlane.sh`（两路 wrk 同时压，分别统计慢/快两侧吞吐与 p99）。

- **`StaticFiles(..., etag="size")` + `nova.http.negotiation.weak_size_etag`**：一次 `getsize` 得到 `W/"<十六进制长度>"` 的**弱**校验器——`304` / `416` / `HEAD` 一次读都不做，`Range` 只剩一次 seek。为「文件太大、不值得为每个 304 读一遍」的目录准备的逃逸口。代价写在字面里：内容改了而长度没变（同长改配置、换个同长数字）它认不出来，下一次重新验证会说「没变」；适合「靠部署整体替换文件」或「`Cache-Control` 已把风险圈住」的场景。默认仍是 `etag="content"`。

- **`nova.http.negotiation.ContentHash`**：把 FNV-1a/64 从 `content_etag` 里拆成可累加的哈希器，读文件时边读边折入，不必为了算校验器把整份表示留在内存里（`content_etag` 行为与取值完全不变）。

- **LLM / A2A 出站调用改走 `nova.http.request()`**：`OpenAIProvider` / `AnthropicProvider` 新增 `retry` 参数，`A2AClient`、`OpenAICompatProvider` 与 `Agent` 新增 `max_retries`——**默认都是 0（不重试）**，`timeout_ms` 的语义也不变（仍是「一次调用的传输期限」），因此不传就是原行为。变化在内部：每次调用现造 `HttpClient`、每个请求手设一遍头的写法消失，重试与总预算由同一份策略驱动。

- **四条安全默认值改为可开启（默认一个没动，判定见 `docs/plans/roadmap-v2.md` 的 V2-15）**：`SessionMiddleware(secure=True)` 是四条里唯一「开关本就存在」的；另外三个开关是新增的纯加法 —— `SecurityHeadersConfig.production(hsts_max_age_sec=…, csp=…)` 现在能一并下发 CSP（此前 `production()` 只设 HSTS，`content_security_policy` 默认为空），`CsrfConfig.constant_time` 让 CSRF 的 cookie/header token 比较走常量时间（此前是 `==`，耗时取决于第一个不同字节在哪个位置；JWT 的**签名**比较早已是常量时间，唯独这里不是），`jwt_verify` / `jwt_verify_json` 新增 `verify_nbf` 形参，只在要求时校验 `nbf`（此前只校验 `exp`，所以「明天才生效」的 token 今天就被接受）。四条默认值与改动前完全一致：它们都是默认值翻转，属冻结的行为面，翻默认要等 MAJOR —— 已在 2.0 清单里判为 🟧 V2-15，README 已知缺口同步列出（第 13 条）。

- **`Nova.any()` / `RouterGroup.any()`：任意方法的路由注册入口**：此前 `Nova` 只有 `get` / `post` / `put` / `delete` / `patch` / `options` / `head` 七个按方法的入口，于是「什么方法都吃」的应用无处可挂 —— 把 WSGI / ASGI 网关（`nova.gateway.WSGIApp` / `ASGIApp`）注册成 `app.get` 之后，POST、DELETE 以及任何没有快捷方法的动词一律 404，而**只答 GET 的网关不算网关**。现在路由 trie 的方法槽多了一个通配值 `ANY_METHOD`（`"*"`）：先按请求自己的方法走一遍，miss 了才退回通配 ⇒ 同一路径上具体方法永远压住 `app.any`，路径参数照常解析；`RouterGroup.any()` 经 `include_router` 照常带前缀。通配路由**不进** `walk_routes()` ⇒ 不出现在自动生成的 OpenAPI 里（规范里没有「任意方法」这个操作，硬塞一个 `"*"` 只会产出不合法的文档）。纯加法：七个按方法的入口与它们的匹配顺序都没动。

### Performance

- **`req.di` / `req.di_overrides` 延迟物化**：见 Breaking Changes——这是请求路径上唯一无法回避的
  Python 分配，现在只在实际用到时才付。`di_ensure()` / `di_ensure_overrides()` 各自挡住重复构造
  （`_di_ready` / `_di_overrides_ready`），DI 中间件改用 `di_install()` 直接装已建好的作用域。
  行为由 `tests/test_di.mojo` 第 11 节钉住：无 DI 的普通请求必须是 `unmaterialised`（把构造改回
  `Python.dict()` 该用例立即变红，已做变异验证），`di_ensure()` 之后必须可读可写。

- **session / i18n 不再现场编译 Python lambda**：`Python.evaluate("lambda d, k, v: ...")` 每次调用
  都要**把源码字符串编译一遍**（它不是查缓存的），而这些 lambda 恰好都长在每请求都跑的路上。
  session 中间件的 `_di_set` / `_di_bool`、memory store 的读-改-写、i18n 的 `_di_set` 改为直调对应
  方法（`di.__setitem__(k, value=v)`、`entry["e"]`、`store.pop(...)`），json 走
  `Python.import_module("json")`（命中 `sys.modules`）。同一批顺手去 Python 化的还有三处：i18n 的
  受支持语言数量在 mount 时一起放好（此前每请求 `evaluate("len")` 问一次）、session 里 host:port
  的解析改用 Mojo 的 `_to_int`（此前 `evaluate("lambda s: int(s)")`）、`_list_to_python` 用
  `Python.list()` + `append` 而不是 `evaluate("lambda: []")`。

- **`parse_accept_language` 与 `format_message` 改为纯 Mojo**（`nova.i18n.core`）：前者此前是一行
  Python 列表推导（含 `float()` 与 `sorted(key=...)`），后者是 `str.format_map` 外挂一个**每次调用
  都重新构造的 `type()` 子类**（只为了让 `__missing__` 不抛异常）。现在前者按 q 的**千分数整数**
  做插入排序（同 q 保序、`*` 原样保留、空段跳过），后者线性扫描 `{name}`、`{{` / `}}` 折叠为字面
  花括号。**两处行为变化，都是变宽容**：① 解析不出来的 q（`en;q=abc`）按 `1.0` 处理，不再让整次
  请求 500——一个坏权重没有任何理由毁掉一个请求；② 孤立的 `}` 原样输出（`str.format` 会抛
  `ValueError`）。多占位符、缺失键留原文（`{x}`）、未闭合花括号原样输出等既有语义不变。
  `tests/test_i18n.mojo` 为此补了 8 条断言（同 q 保序、隐式 q=1.0 排前、空段、坏 q 降级、多占位符、
  未闭合花括号、`{{}}` 折叠、孤立 `}`），三次变异（排序反向 / q 恒 1.0 / 从不替换）均被捕获。

- **`jwt_verify` 每请求的 Python 调用从四次降到一次，并新增零 Python 的 `jwt_verify_json`**：
  `security/jwt.mojo` 此前要 `import_module("json")` + `loads` + `claims["exp"]` + `int`，而它真正
  需要的只是 `exp` 一个数字。现在签名校验与过期判断都在 `json.prelude` 里做
  （`_verified_claims()` 返回 `json.Value`），`jwt_verify` 只在最后把已解析的 `Value` 交给 Python 的
  `json.loads` 重建 dict——**返回类型与调用点一字未改**；新的 `jwt_verify_json()` 直接返回
  `json.Value`，请求路径上完全不碰 Python。顺带两处行为变化：① `exp` 兼容字符串与 JSON 数字两种
  形状（`jwt_create` 写字符串，外来 token 可能是数字）；② **缺 `exp` 的 token 给出具名错误**
  `jwt_verify: token has no 'exp' claim`（此前是索引缺失键引发的事后崩溃，错误里只有一个裸键名）。
  `tests/test_jwt.mojo` 新增 `test_verify_json_native`（12/12），并做过两次变异验证。

- **logger / recovery 的 stderr 写入改为原生**：每写一行日志都要 `import_module("sys")`，再走
  `sys._nova_stderr`（一个从未被设置过的覆盖槽）或 `sys.stderr` 的 `write` + `flush`；现在用
  `std.sys.stderr` 直写 fd 2。`_nova_stderr` 槽一并删除：全仓只有这两个文件在写、没有任何测试在读。
  两个文件的 `std.python` 导入随之卸载。

- **HTTP/3 反应器不再对每个请求无条件持 GIL**（`nova.http.http3`）：H3 跑在裸 pthread 上，没有 Python
  线程状态，所以原先**每个请求**都要 `PyGILState_Ensure` / `PyGILState_Release`——代价除了握手本身，还有和
  TCP 那条路径抢同一把锁。现在先问一句 `NovaAppHandler.python_free(method, url)`：只有 Nova 证明不了纯 Mojo
  时才持锁，命中 raw 路由（或整个应用只有 raw 路由，它的 404 也算）的请求一次握手都不付。**链接 libpython 的
  要求不变**——符号仍在二进制里被引用（链接期解析），变的是运行时持不持锁，不是要不要那条 `-lpython3.14`。
  这套 GIL plumbing 当年是为「`NovaRequest.__init__` 每请求建两个 dict」打的补丁，那个前提随 ① 消失后，它
  就可以退化成「只有证明不了的时候才用」；详见 `docs/http3.md` 与 `docs/slow-endpoints.md`。

- **redis 缓存后端去 lambda**：`RedisResponseCache` 的 `json.loads` / `json.dumps` 换成
  `import_module` 直调，`time.time()` 换成 `nova.core.clock.wall_clock_s`（值仍是 float 秒，缓存条目
  形状不变），cache miss 的 `None` 用 `PythonObject()` 构造——这是纯 Mojo 侧的 `None` 单例，不必为
  一个 `None` 编译一句 `lambda: None`。

### Fixed

- **A2A 普通 skill 跑完任务停在 `working`**（09-22）：`A2AAgent.execute_skill` 只在 **agent-backed** 那条
  分支把任务收尾，普通 Python handler 分支漏了这一步 —— handler 正常返回后任务永久停在 `working`，
  客户端分不清「跑完了」和「卡住了」，唯一的出路是 `cancel_task`（且在协议上一份成功的产物配着一个
  非终态）。现在两条分支走同一处收尾：正常返回置 `completed`，抛异常置 `failed`；**handler 返回前
  自己改过的状态（`input-required` 之类要让对端再补一轮输入）保留，不被 `completed` 覆盖**。
  行为面变化：此前依赖「执行完仍是 `working`」的下游会读到 `completed`，约定写在
  `docs/a2a.md`「任务生命周期」。

- **上行 chunked 请求体（上游 flare `0.2.1`，nova 依赖收紧到 `>= 0.2.1,<0.3`）**：`Transfer-Encoding: chunked` 的请求
  不再被当成零体 —— 此前分块字节留在读缓冲里被当作下一个请求解析，客户端拿到的是「空体 + 紧随的 400 + 关连接」。现在按分块帧收尾：解出的
  正文原样交给 handler（单块 / 多块 / chunk 扩展 / trailer / 二进制），没收完的继续等而不是短分发，畸形分帧回 400、超限回 413。**剩下的那一半没变**：
  `Content-Length` 承诺的上行没发完时，服务端依旧静默等到空闲计时器收连接（见 README 缺口清单第 8 条）。

- **明文请求体不再是「只认 `Content-Length`」：`Transfer-Encoding: chunked` 的上行会被解码**（09-20）。
  此前 handler 拿到的是**空体**（`len=0`），剩下的分帧字节被当成下一个请求解析 ⇒ 紧随一个 `400` 并
  关闭连接。现在 chunked 请求按 RFC 9112 §7.1 的分块帧收尾：到齐才分派，handler 看到客户端真正发来
  的字节；`Content-Length` 与 chunked 同时出现仍按 §6.3 拒绝（放宽容错开关时以分块帧为准）；帧没收
  齐 → 等；帧畸形 → `400`；声明尺寸超 `max_body_size` → `413`；trailer 只用于收尾。**改动不在本仓库**：
  明文服务器是 `src/nova/http/server.mojo` 里对 `flare.http.HttpServer` 的一行转发，分块解码做在上游
  flare（`_server/parse_util.mojo` 的 `_walk_chunked`，reactor 与 parser 共用同一份走帧实现；`_scan.mojo`
  的 `scan_transfer_encoding_chunked`；`_reactor/conn_handle.mojo` 的「请求是否到齐」改问这个 walker；
  `_server/parse.mojo` 两条解析路径都按帧解码）。nova 侧随 flare 编译产物更新获得 —— 依赖旧
  `flare.mojoc` 的部署仍是旧行为。`Content-Length` 承诺的上行没发完那条**没有变**（静默到空闲计时器），
  它另在 README 已知缺口第 8 条里。

- **`PooledSession` 事务内的 CRUD 不再各借各的连接**：`begin()` 自 09-18 起就持有它借到的连接，
  但期间的 CRUD / DDL 仍然各自 `acquire()` 一条——而池里的连接是 autocommit 的
  （`isolation_level=None`），那些写入因此**当场提交**，`rollback()` 一条都退不回来，跨多条语句的
  原子性只覆盖 `begin()` 持有的那一条（空）连接。现在事务开着时所有语句都跑在那条连接上（新增私有
  `_borrow()` / `_hand_back()`，七个方法的其余代码一字未改）：事务内的读能看到自己刚写的行，
  `rollback()` 能把它退回来，`max_size=1` 的池也跑得完一个完整事务。没开事务时每条语句依旧借一条、
  还一条，与改动前一致——所以记在 Fixed 而不是 Breaking：只有显式调了 `begin()` 的代码才看得到差别，
  而那正是 `begin()` 本来的意图。

- **未注册的直方图 `metrics_observe` 不再抛异常**：原先会对空 counts 列表取 `-1` 下标（Python
  `IndexError`），现在没有边界时直接记入 `+Inf` 桶。

- **会话内存存储从进程级改成 install 级**：原先是 `sys._nova_session_mem` 一个 Python dict，
  同进程里挂两个 app 只要 secret 相同就能互读对方的会话；现在每次 `mount_session` 各持一份
  （句柄挂在 `SessionConfig.mem` 上，该文件不 import nova 所以类型是不透明字节）。

- **flare WS 客户端丢帧（`WsClient._recv_one`）**：每次调用都用一个局部缓冲，解出首帧后本次 `read()` 的剩余字节被整体丢弃。服务端不开心跳时一次 read 几乎总是一帧，所以一直没暴露；开了服务端心跳后 PING 与数据帧可能同批到达，客户端会丢掉那一帧数据并永久阻塞。现在读缓冲挂在客户端实例上，剩余字节留给下一次解码。（修复在上游 flare，nova 侧随 flare 升级获得。）

- **静态挂载绕过整条中间件链**：`NovaAppHandler` 的静态分支是第 0c 步，早于第 3 步构造 `Pipeline`，所以静态响应是**直接回给传输层**的——只经过 `after_request` 钩子，`CompressionMiddleware` / `CORSMiddleware` / 安全响应头 / 任何自定义中间件一个都看不到它。对照实验：阈值降到 32 字节时，4096 字节的静态文件仍然没有 `Content-Encoding`，而同样大小的自定义路由被压到 72 字节。修法不是把响应「补送」给中间件，而是**让文件成为洋葱的核心**：`Pipeline` 新增 `static` / `static_rel` 字段，命中的挂载点在 `next()` 走到最内层时才 `serve()`，响应照常一层层穿回外层。这带来第二个能力：中间件可以在文件被打开**之前**就作答（鉴权 401、限流 429、CORS preflight），磁盘根本不会被碰——若改成「先读文件再把 `Response` 交给链」，短路就只能是「读了再丢」。代价是静态请求现在也要付 `NovaRequest` 包装与整条链的开销，因此 `app.mount_static(prefix, sf, middleware=False)` 提供退出开关（响应只走 `after_request`，与修复前完全一致）；没有注册任何中间件的应用自动走这条快路径。

- **中间件的配置是进程级单例，后装的那个会改写先装的**：`install()` 把配置 key 写进 `sys._nova_mw_<类型>_key` 这样一个按**类型**命名的槽里，而中间件函数又只能从同一个槽回读——于是同进程里第二个 `CompressionMiddleware`（或 CORS / logger / recovery / requestid / ratelimit / problem / session / trace / metrics 中的任意一个实例）装好之后，第一个的配置就被悄悄覆盖，两个 app 里谁的阈值生效取决于**谁最后安装**，且没有任何报错。修法：让 key 跟着 handler 走——`MiddlewareHandler` 新增 `config_key` 字段（`install()` 传自己的 key），`Pipeline` 镜像一份 `config_keys` 并新增 `current_config_key()`，中间件函数改为 `_mw_config_get(pipeline.current_config_key())`（须在调用 `next()` **之前**读：pipeline 记的是游标，不是调用栈）。十处 `sys.<x>_key` 单例全部迁移，一个不剩。`cors` 顺带修好另一处旧账：它还把配置硬存在固定 key `"cors"` 上，文档注释与实际实现早已对不上。

- **文档里的 `StaticFiles` 与 `negotiate_response` 签名是错的**：`docs/static-files.md` 与 `docs/responses.md` 写的是 `StaticFiles(dir=…, cache_control="max-age=3600")`，实际构造参数是 `(base_dir, cache_seconds=0, index="index.html")`（`cache_seconds` 是 **Int 秒数**，不是 Cache-Control 字符串），照文档抄无法编译；`docs/responses.md` 里 `negotiate_response(html, json, accept)` 的实参顺序也是反的（真实签名是 `(accept_header, json_data, html_data=…, text_data=…, status=200)`）。三处示例已改正，并按新增能力补了「条件请求」「字节范围」与协商语义表。

- **`nova create` 生成的项目此前无法编译**（模板从未被编译过）：① 导入了 nova 并不存在的 `HTTPMethod`；② 路由 handler 是无参闭包，不符合 `Nova.get` 要求的 `def(NovaRequest) raises thin -> Response`；③ `%NAME%` 占位符在 `src/main.mojo` 里从未被替换；④ 生成的 `src/__init__.mojo` 会让 `-I src` 下的兄弟包（`app.*`）**无法解析**。现已全部修好：脚手架产物可编译、可服务（实测 `/` 返回 `{"message": "Welcome to <name>!"}`、绑定 `NOVA_PORT`），模板 docstring 也不再触发大小写告警。测试随之加严：`tests/test_cli_unit.mojo` 除目录树外还断言入口的内容不变量（占位符已替换、无过期导入、handler 签名匹配、读 launcher 下发的 `NOVA_PORT`、include 根无 `__init__.mojo`）。

- **`CompressionMiddleware` 会把自带的 `206` 响应压坏**：中间件此前只看「是否已有 `Content-Encoding`」与「body 是否小于 `min_size_bytes`」，既不看状态码也不看 `Content-Range`。实测一条返回 `Content-Range: bytes 0-199/4096` 的 206 路由，在 `Accept-Encoding: gzip` 下被压成 49 字节 gzip 流，而 `Content-Range` 仍描述**未压缩**表示的字节区间——客户端按该区间取到的是压缩字节，不是它要的那一段。现在含 `Content-Range` 的响应与 `304` 一律跳过压缩（`Content-Range` 描述的是未压缩表示，`304` 本来就没有 payload 可压）。跳过条件从「只有 `Content-Range`」再加一层状态码：`206` 无条件跳过（漏了 `Content-Range` 的 206 仍是部分响应），`1xx` / `204` / `304` 同样跳过——把 `min_size_bytes` 设成 `0` 之后大小这道闸就不再拦它们，而压缩空 body 会产出 20 字节的 gzip 流，把一句诚实的 `204` 变成带载荷的谎话。

- **静态挂载的 `HEAD` 会连 body 一起发回**：RFC 9110 §9.3.2 要求 HEAD 与 GET 给出相同的头、但不带 payload；此前 `StaticFiles` 完全不知道请求方法，HEAD 与 GET 返回同一份字节——在 keep-alive 连接上，多出的 payload 会被客户端当成下一个响应的开头，整条连接就此错帧。`serve()` 新增 `method` 参数（默认 `"GET"`，旧调用点不受影响），`NovaAppHandler` 传入真实方法，`HEAD` 时只丢 body、保留 `ETag` / `Accept-Ranges` / `Content-Length` 等头。长度头也随之正确：`StaticFiles` 在丢掉 body 之后重新声明 `Content-Length`，并依赖 flare ≥ 0.2.0 build 3（无载荷的响应采用 handler 声明的长度，不再一律按 body 长度成帧），因此 HEAD 现在回的是 GET 本该声明的长度（此前是 `0`）。「keep-alive 上会错帧」这句当写作时只是推理，现已实测并写成探针（见 Tests 里的 3 例）。

- **`TransportClient` 按 `Content-Length` 去收 `HEAD` 的 body**：`read_response_bytes()` 与 `parse_response()` 新增 `method` 参数（默认 `"GET"`，旧调用点不变），`HEAD` 的回包结束于头块——它通告的 `Content-Length` 是「等价的 GET 会发多少字节」，不是本次该收多少（RFC 9110 §9.3.2）。此前客户端照字节数去读，每次 HEAD 都要耗到套接字超时；服务端一旦真的按标准声明长度，则直接抛 `truncated body: Content-Length=10 but only 0 bytes arrived`——这正是 flare 修好之后暴露在 nova 侧的那一层。

- **HTTPS 上「连上但什么都不发」的连接能让整个监听器停摆（P0）**：`serve_tls` 是单线程串行循环，而 `TlsAcceptor.handshake_fd` 一旦进入就由 flare 自己按约 10s 的 deadline 收场——实测：一条完成 TCP 握手后不发任何字节的连接，就让后续所有客户端的 TLS 握手全部超时，直到那条连接被关掉；健康检查探针、端口扫描、断网的半开连接都属于这一类。修法不是给握手加超时（加不了）：flare 以非阻塞方式驱动这个 socket，**`SO_RCVTIMEO` 对它无效**——实测 `setsockopt` 返回 0、`getsockopt` 读回 5s，握手仍旧按 flare 自己的约 10s 返回。真正的修法是**不再盲进握手**：新增 `_await_client_hello()`，accept 之后先用 `poll` 等客户端的第一个字节（TLS 客户端总是先开口），沉默的连接在 `handshake_timeout_ms` 内被丢弃，根本到不了 `handshake_fd`。同一处顺带给 fd 装上 `SO_RCVTIMEO` / `SO_SNDTIMEO`（`io_timeout_ms`）——这对握手无效，但对**握手之后**的请求读、响应写、keep-alive 等待有效（实测把 30s 装进去，慢客户端的恢复时间从约 10s 变成 30.3s，说明它覆盖而非叠加 flare 的读 deadline），因此默认值取 10s 与现状持平：**调小才是改善，调大会让一个慢客户端独占循环更久**，文档里已写明。两个窗口在 `serve_tls` 与 `Nova.run` 上都是带默认值的新形参（纯加法，旧调用点一句不改），传 `0` 表示禁用（回到修复前的行为）。之所以没有改成并发 accept：Python interop 从 Mojo pthread 调用在 Python 3.14 下崩溃（见上文 flare WS 条目中的实测），而 handler 路径上仍有 Python，把连接挪到工作线程等于把那条崩溃引进来。测试 `tests/test_tls_timeouts.mojo`（第 104 段）直接钉这两个 helper，不起服务、不依赖网络；实测半开连接的恢复时间从 9.8s 降到 4.7s，正常请求不受影响。

- **ORM 连接池的三处：归还的连接不再带着别人的事务、`max_size` 真的能到、`begin`/`commit`/`rollback` 落在同一个连接上**（三者都是加法，旧调用点一句不改）：① `ConnectionPool.release()` 归还前先把连接清理干净 —— 还开着事务的先回滚（SQLite 看 `in_transaction`，PostgreSQL 无条件 `rollback` —— psycopg2 的 `putconn` 自己不回滚）。此前 `BEGIN` 之后归还的连接会把未提交的写入和它的行锁一起带给下一个借用者，多 worker 下表现为随机的 `database is locked`、以及读到别人还没提交的数据。② SQLite 池此前只在建池时用 `factory` 预置 `min_size` 个连接、之后永不调用它 ⇒ 实际并发上限就是 `min_size`，第 `min_size+1` 个请求在队列上干等到超时；现在队列空且未到 `max_size` 时按需新建（新建的连接同样执行 WAL 与外键 PRAGMA），`max_size` 仍然是天花板 —— 实测 `min_size=1, max_size=3` 能取到 3 个不同连接、第 4 个照旧阻塞。③ `PooledSession.begin()` 现在**持有**借到的连接直到 `commit()` / `rollback()`；新增 `in_transaction()` 查看状态，事务开着时再 `begin()` 会报错而不是把连接丢在池外，`close()` 会把没结束的事务回滚掉再关池。顺带：借还逻辑改成建池时一次性注入 Python，不再每次 `acquire()` 现编译源码串（`Python.evaluate` 每次约 30µs）。

- **`docs/orm.md` 与 `docs/orm-session.md` 的连接池示例改成能编译的写法**：两处都写成 `ConnectionPool("sqlite:///app.db", max_size=5)`，而 `ConnectionPool` 的构造参数是已建好的池对象、建池要走 `ConnectionPool.connect(url, min_size, max_size)`。同时补上两条此前没写进文档的语义：池从 `min_size` 按需增长到 `max_size`；归还的连接如果是脏的会被回滚，所以借到的总是干净的。

- **README「已知缺口」从 13 条补齐到 18 条**（清单既然写了「为什么会有这份清单」，就得把有实际后果却没写进去的也列上 —— 否则那份诚实只覆盖到上次盘点为止）。补的五条每条都在源码或测试里有据可查，roadmap 同步建了 V2-16..V2-20：① **任务队列没有 ack**（🟧）：`consume` 是 `BRPOP`，弹出即离开队列、没有处理列表与可见性超时 ⇒ worker 崩溃或 handler 抛错时任务**永久消失**，`pending()` 与 DLQ 都坚持它从不存在，`max_attempts` 无从谈起。② **TLS 服务器是单线程串行 accept**（🟧）：`serve_tls` 串行 accept→握手→处理，一个连接处理期间不接收其他连接（握手前 poll 已装，并发 accept 没做 —— Python interop 从 Mojo pthread 调用在 Python 3.14 下会崩）⇒ 31k / 117k 那两个数字**只覆盖明文**，TLS 并发从未测量。③ **挂载的静态目录拿不到 `If-Modified-Since`**（🟩）：抓取清单里有 `If-None-Match` 与 `Range`（注释写的正是「静态挂载处在洋葱核心时读回」），唯独漏了这一个 ⇒ 日期轴永不触发，每次回全量正文；修法是一行 `_grab_header`。④ **池化会话事务期间的 CRUD 各借各的连接**（🟩）：`begin()` 已持有连接，但期间 CRUD 仍各自 acquire ⇒ 原子性只覆盖 `begin()` 那一条。⑤ **多区间 `Range` 有意不实现**（⬜）：不实现而不是只返回第一段 —— 假装支持是骗客户端。顺带把「已验证」表里过时的 109 passed 改成实测的 117。

- **`/health/ready` 以前可能返回非法 JSON**：readiness 的响应体是手写字符串拼出来的，每个 check 的 `detail`
  被原样内插 —— 只要 detail 里含一个双引号，产出的字节任何 JSON 解析器都不认（报 `expected ',' or '}'`）；
  含反斜杠则被静默当成转义序列改写（`C\tmp` 里的 `\t` 变成制表符）；裸换行同样不合 RFC。而 detail 有两个来源
  不在框架控制之内：check 自己返回的 tuple 第二项，以及 `"check raised: " + 异常消息` —— 后者经常带引号。现在
  改为构造 `json.Value` 再 `dumps`，detail 逐字节往返。**干净输入下输出字节与以前完全一致**（原本也是紧凑
  形式），所以这一条没有迁移动作。

- **readiness 不再把每个 check 跑两遍**：`readiness_handler` 先跑一次决定状态码，`health_ready_json()` 再跑
  一次生成 body —— 网络／DB 类检查的双倍开销，而且两次之间结果可以不一致。现在一次运行既决定状态码也产出 body。

- **10 个测试段失败时不会让 `pixi run test` 变红**：这些文件自己统计 `failed` 并打印 `Results: 22/23`，
  但 `main()` 从不因此返回非零；而 `tests/run_tests.sh` 每一段是按**退出码**判定的（`set -o pipefail`），
  于是「全绿」的报告底下可以藏着好几条 FAIL。实测：给 `test_response_cache` 注入一条必然失败的用例后它报
  14 条 FAIL 仍然 `exit=0`。现在这些段统计到失败就 `raise`，同一处注入改后为 `exit=1`。
  涉及 api_versioning / background_tasks / concurrent / datastar / event_bus / event_bus_cross_process /
  hot_reload / response_cache / security / sse_replay / task_scheduler。

- **挂载目录的条件请求终于看得到 `If-Modified-Since`**：`StaticFiles.serve` 的日期轴一直是接好的 ——
  直接调用时传一个未来的 `If-Modified-Since` 就回 `304`，但同一份请求走 `app.mount_static` 却恒回 `200`。
  原因不在路由：静态挂载是洋葱的核心，`Pipeline.next` 走到最内层时才 `serve()`，而交给它的三条条件头
  （`If-None-Match` / `If-Modified-Since` / `Range`）取自 **`NovaRequest` 的 header 字典**而不是 Flare
  的 request 对象 —— `src/nova/core/request.mojo` 的抓取清单里有另外两条，注释写的正是「静态挂载处在洋葱
  核心时读回」，唯独漏了这一条 ⇒ `req.header()` 拿到空串。后果是挂载目录下的条件请求只有 ETag 那条轴生效，
  日期轴形同虚设，每次都回全量正文。修法是一行 `self._grab_header(req, "If-Modified-Since")`，不碰导出面，
  旧调用点一句不改。不算破坏性变更的理由：多抓一个头只是让原本恒为空的 `req.header()` 取到请求里的真实值，
  而 `NovaRequest.header()` 的契约本就是回显请求头；且 `docs/static-files.md` 的「条件请求」早已把挂载之后的
  `GET /static/app.js` 带 `If-Modified-Since` 回 `304` 写成示例 —— 属「文档承诺了而实现没做到」那一类。
  **为什么静默了这么久**：两条路径各有一份覆盖 —— 直接调用那条一直是绿的，走洋葱这条被钉在
  `tests/test_known_gaps.mojo` 里当「KNOWN GAP」，两个事实并存到今天才对上。那条断言按本仓库的规矩在转绿后
  删除，行为搬进 `tests/test_static.mojo` 的 `_test_date_axis_survives_the_onion`（装了中间件也回 `304`，
  且响应真的穿回中间件链），两个方向都钉 —— 一个无条件回 `304` 的挂载只能满足其中一条。**5 组变异全部转红**，
  含撤回那一行 `_grab_header`。

- **响应缓存的内存后端真的会过期、真的会被 `max_entries` 卡住**：此前这两个配置是死的 —— `CacheEntry.is_expired()`
  有实现却没有任何调用点，`max_entries` 只在配置里待着没人读 ⇒ 进程内那条路径上的 `ttl_seconds` 只反映到
  `Cache-Control: max-age`（客户端行为），服务端那份条目一直留到 `invalidate_*` / `clear()`，内存只增不减。
  现在三件事同时成立：① 取条目时发现已过期就按**未命中**处理并顺手删掉 ⇒ TTL 到点之后的下一次请求是真的重算的；
  ② 写入后按**最久未用**淘汰到 `max_entries`（读和写都算用过，Python dict 的插入顺序就是这条顺序，因此不是 FIFO）；
  ③ `size()` / `keys()` 先清过期再报数 ⇒ 它们给的永远是存活条目，与 Redis 后端同一个口径。`ResponseCache` 新增
  `purge_expired()`，构造器多了带默认值的 `max_entries`（旧调用点一句不改）。**不算破坏性变更**：`docs/cache.md`
  早已按「TTL 会过期」写下承诺，属判定规则第 3 条（文档说了、代码没做），改动是修复而不是新形状。端到端那条用例
  把 body 写成「handler 被调用了几次」的计数，所以命中与否肉眼可见 —— 修好之前第三次请求读到的仍是旧 body。
  **7 组变异全部转红**，含把 LRU 退化成 FIFO、以及把这条用例里的 TTL 调大。

- **网关文档那条「挂不上路由」有一半是误记**：`docs/gateway.md` 与 `nova.gateway` 的模块 docstring 都写着「`handle()` 要取得 request 的所有权，而路由 handler 拿到的是借用的 `NovaRequest`，因此编译失败」。实测不成立 —— 编译不过的是 `gw.handle(req^)` 这种**转移写法**（`^` 不能用在借用的参数上），而 `gw.handle(req)` 能编译也能跑；`app.get()` 同样接受 `def(NovaRequest) raises -> Response` 的 handler。真正缺的从头到尾只有「任意方法的注册入口」这一件，已随 `Nova.any()` 补上。两处文档与 `docs/production-toolkit.md` 的示例一并更正。

### Tests

- **`resolve_locale` 的回退策略单独钉住（`tests/test_i18n_fallback.mojo`，`run_tests.sh` 第 99 项，10 例）**：它和 `nova.http.negotiation.best_language_match` 吃一样的输入、返回一样的东西，差一格就会被"顺手用现成 helper"抹平——而翻译站点正是靠这格差异才能让 `zh-CN` 读者落到 `zh` 目录。三组对照断言直接把「两者**必须**不一致」写成断言（`zh-CN`→`zh` vs RFC 的 `""`、`*`→default vs `zh`、`q=0`→`en` vs `""`），并单列现在的三个边：只截一次到主语言子标签（会跳过 `zh-Hans`）、`*` 不是通配符、`q=0` 仍然接受（RFC 7231 §5.3.1 里 q=0 是"不可接受"）。行为表进了 `docs/i18n.md` 的「回退策略」。13 处变异全部转红。

- **连接层单测（`tests/test_wire_protocol.mojo`，`run_tests.sh` 第 100 项，10 例）**：`TestClient` 只摸得到 handler 建好的 `Response`，所以 keep-alive 承诺是否兑现、流水线第二份回答是否落在第一名 `Content-Length` 声明的字节处、流式响应是否是带终止块的 chunked 分帧、以及**请求侧**的行为（chunked 上行不解码 → 空体 + 紧随的 `400`；`Content-Length` 没发完 → 不报错而是等到空闲计时器收连接）此前无人看守。每例 fork 自己的服务、端口独立。11 处变异全部转红。新增第 10 例：明文端口对
  `Upgrade: h2c` 必须回 `101`，且紧随其后的是一个 HTTP/2 SETTINGS 帧 —— 升级握手在上游 flare，本仓库没有
  一行相关代码，这条钉子的作用是「上游哪天把它丢掉，这里会红」。2 处变异各自转红。

- **第 100 项那条「chunked 请求体不被解码」的断言已翻转**：
  `case_a_chunked_request_body_is_not_decoded` → `case_a_chunked_request_body_is_decoded`（同一个端口、
  同一段字节，期望从「空体 + 紧随 `400`」改成「handler 拿到 `[hello]`，且连接上没有第二个请求被
  分块字节拼出来」）。这条现在是**上游钉子**：本仓库没有一行分块解码代码，flare 哪天把它丢掉、或
  改回按字节计数收尾，这里会红。变异验证：期望改回空体即红（失败信息当场打印真实字节 `[hello]`）。
  上游同期新增 `../flare/tests/test_chunked_request.mojo`（25 条：walker 的返回码契约、解码正确性、
  含 CRLF 的二进制 body、trailer / chunk-ext、严格与宽容两组组合，以及 4 条对真 fork 服务的端到端 ——
  分块分两次发、分块之后 keep-alive 上的下一个请求、畸形帧回 400、超限回 413）；关掉解析层判定 ⇒
  单测红，关掉连接层的帧判定 ⇒ 端到端红。

- **HTTP/2 cleartext 端到端（`tests/test_h2c.py` + `tests/h2c_server.mojo`，`run_tests.sh` 第 98 项）**：明文那半张协议矩阵此前没有任何门禁。8 项断言覆盖 prior knowledge 的 `GET /` 与 JSON 路由、**同一连接上两个并发流**（多路复用本身，而不只是"能回 200"）、以及 `Upgrade: h2c` —— 这条**判反过一次并已更正**：原先钉的是「回 HTTP/1.1 200，即不接受升级」，而它自己发
  的 `HTTP2-Settings` 是**整个 SETTINGS 帧**，RFC 7540 §3.2.1 要的是去掉 9 字节帧头的 payload 再 base64url；
  「无法履行的升级必须忽略」是对端的义务，那个 200 是**正确的 200**。换合法 payload，同一台服务器立刻回 `101`。
  现在两侧都钉：合法 → `101` + 紧跟 SETTINGS 帧 + 原请求在 h2 stream 1 上回 `200` 且正文正确；畸形 → 仍是
  HTTP/1.1 200（忽略，而不是半做）。README 与 `docs/http3.md` 里「不接受 `Upgrade: h2c`」那句随之删除/改正，
  它们正是从这条用例来的。`h2` 包缺失时优雅跳过，与 ALPN h2 那一节一致。

- **`tests/test_python_free_lane.mojo`（5 例，`tests/run_tests.sh` 第 96 项）**：从两个方向钉住
  `python_free`——只有 raw 路由的应用（连 404 也算）是纯的；挂了 hook / 异常处理器 / 普通路由就回到
  Python-bound，但**命中 raw 路由的请求仍然例外**。最后一例把判定和实际派发绑在一起：`python_free` 说纯的
  请求，`serve()` 必须真的走 raw 车道（body 来自 raw handler，不是 NovaRequest 那条路径）——判定和派发一旦
  漂移，这里就是红的。**四次变异**：「恒判 Python-bound」与「丢掉 per-request raw 细化」各自独立变红；查询串
  那条断言有两道独立防线（`python_free` 里的 `_path_only` 和 `_raw_key` 内部的剥离），**只拆一道仍然全绿**，
  两道一起拆才红——所以它守的是「行为」，不是某一段实现。

- **P0 请求路径去 Python 化的四组测试改动**：`tests/test_di.mojo` 第 11 节（无 DI 请求必须是
  `unmaterialised`，`di_ensure()` 后必须可读）、`tests/test_i18n.mojo` 补 8 条断言（Accept-Language
  的 q 排序与降级、`format_message` 的花括号语义）、`tests/test_jwt.mojo` 新增
  `test_verify_json_native`（12 例：五种 claim 形状与三条错误路径）、`tests/test_redis_cache.mojo`
  原样复跑（起一次性 redis）。**四处都做过变异验证**——按位置变化或反向排序的断言必须能变红，
  否则它守不住任何东西。其中一次变异暴露了断言太弱：`jwt_verify_json` 的「缺 exp」用例原本只断言
  错误信息里含 `exp`，而索引缺失键的错误消息里也含 `exp`，把守卫改成允许缺 exp 之后测试照样全绿；
  断言收紧为整句 `no 'exp' claim` 后立即变红。

- **`tests/test_compression.mojo`（7 例，`pixi run test-compression`，`tests/run_tests.sh` 第 90 项）**：压缩中间件此前**一个快测试都没有**——上面的 206 缺陷只在那个要 fork 进程、编译 5–8 分钟的 wire 测试里被守住，改中间件却跑全量来验是很贵的。本文件在 `TestClient` 层钉住「压什么、不压什么」：普通大 body 被 gzip（且 `Content-Length` 重写、`Vary` 带上）、小于阈值不动、已声明 `Content-Encoding` 不二次压缩、`206`（含忘了写 `Content-Range` 的）不动、零阈值下 `204` / `304` 仍然无载荷。六例都做过变异验证：把三处跳过条件临时改成 `if False`，第一条 206 用例立刻失败——不是一组永远绿的断言。第 7 例 `case_two_apps_keep_their_own_config` 是本次的回归哨兵：同进程两个 app、两个阈值（32 / 8192），各自按自己的配置应答，且**换顺序再问一遍**——在旧实现下它第一条断言就红（后装的 8192 把先装的 32 盖掉了）。

- **`tests/test_static.mojo` 追加 4 例**（共 17 例）：钉住「静态挂载是洋葱的核心，不是旁路」——① 自定义中间件给它盖的头出现在静态响应上（旧实现下第一条断言就红：`expected 'yes' got ''`，已做变异验证）；② 复现本条的对照实验：4096 字节文件 + 32 字节阈值 → `Content-Encoding: gzip` 且载荷真的变小；③ 中间件可以在文件被读取**之前**短路（返回 401，且 body 里不会出现文件内容）；④ `middleware=False` 时同一个挂载点拿不到中间件盖的头——退出开关本身也要有人守，否则它会悄悄退化成「默认绕过」。

- **`tests/test_middleware.mojo` 追加 1 例**（共 9 例）：在 pipeline 层直接钉住新机制——外层/内层两个中间件各自把 `pipeline.current_config_key()` 盖到响应头上，断言是 `"outer_cfg"` / `"inner_cfg"` 而非同一个；外加一条「无 key 的中间件读到空串，而不是邻居的」。机制本身不该只靠某个中间件的端到端行为来守。

- **`tests/test_static_range_wire.mojo`（10 例，`pixi run test-static-range-wire`，`tests/run_tests.sh` 第 89 项）**：把范围 / 再验证 / HEAD 的断言从 `TestClient` 下移到**套接字**。`TestClient` 的接缝在 handler 内部，看到的是框架构造出的 `Response`，不是客户端真正收到的字节——报文分帧这类错误它一行都测不到。覆盖：`206` 只带切片且 `Content-Length` 与实际载荷一致、`416` 与 `304` 不带任何 payload、`HEAD` 不发送载荷且长度等于 GET 的（ranged HEAD 则等于切片的）、压缩不得触碰带 `Content-Range` 的响应；并保留一条对照断言（普通 200 仍会被 gzip），防止「不压缩部分响应」退化成「干脆不压缩了」。

- **HEAD 不再带 payload 这件事，此前没有任何断言真正验过**（本次追加 3 例，共 10 例）。原有用例断的是 `len(head.body) == 0`，而那个 body 是**构造出来就空**的：`TransportClient` 对 HEAD 的读法就是停在头块，所以「服务端只在头块处收尾」与「服务端多发了十个字节」在它眼里完全一样——一条永远绿的断言。新探针改用裸 `TcpStream`（并把超时折成「对端沉默」，让失败打印出实际收到的字节，而不是抛一个什么都没说的 `Timeout`）：① **同一段**内头块之后一个字节都不许有，② 头块之后 300ms 内**不许再来**任何字节（防payload 落在后续报文段里），③ 在同一条 socket 上背靠背发 `HEAD` + `GET`，按字节偏移断言第二份响应的状态行紧贴第一份头块、且其 body 还是文件自己的。第 ③ 例就是 issue 里说「尚未证实」的那件事。另加一例把 HEAD 放进中间件洋葱（静态挂载进链后，方法要经 `NovaRequest` → `Pipeline.next` 才到达 `StaticFiles`，这一跳丢了方法会静默退回「HEAD 带 body」，而进程内测试同样看不见），并断言中间件盖的头确实出现在那一次回包的原始头块里。

  三例都做过变异验证。把 `_head_is_headers_only` 的调用点改回直接返回 `_serve_file(...)`（即泄漏重现）：例 ① 立即失败，`plain mount: 10 payload byte(s) arrived behind the header block`；单独跑例 ③ 时，失败信息是 `the second reply begins where the first ended; a leaked body would stand in front of it, got: 0123456789HTTP/1.1 200 OK`——泄漏的十个字节正好压在下一个状态行前面，而排在它前面的旧用例（客户端级断言）在同一变异下静默通过。

- **`TransportClient.keep_alive` 的文档描述了一个不存在的功能**：字段文档写「复用一条连接」，类文档写「每请求一条新连接**除非**设了 `keep_alive`」，而 `_exchange()` 无论怎么设都 `connect()` 后 `close()`——这个开关实际只决定要不要发 `Connection: close`（即让**服务端**别关，这正是观察服务端 keep-alive 分帧所必需的）。文档已改成实话，并指明要读同一条 socket 上的两份回复得自己 `TcpStream` 上手（本文件的 HEAD 探针就是这么做的）。没实现连接复用：那需要「对端关了要重连」的补偿路径，而当前没有任何调用方需要它。

- **V2-02「未知方法回 404 而不是 405」终于有钉子了（`tests/test_router.mojo`，`run_tests.sh` 第 5 项，14 例；`tests/test_exception.mojo`，第 12 项，16 例）**：这条此前只活在 README 第 11 条与 `docs/plans/roadmap-v2.md`
  的 V2-02 里 —— 全仓一条 `405` / `Allow` 的断言都没有，是那份清单中唯一「只有文档、没有测试」的条目。
  现在两侧都钉住了今日的行为：单元侧 `test_method_mismatch_is_404_not_405`（GET-only 路径挨
  POST/PUT/PATCH/DELETE/OPTIONS 全是 404、响应不带 `Allow`、body 里不出现 `Method Not Allowed`）与
  `test_missing_path_and_wrong_method_are_the_same_miss`（路径不存在与方法不匹配在 `match()` 眼里同为
  `None` —— 这也是「为什么不能直接当 bug 修」的代码形状）；洋葱侧 `test_unknown_method_on_known_path_is_404`
  （`Nova` + `TestClient` 打 POST / OPTIONS，客户端看到的与路径不存在是同一个 404）。钉的是**今天**而不是
  2.0 的期望 —— 变异验证分两轮：期望改成 `405` 三条一起红，只改 `Allow` 期望三条同样红。2.0 翻行为时这组用例
  要先跟着改（连同 README 第 11 条与 V2-02 那一节的措辞）。

## [1.0.0] - 2026-09-07 — 首个稳定版本：0.x 阶段收口 + API 冻结（Mojo 生态首个成熟服务端 Web 框架稳定版）

本版本为 0.x 阶段收口：2026-09-07 拍板的「1.0 前最大项」全部落地——GraphQL DataLoader 两阶段批执行与 subscription（SSE 轮询流）、OpenAPI 生成器补全（servers 可配 / 多 security scheme / 嵌套 struct `$ref` / 自动托管 `/docs`）、DevTools HTML 面板、gRPC 生态边界回吸（`nova.grpc`）、异步 ORM 统一 API 三后端（PG/SQLite/MySQL）、flare 0.2 事件驱动 WS hub 与纯 Mojo 房间（`nova.ws`）。两处计划内破坏性变更随本版收口（见下），此后 API 冻结、仅 MAJOR 破坏。

### Breaking Changes

- **`background_sse_stream` → `sync_sse_stream`（`nova.http.sse`）**：旧名暗示后台线程,实际同步跑完 producer 才返回(与 `nova_sse_stream` 同构的同步别名)——名字会咬人。改为 `sync_sse_stream`(同步、显式,可配 content_type);真正的后台流式路径为 `nova.http.streaming.background_stream_response`,docstring 与迁移指南已互指。升级:搜 `background_sse_stream` 直接改名即可,行为不变。

- **WebSocket 房间改事件驱动 hub 模型(`nova.ws.WsRoom`,随 flare 0.2 落地)**:房间不再基于「阻塞连接 handler + Python 队列的协作 drain」模式,改为 flare 0.2 并发 hub 上回调内使用的纯 Mojo 房间——成员以 hub `peer_id` 标识,`broadcast` 直接推送(deliver-or-drop,无 `drain`),断连在 `on_close` 自动退房。旧协作 API 移除:`join(mut conn)`/`leave(mut conn)`/`drain(mut conn)`/`broadcast(msg, exclude_sender=...)` 不再存在;`broadcast_to_room(room_id, msg)` 全局函数移除(纯 Mojo 房间无进程级状态来源)。升级:旧 handler 迁移为 `WsHubHandler`(on_open 里 `room.join(hub, peer_id)`、on_message 里广播、on_close 里 `room.leave(peer_id)`),示例见 docs/websockets.md「事件驱动房间」;跨线程推送改用线程安全的 `WsHubRef.send_text`/`broadcast_text`。

### Added

- **GraphQL DataLoader 两阶段批执行(原「1.0 前最大项」A-2b,拍板 DS-2 进 1.0,`nova.graphql`)**：消除嵌套列表 N+1——`schema.batch_loader(type_name, field_name, key_field, loader)` 注册批量装载(loader 为 Python callable `(keys, context) -> {key: value}`);执行器 `_filter_data` 每层先跑层收集(`_resolve_layer_batch`):把该层缺字段的父对象按 `key_field` 收集去重成 key 列表,一次调用 loader,结果按 key 回填,随后照常走嵌套选择过滤与字段级 resolver。父对象自带字段时跳过装载(原值优先)、loader 结果缺 key 则字段缺席、loader 抛异常按整批无值(字段整层缺席,不产生执行错误)。两阶段只作用于 query/mutation(subscription 不重执行选择集,边界同步改写);`export_state`/`from_state` 同步携带 batch loader(HTTP 挂载 live 可用)。`docs/graphql_http.md`「批量装载(DataLoader,两阶段批执行)」成文,PLAN §一/§二与两份 v1 计划文档注记随拍板同步。测试:`tests/test_graphql.mojo` 新增 6 例(列表层一次调用+值装配/跨层 key 去重+部分覆盖/单对象层/已有字段跳过装载/loader 抛错按缺席/loader 结果缺 key),全量 40/40 通过,HTTP 层回归零破坏。

- **GraphQL 语义补齐(原"skips directives/variables"剪裁,parser/types/http)**：①**Variables 注入**——`$name` 引用在解析期保留标记、执行期按 `context["variables"]` 深度替换(缺失解析为 `None`,HTTP 层原已透传);②**Fragments 与类型条件**——具名片段 `fragment F on Type { ... }`(文档级收集、`...F` 展开、循环引用保护)与内联片段 `... on Type { ... }`;执行前静态收集按**当前对象类型**过滤片段类型条件(对象类型链由 schema 字段声明类型推导,条件不匹配整组丢弃;不建模 interface/union 实现关系,相等才匹配——务实边界成文);③**内置 directives**——`@skip(if:)` / `@include(if:)`,作用于字段与 fragment 展开的整组字段,`if` 支持变量或字面量;④**嵌套字段 args 透传**——type-level resolver 原收到强置空 dict,现收到对应字段实参;⑤**静态校验与自定义 directive**——执行前校验嵌套未知字段(`Unknown field`,对象类型声明非空字段列表时)、scalar 子选择、未知 fragment / fragment 类型 / directive 名、错位 directive,校验失败短路返回 `data: null`;`GraphQLSchema.directive(name, locations, handler)` 注册自定义 directive(handler `(args, context)` 真值即丢弃节点,支持 FIELD/FRAGMENT_SPREAD/INLINE_FRAGMENT 位置,空位置列表=任意)。模块/函数 docstring 的裁剪注记移除,`docs/graphql_http.md`「查询语言支持」+「校验语义」成文。subscription 已落地(见下方 Added 条目)。

- **GraphQL subscription(SSE 轮询流,原「1.0 前最大项」A-2 缺口,parser/types/http)**：解析器补 `subscription` 操作字;`GraphQLSchema.subscription(name, return_type, poller)` 注册根订阅字段——poller 为 Python callable `(args, context, cursor)`,每轮返回 `None`(正常收尾)/事件列表/`{"events": [...], "cursor": ...}`(cursor 自维护、逐轮回喂,实现可续增量);事件 data 即 SSE 帧 payload(裸值默认 `event:` 名 = 字段名,dict 可覆盖),**不重执行顶层选择集**(两阶段 DataLoader 批执行只作用于 query/mutation,选择集仅用于静态校验与默认 event 名;此边界在 docs「断连清理与流边界」成文)。新增 `GraphQLSchema.subscribe(query, operation_name, context)` 静态收集(变量替换 / 类型条件 / 自定义 directive / 校验)返回三形:`{"kind": "ok", "field", "return_type", "poller", "args"}`、`{"kind": "not_subscription", "type"}`(回落 execute_operation)、`{"kind": "error", "errors"}`(data:null);强制「单根字段」(`Subscription must select exactly one top-level field`)与匿名多操作拒绝(`Must provide operation name if query contains multiple operations`);subscription 经 execute_operation 执行报错指引走 subscribe。HTTP 层:subscribe `ok` → `background_stream_response`(有界队列 + `put_timeout_s=0.5`)开 `text/event-stream`,逐轮发 `event: <field>/data: <json>` 帧、收尾 `event: complete`、poller 抛错发 `event: error` 帧后收尾;`GraphQLHandler(subscription_poll_ms=1000, subscription_max_ms=0)` 调参(`max_ms=0` 无限期至 poller 返回 None/抛错/断连)。`docs/graphql_http.md`「Subscription(SSE 轮询流)」章成文(注册与 poller 契约 / 调优 / 单操作与单根字段限制 / 断连清理 / DataLoader 边界),实现说明与能力矩阵同步。

- **OpenAPI 生成器补全(原"servers 硬编码 / 单 bearerAuth / schema 需手工 / /docs 无托管"剪裁,`nova.openapi` + `Nova` facade)**：①**servers 可配置**——`emit_openapi_json` / `emit_openapi_from_router` 新增 `server_url`,缺省保持 `http://127.0.0.1:8080`;②**多 security scheme**——`SecurityScheme`(http/apiKey 声明,apiKey 支持 header/query/cookie)+ `RouteDesc.auth(names)` per-route 固定(按 OpenAPI 展开为 OR 语义,空列表=public,未指定继承文档级 bearerAuth),`public()` 语义不变;③**struct 反射 schema**——`struct_json_schema[T]()` 编译期反射 String/Int/Float/Bool/List[T]/Optional[T](可选字段不进 `required`,可空),`RouteDesc.set_response_schema`(200 body 不再恒空对象占位)/`set_request_schema`(替换 FieldConfig 推导),嵌套自定义 struct 字段改经 `$ref` → `components/schemas/<短名>` 解析(环安全,不再静默空对象;`struct_json_schema` docstring / 模块 doc 成文);④**开箱即用 /docs**——`Nova.run()` 自动挂载 `GET /openapi.json` + `GET /docs`(Swagger UI,幂等,应用已注册的同名端点永不被覆盖),`disable_openapi_docs()` 退出自动托管、`set_openapi_docs(title/version/description/server_url)` 定制元数据、`mount_openapi_docs()` 手动挂载。生成器公开函数现标注 `raises`(调用点本在 raises 上下文,无迁移动作)。

- **DevTools HTML 调试面板(原"纯 JSON API 无可视化"欠账,`nova.devtools`)**：`register_routes()` 现同时挂载 `GET /__nova__/`——自包含单页面板(内联 CSS/JS,无 CDN 依赖,离线/内网可用),浏览器直连五个 JSON 端点渲染:顶部计数卡(routes / requests / orm / timelines)+ ORM profiling 状态徽章,Requests / Routes / ORM Queries / Middleware 四表,默认 2s 自动轮询(可关)。安全:响应带受限 `Content-Security-Policy`(仅同源 fetch 与内联 script/style),且全部渲染值(请求 path / SQL / params 等应用日志可控内容)前端 HTML 转义——未转义即存储型 XSS 汇点,文档注明 `/__nova__/*` 为调试端点、生产应确保不可达。实现:新 `nova.devtools.panel` 子模块(纯静态文档 handler,单向被 `types` 依赖),数据面零改动。

- **gRPC 生态边界回吸(`nova.grpc`,PLAN §三 2026-09-07)**：Flare 完整 gRPC 栈(unary/四流式/LPM framing/proto3 wire codec/metadata/status/interceptor/`grpc.health.v1.Health`/`grpc.reflection.v1alpha`)原为生态侧——`src/nova` 无 grpc 模块、无文档,应用要用 gRPC 得自包一层 `flare.grpc`。现以 `nova.grpc` 窗口收回(窗口规则同 `nova.http`:应用不再直接 import `flare.*`;`flare.grpc` 全公开面 re-export)。窗口固定多方法/多服务组合的官方姿势:单个 `GrpcService` handler 按 `ctx.path` 分派,服务 = 组合 handler struct 的 Copyable 字段(业务与标准服务同权,`HealthService` 等直接作字段挂同端口),未知方法自返 UNIMPLEMENTED。无 `.proto` 编译器——protobuf 消息以手写 wire codec(`ProtoWriter`/`ProtoReader`,低层恒写、默认值省略策略自管,约定同 `flare.grpc.health`)表达。`docs/grpc.md` 成文 + mkdocs nav「高级功能」。

- **异步 ORM 统一 API + 三后端(原「1.0 前最大项」A-4,拍板 DS-3 进 1.0,`nova.orm`)**：`AsyncEngine.connect(url)` 由 URL scheme 选择后端——`postgresql://`(asyncpg 事件循环线程 + asyncpg 原生池,沿用原路径,零行为变化)、`sqlite:///file.db`(标准库 sqlite3 于后台线程池执行,连接按工作线程独占、无跨线程共享;`?` 占位符原样;WAL + busy timeout;`sqlite:///:memory:` 显式拒绝——池化引擎无法让各工作线程共享同一内存库,指引走同步 `Engine`)、`mysql://`(同步 mysql.connector 于同款线程池,连接按线程独占,每连接会话启用 ANSI_QUOTES 以兼容 nova 全库统一的双引号标识符,`?` → `%s`)。同一 `async_*` API 全后端可用,方言差异在引擎内部消化:DDL 列定义按后端生成(`comptime_mysql_column_defs[T]` 新增:id `BIGINT NOT NULL AUTO_INCREMENT` + 尾部 `PRIMARY KEY`,其余列复用 PG 类型映射——BIGINT/REAL/DOUBLE PRECISION/BOOLEAN/TEXT,MySQL 均按字面接受);`async_save` 返回 id 在 PG/SQLite 经 `INSERT ... RETURNING`,MySQL 无 RETURNING → 改为同连接 `SELECT LAST_INSERT_ID()`(单工作单元,避免两次调用落在不同工作线程读到错 id);`async_delete_by_id` 同理(PG/SQLite 经 RETURNING 计行,MySQL 用驱动受影响行数)。诚实语义:Mojo 无语言级 async,每次调用仍阻塞调用方——异步收益是结构性的(真连接池、DB 往返不钉死调用方线程);`async_exec`/`async_transaction` 逐语句返回值 PG=asyncpg 状态文本、SQLite/MySQL=DBAPI 受影响行数(文档明确标注);min_size 预热使不可达库在 `connect()` 即报错。生命周期契约同前(close 幂等不 raises)。测试与治理:见下方 Tests / Docs 条目。

- **事件驱动 WebSocket hub 与房间(原「1.0 前最后一块能力」P4,A-3/DS-1 拍板,`nova.ws` + flare 0.2 依赖)**：flare 0.2 并发事件驱动 WS 服务器(`WsHub`/`WsHubConfig`/`WsHubHandler`/`WsHubRef`——每 peer owner 线程 + 线程安全出站队列 + `on_open`/`on_message`/`on_close` 回调串行化 + 跨线程 `send_text`/`send_binary`/`broadcast_text`/`broadcast_binary`/`close_peer`)经 `nova.ws` 顶层导出。`WsRoom` 重写为 hub 房间:成员以 hub `peer_id` 标识(真身份,非 ip:port)、广播直推无 drain、断连自动退房、join 幂等/leave no-op。**纯 Mojo 实现**——hub 回调运行于 flare 起的 pthread,Python interop 从 Mojo pthread 调用在 Python 3.14 下崩溃(实测 obmalloc/PyImport crash),故房间状态不用 `sys` dict,join/leave/broadcast 设计为回调内使用(flare 串行化回调 → 无锁);跨线程推送经线程安全 `WsHubRef`。nova 依赖 flare 窗口放开 `>=0.2.0,<0.3`。`docs/websockets.md`「事件驱动房间(WsRoom,hub 模型)」成文,房间章节从协作 drain 改写为事件驱动语义。

### Changed

- **H2 端到端回归补网**：`h2` 入 pixi 开发依赖(`tests/run_tests.sh` section 53 的 `import h2` 门禁从 SKIP 转实跑;本地实测 25/25)。真实 h2 客户端下 chunked/SSE 在 H2 通道发出多 DATA 帧并正确结束——PLAN #15 原「单缓冲 DATA 帧」注记为不实假设,已修正。H2 传输本体在 Flare 层,Nova 无传输改动。

### Fixed

- **`BackgroundStreamSource` 尾帧丢失竞态(`nova.http.streaming`)**：producer 线程的最后一次 `put` 若落在消费端「空队列检查 → `is_alive` 检查」之间，`next()` 会在尾帧仍滞留队列时提前判 EOS——任何后台流的最后一帧都可能被吞（GraphQL subscription 的 `event: complete` 即因此偶失，实测约半数运行丢尾帧且恒为尾帧）。修复：线程已退出后不可能再有新 `put`，此时先再排空一次队列再判 EOS。修复后 test_graphql_http 的 subscription e2e 连续 12 次运行稳定。
- **GraphQL subscription 断连清理失效（producer 线程泄漏）**：订阅轮询循环的 `_emit` 把 `queue.Full` 一并吞掉，消费者断连后队列填满、producer 永不退出——与 `background_stream_response` 的 `put_timeout_s` 契约（「观察断连并退出」）相悖，`subscription_max_ms=0` 时每断连一次泄漏一个 daemon 线程。修复：`queue.Full` 自 `_emit` 透出，producer 捕获后静默结束线程（≤0.5s，无 traceback、不发 error 帧——客户端已不在）；`error`/`complete` 尾帧维持 best-effort。

### Tests

- `tests/test_graphql.mojo` 25→46(variables 到 resolver/@skip 丢弃/@include 保留/具名+内联 fragment/fragment 级 directive/嵌套 args 到 type resolver/inline 与具名片段类型条件不匹配丢弃/嵌套未知字段·scalar 子选择·未知 fragment·未知 directive 名·错位 directive 校验/自定义 directive 字段级与内联片段级 gating/**DataLoader 两阶段批执行 6 例**);`tests/test_graphql_http.mojo` 10→12(custom directive 经 POST gating / inline 类型条件经 POST 过滤),并清理该文件历史遗留的 6 处「转移 owned 值无效果」警告(既有零警告门禁合规)。
- `tests/test_graphql_http.mojo` 12→15(subscription SSE 端到端:TestClient drain 流式响应——`subscription_poll_ms=15`/`subscription_max_ms=250` 下断言 poller 重复轮询、`data: {` 多帧、cursor seq 跨轮推进、`event: complete` 收尾帧;校验:未知订阅字段 / 匿名多操作拒绝走 JSON `data: null` 不开流;query 与 subscription 注册并存不串流)。EOS 竞态修复后本项连续 12 次运行稳定(此前约半数丢 complete 尾帧)。
- `tests/test_openapi.mojo` 16→19(嵌套 struct `$ref` 断言 / components/schemas 注册后 emit / 缺注册即 raise);`tests/test_openapi_auto.mojo` 6/6 与 `tests/test_openapi_docs.mojo` 5/5 回归零破坏。

- `tests/grpc_echo_server.mojo` + `tests/test_grpc.mojo`(run_tests.sh §79):gRPC 栈的首个真实回归网(此前 Flare gRPC 生态零使用、零测试)——组合 handler(应用 Echo RPC + 标准 `grpc.health.v1.Health`)以单个 `GrpcService` 挂载,真实 h2c 环回客户端断言 unary 往返(message+int64)/trailer metadata/initial→trailing 透传/健康检查 SERVING·SERVICE_UNKNOWN/未知方法 UNIMPLEMENTED(本地实测 7/7,零警告)。

- `tests/test_async_orm_sqlite.mojo`(run_tests.sh 新 §80,AsyncEngine SQLite 线程池后端,本机零外部依赖常跑)6 例:save→id 往返 / find_by_id / count / find_all、多行删除与缺失 id 行数(0)、双模型 `async_create_all`、raw SQL `?` 占位符 + exec 行数(1)、`async_transaction` 提交与失败整体回滚、`dialect()`/`db_url()`/close 幂等 + 关闭后操作 raise;`tests/test_async_orm_mysql.mojo`(db_smoke.sh 新增第 3 步,docker MySQL8,`NOVA_TEST_MYSQL_URL`)4 例:CRUD 往返(含 save→LAST_INSERT_ID)、raw SQL rowcount、事务提交/回滚、生命周期;PG 路径由既有 `tests/test_async_orm.mojo` 回归,同步 ORM(test_orm)实测零破坏,均零 lint 诊断。
- `tests/test_wsroom.mojo` 重写为 hub 模型真连回归(fork-and-serve + flare WsClient 双 peer):logic membership(join 幂等/leave no-op/peer_ids/无 hub 广播 0 投递)、logic isolation(两房间成员独立)、fanout push + count(静默 peer 被推送——旧 drain 模型不存在的直推语义;`MEMBERCOUNT` 控制帧回显房内人数)、prune + churn(断连自动退房计数回落 + 新 peer 重连后 hub/房间存活),4/4 passed 零警告。

### Docs / 治理(2026-09-07)

- **第三方可复现基准(`deploy/bench-repro/`,PLAN 四章)**：TechEmpower Framework Benchmarks 已于 2026-03-24 官方停运(GitHub issue #10932,仓库归档只读、不接受 PR、无继任者),治理项「TechEmpower 第三方基准」的外部榜单提交通道关闭 → 转型交付 docker 一键可复现基准包:`pixi.toml`/`Dockerfile`/`bench_app.mojo` 三件自包含(镜像仅装 pixi,从**已发布** `mojo`/`nova` 包构建并预编译,零源码树依赖,供应链可逐行审计),`run_repro.sh` 一键 build→serve→`wrk -t8 -c400 -d10s`×3 取中位数。docs/benchmarks.md 新增「第三方可复现基准」章并修订 First-party 声明与跨框架对比通道表述。当前内核基线(0.13.1 裸热路径,方法学区别于 0.11.1 带中间件链的 31k/117k):4 workers **339,097** QPS / 1 worker **92,690** QPS(2026-09-07 本机采集)。安全公告渠道评估为既有 SECURITY.md/support.md 已覆盖(GitHub Private vulnerability reporting + 协调披露),采纳 GitHub Security Advisory 为公告载体,无新代码;CI 节 77 docker smoke 维持按设计 SKIP。

## [0.13.1] - 2026-09-04 — 分发包运行依赖补齐 + 文档代码块门禁收口

### Fixed

- **分发包运行依赖缺口（0.13.0 回归）**：`src/recipe.yaml` 的 conda run-deps 此前未含 `bcrypt`/`jinja2`——`nova.security.hash` 的原生 KDF 由独立 mojo-bcrypt 仓库（dev 链接，不在分发包内）提供，发布环境 `hash_password`/`verify_password` 走纯 Python bcrypt 回退，`TemplateResponse.jinja2`/`jinja2_string` 调用时 `import jinja2`；只装 `mojo + nova` 的干净环境用这两类内置能力即 `ModuleNotFoundError` → 500（2026-09-04 教程 env SIGILL/exit 132 的根因链，此前仅教程 `pixi.toml` 自声明规避）。已补入 recipe run-deps（`bcrypt >=5.0.0,<6`、`jinja2 >=3.1.6,<4`，与主项目 pixi.toml / 教程声明一致），消费者无需再自声明（既有声明保留亦无害）。顺带把 rattler-build Overdepending 警告（json/flare 与上述 python 模块）定为静态误报并写入 recipe 注释——`.mojoc` 顶层引用与 Python interop `__import__` 字符串不可静态分析，勿据以精简依赖。

### Docs

- 关闭「CI 抽取文档代码块编译」候选并落门禁边界说明：正文代码块含教学性裁剪片段（按设计不可独立编译），bookmarks 正文为独立教学化重写；每章可执行状态由 `docs/examples` chN 快照 + 终点态承载并被 `pixi run tutorial-smoke` 逐章编译覆盖（docs/examples/README.md「正文代码块与快照的关系」、scripts/tutorial_smoke.sh 头注释修正）。

## [0.13.0] - 2026-09-03 — TypedRow 类型化 ORM 读取 + 架构债务收官 + 验证资产补齐

### Added

- **TypedRow——ORM 结果集按列类型读取层（B 层遗留①）**：`nova.orm.TypedRow[T]`（`model.mojo`）在持有 `T: NovaModel` 编译期 schema 的层提供「列名 → 类型」访问器，把驱动层裸 Python tuple 直接映射为 Mojo 类型——`get_bool(name)`（原生接受 Python bool 或 int 0/1，无需再写 `Int(py=x)!=0`）/ `get_int` / `get_float` / `get_float32` / `get_str` / `cell(name)`（raw），未知列名 raise 带表名的 Error。`TypedRow[T].from_row(row)` 包装 `Engine.find_by_id/find_all` 的全列结果；`typed_rows[T](rows)` 批量包装为 `List[TypedRow[T]]`。设计取舍：exec/driver 层无 T 类型元数据（driver.mojo 头部已知注释），故转换放在唯一保留类型绑定的读取层，旧的裸 tuple 路径完全保留（向后兼容零破坏）；join/relationship 前置 `_fk` 列的 SELECT 不适用（文档注明）。`tests/test_typed_columns.mojo` 增补 typed 访问器断言（name/qty/price/ratio(Float32)/active true+false 双态/id/raw cell/未知列 raise）+ 原 raw 路径回归段。
- **metrics 默认面板 / 告警模板（docs 参考资产）**：`docs/observability-assets/nova-grafana-dashboard.json`——Grafana 默认面板（uid `nova-overview`，HTTP 层 RPS / 活跃连接 / 延迟 p50-p99，Agent 层回合 / LLM / 工具调用 / token / 故障切换 / 延迟 p95，共 9 面板，数据源模板变量 `DS_PROMETHEUS`）；`docs/observability-assets/prometheus-alerts.yml`——Prometheus 默认告警 6 条（HTTP 层 `NovaHighLatencyP95` / `NovaActiveConnectionsHigh` / `NovaRequestRateDrop`；Agent 层 `NovaAgentFallbackSpike` / `NovaAgentLLMLatencyP95` / `NovaAgentTokenBurst`）。PromQL 与告警表达式直接引用预置 10 个指标（HTTP 3 + Agent 7），无需额外埋点。`docs/observability.md` 增补「默认指标清单」表与「运维参考资产」接入说明；`docs/support.md` 将该候选方向标记为已交付（内核轨候选，运维工件不入框架代码）。
- **GPU/MAX 推理路径端到端验证**（A100 实测，2026-09-02）：Qwen2.5-0.5B 在 `NOVA_LLM_DEVICE=cuda` 下经 `MaxEngineProvider` 正确生成（此前仅 CPU 路径验证过，GPU 分支无断言级证据）。关键结论——①GPU 量化编码须用 `"bfloat16"`（权重原精度）：`"float16"` 被 MAX 引擎拒绝（`quantization_encoding of 'float16' not supported`），`int4`/`int8`/`bw4`/`fp8` 在 max 26.5 `PipelineArgs` 校验层即失败；②运行环境须显式接线 pixi env：`CONDA_PREFIX` + `MODULAR_HOME=<env>/share/max` + `LD_LIBRARY_PATH=<env>/lib` + `PYTHONHOME=<env>` + `MOJO_PYTHON_LIBRARY=<env>/lib/libpython3.14.so.1.0`（后者是 std.python 定位 `Py_Initialize` 的关键，缺了报 `symbol not found: Py_Initialize`）；③NVIDIA driver < 580 时设 `MODULAR_NVPTX_COMPILER_PATH` 指向系统 `ptxas`（如 CUDA 12.1）即可运行；④共享主机须 `CUDA_VISIBLE_DEVICES` 显式选卡。`max_engine.mojo` 模块文档与 `quantization_encoding` 参数说明同步修正；新增 `tests/gpu_smoke.mojo` 可选 GPU 冒烟（不入默认套件，头注释附完整运行前提）。
- **A 层「应用就绪」验证收官（测试资产，2026-09-02）**：worker 进程生命周期 e2e 探针 `tests/worker_lifecycle.py` + `tests/worker_lifecycle.sh`（kill -9 单 worker 后 master 500ms 轮询、15s 内自动拉起新 worker 且 `/health` 恢复；master SIGTERM 后 10s 排水窗口内优雅退出；无 orphan 残留、端口释放）+ `tests/test_worker_units.mojo`（`--workers N`/`NOVA_WORKERS` 解析与 cpu 探测）；docker 化外部库冒烟 `deploy/docker-compose.db.yml`（PG16 :15432 / MySQL8 :13306 + 健康检查）+ `scripts/db_smoke.sh`（编排 compose、以 `NOVA_TEST_PG_URL` 驱动 async ORM 全套 5 项、再以双 URL 跑 `tests/test_db_smoke.mojo` 同步驱动 CRUD+事务+`?` 占位符翻译，MySQL 走 ANSI_QUOTES）；graceful/logging/cli 基础单测（`serve_graceful(timeout_ms=0)` 早设校验 / NDJSON level 过滤文件 sink / `--help` `-h` 返回路径 + scaffold 目录树往返）。实测排坑：connector 26.7.0 纯 Python 游标多语句 DDL 残留未读结果会毒化下一条参数化查询（惰性 `@@session.sql_mode` 探测返回 None）→ MySQL DDL 拆为单语句；`/proc/<pid>/cmdline` 以 NUL 结尾致 `endswith("--worker")` 恒假 → 探针 `rstrip`；`port_free()` 需 `SO_REUSEADDR` 排除健康探测 TIME_WAIT 干扰。`tests/run_tests.sh` 接入 76（worker e2e + 单测）/77（db 冒烟，SKIP 感知）/78（三基础单测）三节，全部零告警运行。
- **B 层 DX 摩擦修复（第三方开发者实测痛点，2026-09-02）**：①**ORM 结果集值类型原生化**——`model.mojo` 新增编译期 SQL 类型推断 `comptime_sqlite_type`/`_comptime_pg_type`（Mojo 1.0 数值字段是 `SIMD[DType.x, 1]` 别名，`reflect` 名字白名单精确匹配；`Bool`/`String` 直配）：`Engine.create_table` 与 `MigrationManager.generate_create_table` 的列定义由「全 `TEXT NOT NULL`」改为按 Mojo 字段类型生成（Int 族 → SQLite `INTEGER` / PG `BIGINT`，Float64 → `REAL` / `DOUBLE PRECISION`（Float32 在 PG 为 `REAL`），Bool → `BOOLEAN`（SQLite NUMERIC affinity 存 0/1），String 及未知/自定义类型回退 `TEXT`，不破坏旧行为）；结果经驱动读出即原生 `int`/`float`，不再需要字符串解析；Bool 仍须 `Int(py=x)!=0`（Mojo interop 边界，文档已注明）。注意：仅新建表生效——存量 `TEXT` 列数据读出仍为文本，需迁移/重建以获得新语义。新增 `tests/test_typed_columns.mojo` 3 组（映射表 / 双方言 DDL 文本 / 实库往返含 `type()==int` 原生断言），orm 系回归零破坏。②**TestClient 内置 cookie 会话保持**——`nova.testing.client` 的 `TestClient` 增加浏览器式 cookie jar：自动收集响应 `Set-Cookie`、下个请求自动注入 `Cookie` 头（`Max-Age=0`/过期 `Expires` 自动删除，rotate 自动更替）；显式传入的 `Cookie` 头优先于 jar（手写 header 测试零影响）；公开 `cookie(name)` / `set_cookie(name, value)`（预置种子）/ `clear_cookies()`；请求方法签名改 `mut self`（调用侧 `var client` 全兼容）。会话测试无需再手工 `_extract_cookie_value` + `_cookie_headers` 样板——新增 `tests/test_cookie_jar.mojo` 7 项（惰性 / 自动注入持久 / 显式头优先 / destroy 清 jar / rotate 更替 / clear / seed），test_session/test_testclient/test_middlewares/test_i18n 回归全 PASS；随后对全部 31 个引用 `TestClient` 的测试文件做了全量编译+运行复核（31/31 PASS），其中 `test_agent_pipeline_http` 的轮询 helper `_poll_run` 因请求方法改 `mut self` 需把参数标注 `mut client`（模块级 def 参数默认只读、`inout` 已移除，`mut` 参数为可变借用且不消费所有权）——已修复，redis_cache 需外部 redis（run_tests.sh 自带 throwaway 实例）非本改动影响。③**单测编译降级**——`run_tests.sh` 的 `unit_run` helper：`mojo run` 路径失败（重模块 300s JIT 超时等）自动降级为 `mojo build -o /tmp/nova_unit_bin` 再跑二进制，编译错误单独呈现，二进制通过即判 PASS（标注 "via build"）。

### Docs / 治理（C 层第一波，2026-09-03）

- **0.x 阶段稳定性说明**：CHANGELOG 顶部新增固定提示（SemVer 2.0.0 下 `0.x` 阶段 MINOR 版本允许破坏性变更，升级前须核对 `### Breaking Changes` 块与迁移指南；勿在 CI 静默升级），与 support.md 版本策略呼应。
- **已知限制正式成文**：`docs/support.md` 新增「六、当前已知限制」章节——语言级 async/await 未落地（Mojo 上游待就绪，现有三路径承载并发）、Windows 不受支持（epoll/kqueue + `/proc` worker 管理 + POSIX 信号）、编译环境四环境变量（裸 exec 产物）、GPU 推理约束（driver ≥580 / `MODULAR_NVPTX_COMPILER_PATH` / `CUDA_VISIBLE_DEVICES` / `bfloat16` 量化）、ORM Bool 读取边界（SQLite 0/1 ↔ `TypedRow` 类型化读取）、性能声明可复现前提。
- **性能声明 first-party 属性标注**：`docs/benchmarks.md` 新增「First-party 属性声明」章节（数值为作者自测、Nova 0.11.1 / Mojo 1.0.0 final / MAX 26.5.0 i7-9700K 快照、未经第三方独立复现；引用须注明 first-party 属性 + 版本快照 + 硬件；第三方复现路径见「复现步骤」）；README 性能章节同步补注。

### Changed

- **迁移 ADD COLUMN 类型保真（B 层遗留②）**：`diff[T]` 此前把每个新列硬编码为 `"type": "TEXT"`（缺类型信息），导致 `generate_migration_sql` / `auto_migrate` / `autogenerate` 对 Int/Bool/Float 模型生成的迁移恒为 `TEXT NOT NULL DEFAULT ''`，与 `create_table` 的按字段类型 DDL 不一致（存量表迁移后与新建表 schema 分叉）。修复：`diff[T]` 在编译期用 `reflect[T].field_types()` 建立「列名 → SQLite 类型」映射（Int→INTEGER / Float64→REAL / Bool→BOOLEAN / String 与未知→TEXT，与 `comptime_sqlite_type` 同源），新列 `"type"` 写真实类型；`generate_migration_sql` 与 `auto_migrate` 按类型附 SQLite 安全 DEFAULT（`0` / `0.0` / `''`，保证 NOT NULL ADD COLUMN 在非空表可用——此前 auto_migrate 无 DEFAULT，非空表直接失败）；`autogenerate` 无 `column_types` 覆盖时回退到模型推导类型（覆盖 dict 仍优先，行为不变）。String-only 模型的既有迁移 SQL 逐字符不变（String→TEXT→`DEFAULT ''`），迁移系测试零破坏。新增 `tests/test_migration_v2.mojo` `test_generate_migration_sql_typed_add_column`：手工旧表（仅 id+name）→ `generate_migration_sql[Product]` 断言 `qty INTEGER NOT NULL DEFAULT 0` / `price REAL NOT NULL DEFAULT 0.0` / `active BOOLEAN NOT NULL DEFAULT 0` → `auto_migrate[Product]` 实跑 3 条 ALTER → 插入两行（一行省略 active，验证 DEFAULT 0 → False）经 `TypedRow` 读回 Bool/Int 断言。注意：仅对「模型字段类型 → 迁移列类型」生效，存量已按 TEXT 落库的表需手动一次迁移（或重建）才获得新语义（同 typed columns 注意项）。
- **`packages/` 目录清理（nova 定位落地之二）**：`packages/` 整体迁出内核——`mojo-bcrypt`（原生 bcrypt_pbkdf KDF，预编译 `.so` + ctypes 包装）迁至独立仓库 **mojo-bcrypt**（`/home/rontom/mojo_project/mojo-bcrypt`），内核/CI/部署通过 dev 链接 `../mojo-bcrypt` 引用（`pixi.toml` `[activation.env]`、`tests/run_tests.sh`、`tests/run_tests_local.sh`、`scripts/zero_warning_gate.sh`、`deploy/nova.service`）；`packages/nova_sdk/`（纯 Python Agent SDK）移入内核 `src/nova_sdk/`。分发包（recipe source）不含 mojo-bcrypt：运行时 `nova.security.hash` 在 `mojo_bcrypt` 不可用时自动回退纯 Python `bcrypt`（pixi.toml dependencies 已含 `bcrypt`），行为契约不变。Dockerfile 改为可选注入（`--build-context mojo-bcrypt=../mojo-bcrypt` + 取消注释 `ENV PYTHONPATH=/app/mojo-bcrypt`）。文档同步：`README.md`、`docs/release.md`、`deploy/nova.service` 安装步骤、`hash.mojo` 注释。
- **资源 `close()` 契约统一（架构债务 #6）**：全部 17 处 `close()` 收敛为统一契约——**幂等（可重复调用）+ 永不 raises**（后端错误内部吸收）。`nova.orm` 族全部解除 `raises`：`DatabaseDriver.close`（trait）、`SQLiteDriver`/`MySQLDriver`/`PostgresDriver`（Python 层 `conn.close()` 用 `try/except` 吸收）、`SQLiteFFIDriver`（`sqlite3_close` 失败吸收，哨兵 `0` 保幂等）、`Engine`（委托 driver）、`ConnectionPool`（`_closed` 守卫 + `_close_sqlite`/`_close_postgres` 调用 try 吸收）、`PoolSession`（委托 pool）、`AsyncEngine`（`_closed` 守卫 + Python `_close` 调用 try 吸收）；其余 8 处补齐契约 docstring：`agent.store`（SQLite conn try 吸收）、`session.store` / `cache.redis_cache` / `tasks.broker` / `tasks.history`（委托 `RedisClient.close` 幂等链）、`tasks.redis_client`（fd 哨兵 `-1` 幂等）、`mcp.client` 订阅与客户端（`_done` 标志 / 无 socket 重置）。契约语义：销毁类资源前显式 `close()` 仍为必需（Mojo move 语义下不得依赖析构自动关闭）；幂等保证「重复调用安全」，不保证「关闭后复用」。验证：ORM / pool / sqlite_ffi（-lsqlite3）/ MCP client / agent-persist / session / redis broker / history / cache 测试全 PASS。
- **上帝文件拆分（架构债务 #4，第一批）**：两个 900+ 行单文件按「单向依赖、无环」拆为包/facade+子模块，对外 import 契约零变化。
  - `nova/observability/trace.mojo`（843 行）→ 子包 `nova.observability.trace`（store → context → span → export → facade 单向依赖）：`store.mojo`（Python-backed span store、线程本地、`_now_ns`/`_new_hex_id` 等底层工具，最底层）、`context.mojo`（W3C `traceparent`/`tracestate` 解析与序列化 + 线程本地当前上下文与请求 tracestate）、`span.mojo`（span 生命周期 `trace_span_start`/`trace_span_end`）、`export.mojo`（`trace_export_ndjson`/`trace_reset`）、`__init__.mojo`（facade re-export 全部公共符号 + `TraceMiddleware`，唯一 HTTP 耦合层）。单文件最大 842 → 433 行（context）。
  - `nova/mcp/server.mojo`（928 行）→ facade + 三个实现子模块（session ← registration / session ← dispatch 单向依赖）：`registration.mojo`（`McpServer` builder 与 `mcp_init_server` 序列化，即 tool/resource/prompt 注册）、`session.mojo`（SSE 订阅池、`mcp_notify` 通知、server-initiated sampling，最底层）、`dispatch.mojo`（POST 网关、限流 token bucket、OAuth 桥、JSON-RPC 方法路由与 initialize/tools/resources/prompts handlers）、`server.mojo`（83 行 facade：`mcp_mount` 扩展缝 + 全符号 re-export，含测试引用的 `McpEventSource`/`_mcp_subscribers`/`_try_handle_response_frame`）。单文件最大 928 → 450 行（dispatch）。
  - 验证：16 个相关测试文件（trace 系 test_tracing 12/test_tracestate 21/test_sampler 10/test_otlp 8/test_observability；mcp 系 test_mcp 27/test_mcp_sse 14/test_mcp_client 15/test_mcp_client_sse 4/test_agent_as_tool；agent 系 test_agent 20/test_agent_http/test_agent_hitl/test_agent_persist/test_agent_peers/test_logfile）全部编译零错误且运行全 PASS；`src/main.mojo`（含 `src/app` 中间件闭包）全闭包编译零弃用警告。
- **上帝文件拆分（架构债务 #4，第二批）**：两个引擎级文件按「mut 引用自由函数 + 同包循环导入」模式拆平铺兄弟模块 / 子包，对外 import 契约零变化（`from nova.agent.agent import …` / `from nova.llm.provider import …` 全部保持，含私有符号 re-export）。
  - `src/nova/agent/agent.mojo`（1177 行）→ 平铺兄弟模块 + 精简 struct：`metrics.mojo`（4 个模块级自由函数 `approval_prefix`/`_wall_clock_ms`/`_monotonic_ms`/`_register_agent_metrics`）、`engine_tools.mojo`（工具执行 9 函数——`_run_pre_hooks`/`_run_post_hooks`/`_invoke_tool`/`_invoke_tool_inner`/`_invoke_peer_call`/`_invoke_peer`/`_collect_tools_json`/`_decide_and_invoke`/`_invoke_parallel`，均以 `mut agent: Agent` 为参）、`engine_loop.mojo`（ReAct 主循环 3 函数——`_estimate_prompt_tokens`/`_llm_chat`/`_run_stream_loop`）；`agent.mojo` 保留 `Agent` struct（24 字段不变）+ 公共 API + re-export 面（`AgentResult`/`AgentTurn`/`ToolCall`/`approval_prefix`/`_str_to_bytes`/`_vendor_defaults`）。**关键前提探针验证**：Mojo 1.0 容忍同包循环导入（`agent ↔ engine_tools/engine_loop` 互导成立），struct 私有字段跨模块可读写（`tool.mojo`/`http.mojo` 先例）。11 个私有方法全部转为 free function（方法体零逻辑改动，仅 `self` → `agent`）；`run_stream`/`tool_count` 保留薄包装转发。测试私有调用点同步迁移：`test_agent_toolkit`（`agent._invoke_tool`/`_collect_tools_json` 8 处）、`test_agent_peers`（`agent._invoke_peer` 2 处）改调 `engine_tools` free function。单文件最大 1177 → 560 行（agent.mojo）。
  - `src/nova/llm/provider.mojo`（882 行）→ 子包 `nova.llm.provider`（wire → sse → openai/anthropic → facade 单向依赖）：`wire.mojo`（`_json_escape`/`_str_to_bytes`，最底层）、`sse.mojo`（`_sse_data_payload`/`ContentDeltaSseSource`/`_parse_anthropic_sse`/`_parse_openai_sse` + `_tool_acc_*` 流式 tool_calls 累加器）、`openai.mojo`（`OpenAIProvider` + `chat_simple`/`chat_simple_stream`）、`anthropic.mojo`（`AnthropicProvider`）、`__init__.mojo`（facade re-export 全部符号，含测试直接引用的私有 `_parse_openai_sse`）。单文件最大 882 → 494 行（openai）。
  - 验证：21 个相关测试文件（agent 系 test_agent 20/test_agent_toolkit/test_agent_peers 4/test_agent_http/test_agent_pipeline 8/test_agent_pipeline_http/test_agent_persist/test_agent_hitl/test_agent_session/test_agent_multi 10/test_agent_as_tool；llm 系 test_llm_provider 16/test_llm_openai_e2e 20/test_llm_anthropic 13/test_llm_extra 25/test_llm_structured；a2a 系 test_a2a 18/test_a2a_client/test_a2a_http/test_a2a_e2e 5/test_sse_auth_heartbeat 16）全部编译零错误且运行全 PASS；`src/main.mojo` 全闭包编译零警告。
- **上帝文件拆分（架构债务 #4，第三批·收官）**：`src/nova/mcp/client.mojo`（830 行，此前两批清单外的最后一个大文件）→ 平铺兄弟模块 + 精简 struct，纯单向依赖无环（wire ← sse ← client）：`wire.mojo`（最底层，4 个字节/JSON 工具函数 `_str_to_bytes`/`_extract_sse_data`/`_object_has`/`_parse_input_schema`）、`sse.mojo`（SSE 通知订阅层 `McpNotification`/`McpNotificationStream`/`_split_base_url`/`_parse_notification`，依赖 wire 的 `_object_has`）、`client.mojo`（`McpClient` struct 全量保留 + 从 wire/sse 显式导入，re-export `McpNotification`/`McpNotificationStream` 保持 `from nova.mcp.client import …` 契约不变）。方法体零逻辑改动，仅 import 面拆分；`ToolInputProperty` 补显式导入消除隐式包引用弃用警告。单文件 830 → 571 行（client.mojo）。验证：mcp 系 test_mcp_client 4/test_mcp_client_sse 4/test_mcp/test_mcp_sse/test_agent_as_tool 全部 PASS（前两测试各含 4 项），`src/main.mojo` 全闭包编译零警告，lint 零诊断。至此架构债务 #4 全部完成——五个最大文件（trace 843/mcp.server 928/agent 1177/llm.provider 882/mcp.client 830）全部清理，900+ 行单文件清零。
- **示例应用迁出内核（nova 定位落地）**：`src/app/`（约 1975 行完整示例：多租户中间件、认证/会话、用户/表单 CRUD、SSE、WebSocket、LLM、Agent、OpenAPI）与完整版 `src/main.mojo`（514 行）整体迁至独立仓库 **nova-demo**（`/home/rontom/mojo_project/nova-demo`，dev 链接本地内核 `-I ../nova/src`）。内核 `src/main.mojo` 替换为极简演示入口（`GET /` + `GET /health`，保留 `--worker` / `--workers N` 三运行模式），满足 CI 零警告门禁与 wrk 扩展性门禁（`./nova --workers N`）不变。`src/recipe.yaml` source 收窄为 `nova` + `main.mojo` + `smoke_test.mojo`（示例应用不再进入内核分发包）。`tests/test_serialization.mojo` 的三个用户模型改为自包含 fixture（原 `from app.models import …` 解除）。文档同步：`docs/tutorial.md`（示例路径指向 nova-demo + 运行说明）、`docs/routing.md`（`# nova-demo/src/app/routers/api.mojo`）。验证：nova-demo 构建 + 单进程/`--workers 2` 冒烟通过；内核极简入口单进程/worker 模式验证通过；test_serialization 9/9。

### Fixed

- **MCP 池化客户端在 HTTP 代理环境挂起**（flare 0.1.6 修复）：`McpClient(use_pool=True)` 在存在 `HTTP_PROXY`/`HTTPS_PROXY` 环境变量时，对 `127.0.0.1` 等目标请求永久挂起（`test_call_tool_with_pool` 卡死）。根因在 flare `HttpClient._do_request`：wire 头按 `pool_enabled or tls_pool_enabled` 写 `Connection: keep-alive`，但读取路径仅 `pool_enabled and proxy == ""`（无代理）才走 Content-Length 定界的 pooled 读取，有代理时回退 close-delimited（EOF）读取——keep-alive 头 + EOF 读取构成死锁（服务器见 keep-alive 不关连接，客户端永远等 EOF）。此前 0.11.0 对 `tests/mcp_mock_server.py` 补 `Content-Length: 0`（第 190 行条目）仅属防御性修正，并非挂起根因。修复（flare `http/client.mojo`）：代理提前解析，非 TLS 时 keep-alive 仅当 `pool_enabled and proxy == ""`（与读取路径严格一致），有代理的池化请求改发 `Connection: close`。nova 依赖升级 flare `>=0.1.6`（`0.1.6-hb0f4dca_4`，prefix.dev）。验证：`tests/test_mcp_client.mojo` 15/15 PASS（含 `test_call_tool_with_pool`）。

## [0.12.0] - 2026-08-31 — 内核轨四项收官（任务历史 + i18n + trace 采样 + 迁移增强）

### Added

- **任务执行历史持久化与状态查询 API**（`nova.tasks.history.TaskHistory`，Redis-backed，复用既有 `RedisClient`，零 RESP 扩展）：每条任务一条 JSON 记录（`nova:tasks:history:<id>`）+ 全局最新优先索引 + 按状态索引（`nova:tasks:history:status:<status>`）；`record` / `record_started` / `record_succeeded` / `record_failed` 写入（失败自动带上错误文本、worker 名与时长，`duration_ms` 缺省时按时间戳推导），`get` / `query`（status/queue 过滤 + limit/offset 分页）/ `count` / `clear` 查询维护；`QueueWorker` 新增可选 `worker_name` 与 `history` 构造参数，接入后自动记录 running → succeeded/failed；`TaskMessage` 下沉至 `nova.tasks.types`（`nova.tasks.broker` 导入路径保持不变，向后兼容）。
- **i18n / 国际化管线**（opt-in 独立包 `nova.i18n`，沿用 `nova.session` 独立包 + 按需 import 模式）：`mount_i18n(app, locales, default_locale, catalog, …)` 注册 locale 协商中间件，协商顺序 query 参数 > cookie > `Accept-Language`（RFC 7231 q 权重，精确/语言前缀匹配，大小写不敏感）> default；请求内 `locale(req)` / `t(req, key, params)`（`{name}` 插值，回退 default locale 再回退 key 本身）、无请求版 `translate(locale, key, params)`、Jinja2 模板注入 `i18n_context(req)`（`{{ t('greeting', name='World') }}`）；消息目录为应用提供的 Python dict `{locale: {key: message}}`，核心解析逻辑在 `nova.i18n.core`（可单测）；`NovaRequest` 补充拷贝 `Accept-Language` 头。
- **trace 采样策略配置**（`nova.observability.sampler.TraceSampler`，零 SDK，对齐 OTel `AlwaysOnSampler` / `AlwaysOffSampler` / `TraceIdRatioBasedSampler`）：`TraceSampler(kind, ratio)`（`always` / `never` / `ratio`，kind 与 ratio ∈ [0,1] 构造校验，默认 always 行为不变）；`sampler_decide(sampler, trace_id, parent_sampled)` 父继承 + 根判定——携带有效入站 `traceparent` 的请求直接继承父 sampled 标志（父已采样强制采样保持 trace 完整、父未采样不再补采），根请求按配置策略判定；`sampler_ratio_sample(ratio, trace_id)` 取 trace id 高 8 字节为 64 位值、63-bit 右移后与 `ratio * 2^63` 阈值严格小于比较（`2^63` 是精确可表示的 Float64，避免 `2^63-1` 舍入导致上半个 id 空间误采样；1.0 全采样、0.0 全丢弃，同 trace id 跨服务一致采样）；`sampler_from_env()` 从 `NOVA_TRACE_SAMPLER` / `NOVA_TRACE_SAMPLER_ARG` 构造（对齐 OTel `OTEL_TRACES_SAMPLER[_ARG]`）；`TraceMiddleware(..., sampler=…)` 采样配置——未采样请求不记录 HTTP root span，但仍注入 `sampled=0` 的 `traceparent`（保留原 trace id）并回显 `tracestate`，下游可见该段未采样。
- **数据库迁移工具增强**（`nova.orm`，对齐 Alembic 的自动生成 + versions 目录组织）：新包 `nova.orm.migration_scripts` 提供 `MigrationScript`（`<NNN>_<slug>.up.sql` / `.down.sql` 脚本对读写）与 `load_migration_dir`（按版本号排序加载全部脚本）、`next_migration_number`（扫描目录取 max+1）；`MigrationManager` 新增 `autogenerate[*Ts](column_types?)` ——对比模型 struct 与数据库实际 schema 生成可逆迁移：表缺失生成 `CREATE TABLE` / `DROP TABLE`，新列生成 `ADD COLUMN` / `DROP COLUMN`，多余列（DB 有而模型无，跳过主键）生成 `DROP COLUMN` / `ADD COLUMN`（类型取 `PRAGMA table_info`），`column_types` 可选 Python dict 覆盖新增列 SQL 类型（缺省 `TEXT NOT NULL DEFAULT ''`，SQLite 安全默认）；`autogenerate_to_dir[*Ts](dir)` 自动分配编号并写出脚本文件；`migrate_dir(dir)` 按版本序应用未应用脚本（事务 + 版本记录），`rollback_dir(dir, target="")` 逆序回滚（对齐 `rollback_to` 语义，target 保留、无 down 脚本跳过）；`nova.orm` 导出 `MigrationScript` / `load_migration_dir` / `next_migration_number`。

### Fixed

- **服务端会话 Cookie 头缺失**（0.12.0 核心功能回归，2026-09-01 以 `0.12.0` 同版本 rebuild `hb0f4dca_1` 发布）：`NovaRequest.__init__` 仅把白名单头复制进 `self.headers`，Cookie 头特殊处理只写入 `_cookie_header`（供 `req.cookies()` 消费），导致 `req.header("Cookie")` 恒空——`nova.session` 中间件经 `req.header("Cookie")` 解析签名会话，i18n locale 协商与 CSRF 防护同样读该头，因此登录写出的会话永远加载不到（读侧恒 "none"，写侧 Set-Cookie 正常）。修复：`request.mojo` 将原始 Cookie 头同时写入 `self.headers["Cookie"]`（保留未解析原值，`cookies()` 行为不变）。经验证：`tests/test_session.mojo` 迁移为真实断言后全 10 节通过（含跨请求持久化、destroy、rotate、TTL 过期）。
- **测试断言真实性**：Mojo 1.0.0（ed45d567）的 `assert` / `debug_assert` 被编译器静默编译为空操作（`assert False` 通过且 exit 0，`abort()` 正常），此前 84 项测试"全绿"系假阳性。新增 `nova.testing.check`（`check(cond, msg)`，失败打印并 `abort()` → SIGABRT/exit 132，可被 `run_tests.sh` 退出码判定捕获）。**全量测试已迁移为真实断言**（2026-09-01）：`tests/test_serialization.mojo`、`tests/test_di.mojo`、`tests/test_wsroom.mojo` 的裸 `assert` 全部替换为 `check`；`tests/test_orm.mojo`、`tests/test_rel_mig.mojo` 的 `if 失败: print; return` 假绿模式（退出码恒 0）改为 `check`；`tests/test_static.mojo`、`tests/test_template.mojo` 的 `_assert_*` 辅助函数内部改为 `check`；`tests/test_sqlite_ffi.mojo`、`tests/test_gateway_wsgi_asgi.mojo` 的 `_assert_true` 失败时 `abort()`（保持无 `raises` 签名以零改动调用点）；`tests/test_openapi_auto.mojo` 内联 `if/print` 链改 `check`。迁移即验证——`test_di` 第 7 节立即暴露真实回归：测试未调用 `di_cache_hotpath()` 导致 `build_scope_dict` 读取不存在的 `sys._nova_di_keys` 返回 500（裸 assert 空转时被掩盖），测试补 setup 后修复。门禁验证：`check` 失败触发 abort（exit 非零），`run_tests.sh` 全量 84/84 通过（含零警告门禁与性能双门禁，`test_sqlite_ffi` 与 H3 用例按 run_tests.sh 既有 `-lsqlite3` / `-lpython3.14` 构建路径验证）。

## [0.11.1] - 2026-08-31 — HTTP/3 GIL 修复

### Fixed

- **HTTP/3 后台线程 Python 崩溃修复**：`_h3_entry` 是裸 pthread,无 Python 线程状态;构造 `NovaRequest` 时首个 `Python.dict()` 在 CPython 3.14 崩于 `PyDict_New`(`_Py_freelists_GET` 读未初始化线程状态的 per-thread freelist)——MAX Python interop 在独立 pthread 调 Python C API 未持 GIL(工具链缺陷,全量测试节 65 必败)。现在请求处理期间手动 `PyGILState_Ensure`/`PyGILState_Release`(构建须链接 libpython:`-Xlinker -L<env>/lib -Xlinker -lpython3.14`,与 `nova.orm.SQLiteFFIDriver` 的 `-lsqlite3` 同模式),H3 测试 5 断言恢复通过(连跑 3 次无崩溃)。`mojo run`/JIT 无法解析外部符号,与 sqlite-ffi 同样须 `mojo build`。

## [0.11.0] - 2026-08-31 — AI Agent 栈补齐 + 服务端会话

### Added

- **McpClient 提示词方法**：新增 `list_prompts()` 与 `get_prompt(name, arguments_json="{}")`，客户端补齐 prompts 原语对称支持（服务端 `prompts/list` + `prompts/get` 早已具备），枚举与渲染提示词模板。
- **A2A 标准发现端点**：`A2AAgent.mount` 自动注册协议固定路径 `/.well-known/agent-card.json`（位于 origin 根，与挂载路径无关；同一 origin 后挂载的 Agent 覆盖），`A2AClient.discover()` 从标准端点获取 AgentCard，与生态互操作对齐。
- **AI Agent 栈专题文档补齐**：新增 `docs/mcp.md`（MCP 服务与客户端——McpServer 工具/资源/提示词注册、`mcp_mount` 挂载、内置 file:// sqlite:// http:// 资源处理器、OAuth+PKCE 鉴权、McpClient 全方法、限流与 SSE 通知）、`docs/a2a.md`（A2A 代理协议——A2AAgent 全方法、TaskStatus 状态机、A2AClient、SQLite 持久化、SSE 事件流与续传）、`docs/llm.md`（LLM Provider——OpenAI/Anthropic/OpenAICompat 与厂商工厂、流式 SSE、`chat_structured` 结构化输出、CostLedger 成本台账、FallbackProvider 回退、MaxEngineProvider 本地推理）、`docs/dev.md`（开发工具与热重载——`nova` CLI 命令与选项、Runner 进程管理、DevServer 轮询热重载）。`mkdocs.yml` 中「AI Agent 栈」改为分组导航并注册 4 份新文档，`docs/ai-stack.md` 三个章节补充指向专题文档的链接；顺带修复 `mkdocs.yml` 原有 YAML 语法错误（教程标题双冒号）。验证：`mkdocs build` 通过；文档引用的 8 个测试全 PASS。
- **MCP Sampling（服务端发起采样）**：`McpServerCapabilities` 新增 `sampling` 字段，initialize 响应按需声明 `"sampling": {}`；新增 `mcp_request_sampling(messages_json, max_tokens, system_prompt="", temperature=1.0, stop_sequences="[]") -> Int`（向 SSE 订阅池广播带 id 的 `sampling/createMessage` **请求帧**，id 自增）与 `mcp_poll_sampling_result(request_id) -> Optional[String]`（轮询客户端应答）；`_dispatch_json_rpc` 现在识别"无 method、有 id"的 JSON-RPC **响应帧**并归入 sampling results（含 error 响应保真）。客户端配合：`McpClient.open_notification_stream()` 收到请求帧后 `reply_to_sampling(request_id, result_json)` 回帖。测试：`test_mcp_sse` 新增 4 项（请求帧广播含 id/method/params、结果轮询与消费一次、error 响应保真、请求帧/通知/非法 JSON 不误判、caps 序列化）。
- **McpClient SSE 通知订阅**：`McpClient.open_notification_stream(recv_timeout_ms=500) -> McpNotificationStream`——纯 Mojo 传输（flare `TcpStream` + `HttpDownload` 手写带 `MCP-Session-Id`/`MCP-Protocol-Version` 头的 GET wire，零 Python urllib 依赖，遵守客户端既有约束）；`McpNotificationStream.next()` 拉取式消费 SSE 帧（`McpNotification`：method/params/is_request/request_id；`: keep-alive` 心跳帧自动跳过；接收超时返回 `None` 且流保持存活，服务器关闭后返回 `None` 永久）。`tests/mcp_mock_server.py` 新增 SSE GET 端点（`mode=short|long&notify=N`）；新测试 `tests/test_mcp_client_sse.mojo` 4 项（短流 drain 到 EOF/长流超时保活/未连接守卫/应答采样 wire）。
- **A2A 跨进程 e2e**：新增 `tests/nova_a2a_app.mojo`（真实 Nova app 挂载 A2AAgent + `/health`，监听 127.0.0.1:18090）与 `tests/test_a2a_e2e.mojo`（`A2AClient` 全流程：card/discovery、create→get→status 任务生命周期、artifact 文本提取、send_message 追加、SSE stream 事件序列、未知任务 404），`run_tests.sh` 新增节 71 编排 build+spawn+kill（复用 graceful 节模板，含残留进程清理）。
- **服务端会话（Server-Side Sessions）**：新增 `nova.session` 模块——会话数据存服务器端（`memory` 进程内 dict / `redis` 共享存储），浏览器只持不透明签名 Cookie（`<sid>.<b64url(hmac-sha256)>`，篡改/伪造在存储查询前即被拒）。API：`mount_session(app, secret, cookie_name="sid", max_age=604800, secure, http_only, same_site, backend, redis)` 注册中间件；处理器侧 `session_get(req)`（惰性创建 dict）/ `session_set(req, key, value)` / `session_touch(req)` / `session_destroy(req)`（删存储+过期 Cookie）/ `session_rotate(req)`（防会话固定，旧 id 立即失效）/ `session_id(req)`。会话 id 为 128 位 `/dev/urandom` 随机；内存后端惰性 TTL 过期（`sys._nova_session_mem`）；Redis 后端键 `nova:session:<sid>` 原生 TTL、连接 fd 停靠 `sys._nova_session_redis_fd` 复用（`RedisResponseCache` 同款模式），多 worker/多节点部署必须选 Redis。实现要点：中间件经 `req.di`（Python dict 引用拷贝）在 `pipeline.next(req^)` move 后读写会话标志（`_nova_session_id`/`_modified`/`_destroy`/`_rotate`/`_old_id`）；惰性会话——只读请求不创建不落 Cookie。测试：`tests/test_session.mojo` 10 节（签名往返/篡改拒/错误密钥拒/畸形拒/惰性创建/跨请求持久/destroy/rotate/TTL 过期/Redis 后端 SKIP 优雅降级），run_tests.sh 节 72。文档：`docs/sessions.md`（启用/API 表/配置参数/后端选型/安全说明）已注册 mkdocs。

### Other

- **Prefix 分发打通与 0.10.0 补传**：核实 prefix.dev `mojo-force` 频道自 0.5.0 起持续分发（此前评估误判为"上传暂缓"）；bump `recipe.yaml` build number 3→4 补传 **含 MCP Sampling / McpClient SSE 订阅 / A2A e2e 全栈的最新 0.10.0 源码**（`nova-0.10.0-hb0f4dca_4`，直链 200 + 干净下游项目 `pixi add` 解析精确锁定 sha256 验证）。修复 recipe 构建依赖：宿主 mojo 需 `MODULAR_HOME` 才能定位 std.mojoc，build script 由 mojo 二进制路径自动推导（通用自洽）。
- **支持政策与维护承诺**：新增 `docs/support.md`（版本策略 SemVer/支持窗口 当前+上一 MINOR/安全更新 72h 响应 SLA/发布节奏/维护治理/路线图规划），mkdocs 注册；满足商业选型对 LTS 书面承诺的要求。
- **供应链透明 (SBOM)**：新增 `DEPENDENCIES.md`（85 个锁定依赖，name/version/build/channel 全表）+ `scripts/gen_sbom.sh`（从 `pixi.lock` lock v7 自动生成），满足 OWASP 供应链安全审计要求。
- **迁移指南补全**：`docs/migration-guide.md` 补 0.8.0/0.9.0/0.10.0 升级路径——0.10.0 破坏性变更集中清单（`max_body_size` 默认 10 MiB、`json()` 默认 nosniff、`Nova.mcp()` → `mcp_mount()`、`flare.http` → `nova.http`、observability 导出面收敛）+ 机械迁移步骤 + 自检清单更新（79 passed）。
- **分发表述统一**：README / `docs/release.md` 移除"GitHub Releases 已启用"矛盾声明，统一为"Prefix conda channel 为主渠道、GitHub 仓库私有不公开源码分发"；内部评估报告（12 份 `research_*.md`）移出 git 索引并加入 `.gitignore`。
- **bench 回归门禁修复**：`tests/bench.py` `--max-drop` help 字符串含未转义 `%`（f-string 求值后 `>N% vs`），Python 3.14 的 argparse `_check_help` 严格校验抛 `ValueError: badly formed help string` 导致节 55 必败；改为 `%%` 转义（argparse 格式化时还原为 `%`），`--help` 与门禁恢复正常。

## [0.10.0] - 2026-08-28 — 生产加固四件套 + 架构债务清理 + 评价报告闭环

### Changed

- **可信代理支持**（生产加固，高优先）：此前全栈无 `X-Forwarded-For` / trusted-proxy 处理——反代部署时限流、审计、日志都拿不到真实客户端 IP，且伪造头无法校验（评价报告点名的工程性缺口）。现新增 `Nova.set_trusted_proxies(List[String])` 与 `NovaRequest.client_ip()` / `peer_ip()`（`_peer_ip`/`_trusted_proxies` 字段，构造第三参默认空列表，`_grab_header("X-Forwarded-For")`）。算法（nginx/Gin 式）：默认无 trusted 时 `client_ip()` 直接返回 peer 忽略 XFF（防伪造）；peer 在 trusted 列表时右到左扫 XFF 返回第一个非 trusted hop；全 trusted 取最左。`NovaAppHandler` 两处构造点与 `testing.Client.from_app` 同步透传；logger 中间件 IN 行追加 ` from <client_ip>`。测试：`tests/test_trusted_proxy.mojo` 7 断言（无 trusted 忽略伪造/单 trusted/多级 XFF/全 trusted 取最左/空列表/透传），run_tests.sh 节 16a。

- **请求体大小限制默认化**（生产加固，防 DoS，高优先）：`Nova` 的 `max_body_size` 默认从 None（无限制）改为 **10 MiB**（`10*1024*1024`），避免内存耗尽型攻击；`set_max_body_size(-1)` 显式恢复无限制。测试：`tests/test_body_limit.mojo` 9 断言（默认 10MiB 通过/超限 413/负值禁用），run_tests.sh 节 16。

- **防 JSON 劫持输出**（生产加固，安全默认值，中优先）：`responses.json()` 快捷响应此前不带 `X-Content-Type-Options: nosniff`（需显式启用 SecurityHeaders 才有），现统一在 `json()` 设置 `nosniff`——安全头默认带上。测试：`tests/test_json_security.mojo` 3 断言（nosniff 头存在/自定义头不被覆盖/其他响应不受影响），run_tests.sh 节 16b。

- **收敛导出面**（架构债务 #5）：`nova.observability` 与 `nova.orm` 的顶层 `__init__` 从"全量转发底层实现"收敛为"只暴露公共 API"，对比 `a2a/__init__` 的克制范式。

  - `nova.observability.__init__` 现只 re-export 类型、中间件与官方入口：`MetricsMiddleware`/`HealthRegistry`/`TraceContext`/`TraceState`/`TraceStateEntry`/`TraceMiddleware`/`OtlpExporter`、`liveness_handler`/`readiness_handler`、日志公共面（`LoggerConfig`/`log_json`/`log_debug`/`log_info`/`log_warn`/`log_error`/`log_configure_file`/`log_close_file`/`LOG_LEVEL_*`）、`otlp_export_now`。底层 `metrics_*`（counter/gauge/histogram/inc/set/gauge_add/observe/render/reset）、`health_*`（register/clear/check_count/has_check/status_json/ready_json 等）与 `trace_*`（parse/build/span/export/reset 等）原始操作函数，以及字段构造辅助 `fields_of*`，全部退回各自子模块（`nova.observability.metrics`/`health`/`trace`/`logger`），按需直连导入。
  - `nova.orm.__init__` 移除私有符号 `_mig_to_py_dict` 的导出，回归子模块 `nova.orm.migration`。
  - 测试适配：`test_tracing`/`test_tracestate`/`test_otlp` 的 `trace_*` 函数改从 `nova.observability.trace` 导入；`test_migration_v2` 删除未使用的 `_mig_to_py_dict` 导入。`nova.__init__`、`nova.utils.logging`（走子模块）与全部应用代码零改动。

  验证：`mojo precompile nova` 零警告零错误；`test_observability`/`test_tracing` 12/12/`test_tracestate` 21/21/`test_otlp` 8/8/`test_migration_v2` 10/10/`test_orm` 全过；`main.mojo` 构建通过；lint 无新错误（tests/ 的 `-I src` IDE 假阳性除外）。

- **注释语言统一**（评价报告建议 #6）：`src/` 下 18 个代码文件约 170 处中英混杂注释/docstring 清理为纯英文规范注释，工程过程性批注（「方向一/方向二」「第 N 阶段」「Order kept to minimise diff」「【修复】」等）移除或改写为自描述的规范注释。

  - 覆盖：`core/request.mojo`（后半段全中文的 `param`/`query`/`header` docstring 与行内注释）、`core/middleware.mojo`（头注释 + `Pipeline` 洋葱 docstring + 行内注释）、`routing/router.mojo`（Segment Trie 全部 14 处）、`http/responses.mojo`（`json`/`html`/`text`/`redirect`/`set_cookie` docstring）、`observability/otlp.mojo`（头部 Zero-SDK 说明 + 编码要点 + helper 注释）、`llm/max_engine.mojo`（头部「方向二」整段重写为英文、保留全部技术信息：调用链/GPU 驱动限制/单例缓存）、`agent/multi.mojo`（「方向一最后一块」整段重写）、`agent/agent.mojo`/`agent/http.mojo`/`agent/__init__.mojo`/`mcp/client.mojo`（阶段批注移除）、`cli/runner.mojo`/`cli/commands.mojo`（字段注释 + 生产/开发模式 docstring +「【修复】」批注）、`app/database.mojo`、`orm/sqlite.mojo`、`a2a/client.mojo`、`main.mojo`、`nova_reload_handler.py`。
  - 刻意保留：运行时字符串（如 `"Nova 404: Route not found"`）、README 章节引用（otlp/main 的 `"版本与兼容性承诺"`，指向真实章节）、发布配置 `recipe.yaml` 注释。
  - 纯注释改动，零行为影响。

  验证：`mojo precompile nova` 零警告零错误；`test_router` 12/12、`test_middleware` 8/8、`test_observability`、`test_otlp` 8/8、`test_agent` 20/20 全过；`main.mojo` 构建通过；lint 零错误。

- **benchmark 稳定性**（评价报告建议 #7）：`bench.py` 门禁此前是**单次** raw-connect 测量（5000 req/100 并发/min 8k QPS），测量时长仅 ~0.6s、无预热，且与机器负载敏感区间（实测系统负载 ~11 时单次仅 4.4-8.0k QPS）过近——瞬时负载尖峰即可打穿门禁，偶发假阳性。现按报告建议双管齐下：

  - **测量方法稳定化**：`bench.py` 新增 `--samples N`（默认 5）与 `--warmup N`（默认 1000）。正式采样前先发 1000 请求预热（滤掉启动/连接路径慢热），再对 N 次采样取**中位数** QPS 与中位错误率作为门禁依据——单样本尖峰不再翻转结果（实测单样本区间 7393-9021 而中位数 8001）。`run_tests.sh` 节 55 与 CI smoke gate 统一为 `--requests 10000 --concurrency 100 --min-qps 5000 --samples 5 --warmup 1000`。
  - **相对基线硬失败**：baseline 对比从"20% 仅警告"升级为 `--max-drop`（默认 30%）**硬失败**，且对比基于中位数——即使绝对门禁放宽，真实性能回归仍被相对对比捕获。安静时段运行 `python3 tests/bench.py --baseline` 记录基线（写入 `tests/.bench_baseline`，已入 `.gitignore`）；高负载机器误报时打印重录提示。
  - 绝对门禁从 8000 下调至 5000：CI 干净 runner 上 raw-connect 吞吐远超该值（且后面有 wrk 60k keep-alive 硬门禁兜底），本地高负载机器中位数仍留有余量，真实回归（跌至 4k 以下）必被抓。

  验证：本地 4-worker 实测——3 样本模式中位数 8908/8839 PASS、5 样本模式中位数 8001 PASS（0 错误，总时长 ~6s）；单样本含 4640 尖峰时中位数 6155 正确触发相对基线 30% FAIL（exit=1），证实双门禁联动；`python3 -m py_compile` 与 `bash -n` 语法检查通过。

- **所有权标注与资源生命周期显式化**（架构债务 #6）：Mojo 1.0 参数默认即不可变借用（`var`=所有权转移、`mut`=可变借用），此前资源生命周期只靠 15 处手动 `close()` 纪律约定。本次把纪律提升为显式的所有权契约。

  - **补 move ctor**：`AgentPersistence`（SQLite 连接）与 `RedisResponseCache`（独占 `RedisClient`）此前为 `Movable` 但无显式 move ctor，现与 `RedisClient`/`TaskBroker`/`AgentSession` 对齐，资源可安全独占转移（`def __init__(out self, *, deinit move: Self)`）。
  - **统一所有权 docstring**：全部 14 个资源类型的 `close()` 补上所有权契约，明确两类语义——独占型（`Movable`，close 必须显式调用、不可依赖析构，move 语义下自动 close 有 double-close 风险：`RedisClient`/`TaskBroker`/`RedisResponseCache`/`AgentPersistence`/`SQLiteFFIDriver`/`ConnectionPool`）与共享型（Python 引用计数，所有 copy 共享同一连接，等全部 copy 用完后再 close 一次：`Engine`/`SQLiteDriver`/`PostgresDriver`/`MySQLDriver`/`PooledSession`/`AsyncEngine`）。`McpClient.close` 说明其无 socket（每 RPC 自开 `HttpClient`）；`DatabaseDriver` trait 契约补充"close 必须幂等"。
  - 全部 26 处 `self.x = x^` 转移点核查确认均有 `var`（owned）参数标注，`PooledTaskBroker(var broker)` 为唯一资源独占转移入口。

  验证：`mojo precompile nova` 零警告零错误；`test_orm`/`test_async_orm` 5/5/`test_redis_cache`/`test_agent_persist`/`test_background_tasks` 10/10/`test_task_scheduler` 5/5/`test_mcp_client` 13/13（含 `test_close_resets_state`）全过；`main.mojo` 构建通过；lint 零错误。

- **拆分上帝文件**（架构债务 #4）：三个超长单文件按职责收敛为 10 个模块，每个职责单一、依赖单向无环（纯增量拆分，`__init__`/测试/下游的 import 面与符号全部保持兼容）。

  - `nova.agent.agent.mojo` 1688 行 → **1177 行**。迁出三类独立逻辑：值类型（`ToolCall`/`AgentTurn`/`AgentResult`/`PeerAgent`/`_LlmReply`/`_tool_calls_from_json` 等，含 `AgentResult`/`AgentTurn`/`ToolCall` 的对外 re-export）至新 `agent/types.mojo`；LLM 供应商预设与工具输出 schema 校验（`_VendorDefaults`/`_vendor_defaults`/`_stream_reply`/`_validate_tool_output`/`_schema_error_payload`）至新 `agent/vendor.mojo`；并行工具执行器（`_parallel_call_tools`/`_str_to_bytes`，Python 线程池 fan-out）至新 `agent/parallel.mojo`。`Agent` 引擎本体（Mojo 的 struct 方法不能跨文件，约 1020 行）留在原文件。

  - `nova.agent.http.mojo` 1462 行 → **432 行**。按依赖单向链拆四模块：`agent/http_state.mojo`（144 行，`sys._nova_agent` store 访问器 + SQLite 持久化辅助 + approval 条目辅助）、`agent/http_events.mojo`（294 行，`AgentEventSource`/SSE 事件总线/`agent_events_handler`）、`agent/http_approval.mojo`（442 行，审批门：暂停/恢复/approve/reject/status + `_build_agent`/`_install_approval` 构造辅助 + 序列化）、`agent/http_pipeline.mojo`（310 行，pipeline HTTP 面：`register_pipeline` + 后台运行 + 轮询）。`http.mojo` 保留主 handler 区并在尾部 re-export 全部符号（含测试直接 import 的 `_sse_register`/`_sse_close`/`AgentEventSource` 等），`nova.agent.__init__` 与 `main.mojo` 的 import 零改动。依赖方向：`http → http_approval → http_events → http_state`,`http_pipeline → http_state`,严格单向无循环。

  - `nova.graphql.types.mojo` 986 行 → **652 行**。tokenizer + 递归下降解析器（`_tokenize`/`_parse_document`/`_parse_*` 等 13 函数）迁至新 `graphql/parser.mojo`（344 行），`GraphQLSchema` 引擎经单向 import 消费；`TypeKind`/`FieldDef`/`ObjectType`/`EnumType`/`InputType`/`GraphQLSchema` 导出面不变。

  验证：`mojo precompile nova` 零警告；lint 零错误；11 个 agent 测试全过（agent 20/20、http 5+5、hitl 5、pipeline 8、pipeline_http 6、persist、peers 4、as_tool/session/toolkit/multi）；`test_graphql` 25/25；`main.mojo` 构建 + 起服 8080 端到端 `/health` 正常、NDJSON 日志链路无异常。

- **合并双日志系统**（架构债务 #3）：`nova.utils.logging` 此前是与 `nova.observability.logger` 并存的第二套日志实现（printk 纯文本、`[tag] LEVEL: msg` 格式、stdout），`main.mojo`/`cli`/`ws`/`app.middlewares`/`app.database` 6 处入口经 `Logger(tag, level)` 对象 API 走它，而 observability 的结构化 NDJSON（stderr、`ts/level/msg/fields` 字段、ELK/Loki 可摄取）只覆盖框架自身——同一框架两套日志输出。现 **observability 结构化日志成为唯一实现**，`utils/logging.mojo` 收敛为**薄适配层**：`Logger` 保留同名同签名 API（`error`/`warn`/`info`/`debug` + `LOG_LEVEL_*` 常量 + `printk`/`panic` 工具函数），方法体委托 `nova.observability.logger.log_json`，`tag` 作为结构化字段随记录输出——调用点零改动（6 文件 import 不变），所有记录统一 NDJSON 写 stderr。level 过滤仍在委托前短路（纯 Int 比较，DEBUG 调用在 WARN 级 logger 上零 Python 开销，`middlewares/core.mojo` 的性能注释场景不受影响）；`error` 保持无条件输出。验证：`mojo precompile nova` 零警告；冒烟 5 断言（info/error/warn 输出 NDJSON 含 tag、debug 与低 level 被过滤、printk 走 stdout）；`test_observability`（含 logger_config_level_filter/rank）与 `test_middlewares` 20 用例全过；`main.mojo` 构建 + 端到端起服 8080，`/` 与 `/health` 正常，stderr 日志全部为 `{"ts","level","msg","tag"}` NDJSON（含 `Database` 等各 tag）。

- **收敛双底层抽象**（架构债务 #2）：`flare.http` 此前以 47 处直接 import 泄漏进 nova 业务层（`mcp/client.mojo`、`a2a/client.mojo`、`llm/provider.mojo` 等绕过 `nova.http` 直接使用 flare 的 `HttpClient`/`Request`/`HeaderMap`，`core/request.mojo` 直接吃 flare 的 `FormData`/`Cookie`/`MultipartForm` 原语），而 `nova.http` 只覆盖响应构建面——同一 HTTP 栈存在两个入口。现 **`nova.http` 成为 flare.http 的唯一窗口**：新增 15 个薄转发模块（`client`/`request`/`headers`/`response`/`cancel`/`body`/`server`/`handler`/`url`/`cookie`/`form`/`multipart`/`encoding`/`error`/`auth`），`nova/http/__init__.mojo` 汇总 re-export `HttpClient`/`HttpDownload`/`get`/`post`/`put`/`delete`/`head`/`Request`/`Response`/`Status`/`HeaderMap`/`Cancel`/`CancelCell`/`ChunkSource`/`Cookie`/`CookieJar`/`FormData`/`MultipartForm`/`compress_gzip`/`Url`/`HttpServer`/`ServerConfig`/`not_found`/`Handler`/`BasicAuth`/`BearerAuth` 等全部公共原语（类型同一，re-export 零运行时开销）。全仓库 60+ 文件的 `from flare.http` 改走 `from nova.http`（mcp/a2a/llm/agent/graphql/devtools/observability/security/middlewares/routing/core/validation/serialization/cache/gateway/testing/app/controllers/tests），`core/request.mojo` 适配层一并收敛——`nova.http.__init__` 刻意**不** re-export `sse.mojo`（`sse` → `core.request` → `nova.http` 会构成包初始化循环，SSE 仍由 `from nova.http.sse import ...` 显式加载）。flare 仅存于 `nova/http/` 目录内部（实现层）及传输层依赖（`flare.tcp`/`flare.tls`/`flare.net`/`flare.runtime`/`flare.ws`/`flare.crypto`/`flare.quic`，非双底层范畴）；`tests/test_template.mojo` 保留 `flare.http.template._slice` 白盒私有符号。附带修复 `run_tests.sh` 节 65：`test_h3.mojo` 编译缺 `-I src`（flare 位于 env lib 无需 include，收敛后 nova 需要）。验证：`mojo precompile nova` 零警告；全量 69 节通过（API 集成 74 passed、benchmark 4-worker PASS），h3 端到端 5/5（QUIC GET/POST/404 + 共享 TCP handler）。

- **解除 app↔mcp 循环依赖**（架构债务 #1，评价报告 `research_report_nova_project_review.md`）：`Nova.mcp()` 方法此前从 `nova.app` 静态导入 `nova.mcp.server`，而 `nova.mcp.oauth`（`mount_oauth`）反向依赖 `nova.app`，形成 partial-initialization 循环——`nova.mcp.oauth` 因此长期被排除在 `nova.mcp.__init__` re-export 之外。现移除 `Nova.mcp()` 与 `app.mojo:33` 的 mcp import，改为在 `nova.mcp.server` 提供独立扩展挂载 `mcp_mount(mut app, path, server^)`（`mcp_init_server(server^)` + `app.post/get` 两个路由），与 `mount_oauth(app)` / `A2AAgent.mount(app, path)` / `GraphQLHandler.register_routes(app)` 的"外围依赖核心"模式统一，依赖图恢复单向（app ← mcp）。同步解锁 `nova.mcp.oauth` 全量 re-export（`mount_oauth`/`pkce_*`/`oauth_exchange_code`），顶层 `nova` 包新增 `mcp_mount`/`mount_oauth`/`mcp_set_oauth_required`/`pkce_pair`/`pkce_challenge` 导出。PLAN.md #19 与 strategy-v1 A1 的 API 引用同步更新。测试：`mojo precompile nova` 零警告；facade 8/8、agent_as_tool 4/4（含 `mount_oauth(app)` 全流程）、mcp 27/27、mcp_sse 10/10、mcp_client 13/13 全绿。

### Added

- **优雅关闭请求排空**（生产加固，运维正确性，中优先）：此前 worker 的 `SIGTERM → 等 10s → SIGKILL` 无"停止收新请求 → 排空 in-flight → 退出"语义。新增 `Nova.run(..., graceful_shutdown_ms=...)` 与 `nova.graceful.serve_graceful`（`main.mojo` 的 worker 与单进程模式均挂 `graceful_shutdown_ms=10_000`）。

  - **为什么不能用 Python 信号 handler**：编译产物主线程跑 flare reactor 期间永不返回 Python 字节码，Python 信号 handler（只在主线程执行）永远不会触发。
  - **为什么不能用 `pthread_sigmask` + `sigtimedwait`**（第一代方案，探针实测证伪）：Mojo 运行时在 `main()` 前创建 8 个工作线程（`🔥 Thread0..7`，空信号掩码），进程级 SIGTERM 直接投递给它们触发默认终止（exit 143）——只在 main + 看门狗上屏蔽信号无效。
  - **现方案：进程级信号处置 + 固定地址 flag 页 + 看门狗轮询**：`mmap` 固定地址 `0x600000000000`（`MAP_FIXED_NOREPLACE`，冲突即干净报错）flag 页；`signal()` 安装 async-signal-safe handler（单次原子 store，无 malloc/锁/Python）——disposition 是进程级的，覆盖全部线程；看门狗 pthread 每 200ms 轮询 flag，置位即调 flare 线程安全的 `HttpServer.drain(timeout_ms)`（reactor 经 wakeup fd 唤醒，排空 in-flight 后退出主线程 serve 循环）。主线程保持可靠同步路径（reactor 跑 pthread 会在 `NovaRequest.__init__` 的 `Python.dict()` 段错误，初代尝试实测）。mmap/munmap 的 `external_call` 签名与 flare io_uring 驱动保持一致（同名符号冲突）。

  - 验证：`tests/demo_graceful.mojo`（3s 慢 handler + `/health` 就绪路由）+ run_tests.sh 节 70——SIGTERM 中途终止 in-flight 请求，断言 curl 200、进程 exit 0（非 143）、日志含 `graceful shutdown requested` 与 `exited cleanly`；SIGINT 路径同样通过。

### Fixed

- **`unsafe_alloc` 内存误用 glibc `free` 释放崩溃**（`src/nova/http/http3.mojo` 与新增 `src/nova/graceful.mojo`）：Mojo 运行时分配器分配的内存须用 `Pointer.unsafe_free()` 释放，glibc `free()` 会触发 `free(): invalid pointer` 中止——优雅关闭端到端验证暴露，http3 的 `_free_raw` 同款潜在 bug 一并修正。

- **`run_tests.sh` 端口就绪检查竞态**（README 收尾清单"端口就绪检查健壮性"）：`check_port_free` 此前在服务器**启动之后**才调用——若服务器快速绑定 8080，`/dev/tcp` 探测会连接上**自己刚启动的实例**而误报"端口被占"（启动延迟掩盖了该竞态，属不稳定偶发失败）。现改为在单进程段与 4-worker benchmark 段**启动服务器之前**做 fail-fast 探测（stale 进程残留会应答健康探针并污染结果/基准数据），启动后仅以 `wait_for_nova`（curl `/health` + `{"status":"ok"}` 精确匹配）作为唯一就绪契约。

## [0.9.0] - 2026-08-28 — GraphQL over HTTP 挂载 + OTLP 版本单一来源

### Added

- **GraphQL over HTTP 挂载层**（P3-2，新增 `src/nova/graphql/http.mojo`，导出 `nova.graphql.GraphQLHandler`）：GraphQL 核心类型层（类型注册/query/mutation/resolver/execute/introspection/to_sdl）此前无 HTTP 出口，现补齐——`GraphQLHandler(schema).register_routes(app)` 挂载 `POST /graphql`（JSON body `{query, operationName, variables}` → 200 `{"data":...}` / 4xx 错误，`GET /graphql?query=...` 支持 introspection 与工具类查询，application/graphql 内容类型）。schema 经 `GraphQLSchema.export_state()` / `from_state()` 快照为 Python dict 挂到 `sys._nova_graphql` 槽位（路由 handler 是 thin 闭包无法捕获 schema，Mojo 1.0 无模块级可变全局，参照 P3-1 DevTools 的 sys 槽位模式）；快照持有 Python 集合活引用，恢复的 schema 与原 schema 保持同步（变更后状态实时可见，`test_state_live_after_mutation` 覆盖）。错误处理：非法 JSON → 400、缺 query → 400、未知字段 → 200 带 `errors`。测试：新增 `tests/test_graphql_http.mojo`（9 用例：query/operationName/GET/variables/mutation/400s/introspection/errors/状态同步，run_tests.sh 节 69）。
- **OTLP SDK 版本号单一来源修复**（P3-3）：`nova.observability.otlp._sdk_version()` 此前硬编码 `"0.4.1"`，与根目录 `VERSION`（当前 0.8.0）脱节，违反 README"版本号单一来源为根目录 VERSION 文件"约定——`telemetry.sdk.version` / scope `version` 资源属性会报告错误版本。现改为读取根目录 `VERSION` 文件（镜像 `main._framework_version` 模式），缺失时 fallback 到 `"0.8.0"`；同步把 `main.mojo` 的 fallback 常量从 `"0.4.0"` 更新为 `"0.8.0"`。测试 `tests/test_otlp.mojo` 新增断言：`telemetry.sdk.version` 属性存在且等于 `_sdk_version()`（8/8 全绿）。

## [0.8.0] - 2026-08-27 — Datastar/HTTP3/Redis 分布式栈 + DevTools 自省

### Added

- **Datastar SSE 超媒体集成**（P2-1，新增 `src/nova/datastar.mojo`，导出 `nova.datastar`）：`patch_elements` / `patch_signals` 直接生成 Datastar 1.0 协议的 `datastar-patch-elements` / `datastar-patch-signals` SSE 事件（`data: 键 值` 行式协议，非整体 JSON）。复用 flare `SseEvent` + `SseChannel`，天然配合 P1-1 的 `SseReplayBuffer` 断点续传；`PatchElements`（selector / mode 八态 / namespace / View Transition）与 `PatchSignals`（onlyIfMissing）结构体参数化，仅输出非默认字段，多行片段按行加键前缀。测试：新增 `tests/test_datastar.mojo`（10 用例，run_tests.sh 节 64）。
- **HTTP/3 (QUIC) 服务端**（P2-2，新增 `src/nova/http/http3.mojo`，导出 `nova.http.http3.H3Server`）：`Nova.run(..., http3=True)` 在同一 host 上额外起 UDP/QUIC 监听（默认与 TCP 同端口，或 `http3_port` 指定），QUIC 强制 TLS 故要求 `ssl_certfile` + `ssl_keyfile`。H3 反应器跑在后台 pthread 上，循环镜像 flare `serve_http3`（tick → 分发已完成 H3 流 → drain egress → 单调时钟推进计时器），但停止标志为自有堆上 `Atomic[DType.uint8]` cell 而非 flare 私有字段；应用 handler 经 `ArcPointer[NovaAppHandler]` 与 TCP 监听共享（`SharedNovaHandler` 包装器，handler 本身 move-only 不可复制），两条传输共用同一路由/中间件/异常处理。线程入口永不跨 pthread 边界 raise，停止后 join 并释放堆 cell。测试：新增 `tests/h3_server.mojo` + `tests/test_h3.mojo`（flare 原生 H3 客户端 + REQUIRED CA 校验，GET/POST/404 + 共享 TCP handler 5 断言，run_tests.sh 节 65）。
- **Redis 任务队列 + 死信队列**（P2-3，新增 `src/nova/tasks/redis_client.mojo` + `broker.mojo`，导出 `nova.tasks.RedisClient` / `TaskBroker` / `TaskMessage` / `QueueWorker`）：**纯 Mojo RESP 客户端**零 Python 热路径——libc socket FFI（`socket/connect/send/recv/close/inet_pton/htons`，仿 SQLiteFFI 风格），RESP 编解码覆盖 simple/error/integer/bulk/array/nil 全类型，命令 SET/GET/LPUSH/BRPOP/LREM/DEL/EXISTS/LLEN/LRANGE/PING；`TaskBroker` 以 JSON 信封（id/payload/attempts/max_attempts/created_at/last_error）经 `LPUSH`/`BRPOP` 实现**跨进程/多 worker 分布式队列**（BRPOP 保证并发消费者各取不同消息），`retry_or_dlq()` 失败 attempts+1 重新入队、达 `max_attempts` 自动转入 `<queue>:dlq` 死信队列，附 `pending`/`dlq_size`/`peek_dlq`/`flush` 运维 API；`QueueWorker` 消费循环（`process_once` / `run_forever`，handler `def(TaskMessage) raises thin -> Bool`，成功即确认、失败重试/进 DLQ，`run_forever` 支持堆上 atomic stop 标志优雅停止）。客户端采用**显式 `close()` 生命周期**：Mojo move 语义下自动析构关闭 fd 会双重 close（探针实测 move ctor 内字段赋值被编译器优化掉），文档与 docstring 均已注明。测试：新增 `tests/test_redis_broker.mojo`（24 断言：PING/SETGET/入队/消费/FIFO/成功确认/失败重试/attempts 递增/DLQ 转储/id 保留/空队超时/flush，run_tests.sh 节 66，独立端口 6399 + 一次性 redis-server，结束后 shutdown nosave）。
- **Redis 分布式响应缓存**（P2-4，新增 `src/nova/cache/redis_cache.mojo`，导出 `nova.cache.RedisResponseCache` + `CacheMiddleware.redis()` / `CacheConfig.redis()` 预设）：把纯 Mojo `RedisClient` 接入缓存层实现 PLAN 中"可插拔缓存后端（内存/Redis）"的 Redis 后端——条目 JSON 序列化（shape 与内存后端一致：etag/body/content_type/status/ttl/cached_at），键统一 `nova:cache:` 命名空间前缀；每个 worker 进程持一条连接（fd 停靠 `sys._nova_redis_cache_fd` 跨请求复用，`RedisClient` 新增 `from_fd`/`fd` 访问器、`SET` 可选 EX TTL、`KEYS` 命令），Redis 自身提供共享状态 → **跨 worker/跨进程/跨主机集群级缓存**（一个 worker 写入、所有 worker 命中）；过期由服务端 `SET EX` 兜底；运维 API `invalidate_key` / `invalidate_prefix`（KEYS 通配）/ `clear` / `size` / `keys`。`_cache_fn` 按 `config.backend` 分派双后端。测试：新增 `tests/test_redis_cache.mojo`（8 组：roundtrip/miss/TTL 服务端过期/单键+前缀失效/clear+keys+size/命名空间隔离/fd 复用 + 中间件全 HTTP 流 MISS→HIT→304→第二实例共享命中，run_tests.sh 节 67）。
- **DevTools JSON API 挂载**（P3-1，扩展 `src/nova/devtools/types.mojo`，对应 PLAN #30 Admin 面板/DevTools 的 JSON API 部分）：DevTools 数据收集层（路由列表/请求日志/ORM 日志/中间件时间线）此前无 HTTP 出口，现补齐——`DevTools.register_routes(app)` 挂载 `GET /__nova__/status`（routes/request_logs/orm_logs/timelines 计数 + orm_profiling_active）/ `/__nova__/routes` / `/__nova__/requests` / `/__nova__/orm` / `/__nova__/middleware`（按名聚合 avg_ms/min_ms/max_ms/count）五个 JSON 端点；`DevTools.install()` 返回请求日志中间件（`app.add_middleware(dev.install())`），每次请求记录 method/path/status/duration_ms/timestamp/middleware_chain 并写一条 devtools 时间线，按 `set_max_logs` 裁剪。共享状态经 `sys._nova_devtools` 槽位挂载（install / register_routes 幂等 `_mount_state`，Python 对象同一引用，中间件 append 与端点读取两端可见；未挂载访问端点时明确 raise 提示）。`get_middleware_stats_json` 聚合逻辑提取为模块级 `_compute_mw_stats` 供端点 handler 复用。测试：新增 `tests/test_devtools.mojo`（5 组：端点挂载与 404/请求日志中间件/timeline 聚合 + ORM 日志/max_logs 裁剪/未挂载 404，run_tests.sh 节 68）。

### Fixed

- **缓存中间件 miss 误判为命中**（`src/nova/cache/types.mojo`）：`_cache_fn` 以 `len(str(cached)) > 0` 判断缓存命中，而 Python `str(None) == "None"` 长度恒 > 0——首次请求（miss）必然走进"命中"分支访问 `None["etag"]` 崩溃。改用 Python `is None` 判定（`"lambda v: v is None"`，与测试既有模式一致），内存与 Redis 后端同时受益。
- **`If-None-Match` 请求头未透传**（`src/nova/core/request.mojo`）：`NovaRequest.__init__` 只透传白名单头部，`If-None-Match` 不在其中——`CacheMiddleware` 的 304 条件请求（配合 ETag 做缓存再验证）从未生效：`req.headers.get("If-None-Match")` 恒为空。现加入透传白名单，304 路径在真实请求下可用。

## [0.7.0] - 2026-08-27 — 生产缺口闭环：并发/总线/调度 + 生态桥

### Added

- **阻塞 handler 线程池隔离**（P0-1，新增 `src/nova/concurrent.mojo`，导出 `nova.concurrent.run_blocking`）：Nova 反应器每 worker 单线程，handler 内任何阻塞 syscall（DB 查询、磁盘 I/O、同步上游请求）会冻结该 worker 全部连接。`run_blocking[T](lambda)` 基于 Flare `block_in_pool` 把阻塞调用移到新 pthread，与池内其他调用并行执行；进程级并发上限（`MAX_BLOCKING_POOL`）与 Flare 池共享，防止 fan-out 线程爆炸；配套 `Cancel` / `CancelCell`（`Cancel.never()` 预取消语义）。测试：新增 `tests/test_concurrent.mojo`（6 用例，run_tests.sh 节 58）。
- **跨 worker 广播事件总线**（P0-2，新增 `src/nova/events/bus.mojo`，导出 `nova.events.CrossProcessBus`）：多 worker 模式（`nova run --workers N`）下每个 worker 是独立进程，`EventBus` 事件只在本进程内派发。`CrossProcessBus` 以 loopback UDP 组播通道补齐跨进程扇出——所有 worker 同端口加入同组播组，`publish()` 广播到全部 worker（组播无需单接收者仲裁）；后台收包线程以与 `EventBus` 相同的 glob 语义（`"user.*"`）派发到本地 handler 表；有损设计（at-most-once），适用于 WS 房间成员、SSE tick、缓存失效等信号。测试：新增 `tests/test_event_bus_cross_process.mojo`（6 用例，run_tests.sh 节 59）。
- **Cron / 定时间隔调度器**（P0-3，新增 `src/nova/tasks/scheduler.mojo`，导出 `nova.tasks.TaskScheduler`）：`add_every(fn, interval_ms)` 固定间隔 + `add_cron(fn, "*/15 * * * *")` 五段 cron（每字段支持 `*`、`*/n`、`a,b`、`a-b`、`a-b/n`）；`start()` 起 Python daemon 线程按 tick 检查到期任务，提交到内部 `ThreadPoolExecutor`；handler 抛异常只丢该 tick 不杀循环，cron 前瞻上限 5 年。测试：新增 `tests/test_task_scheduler.mojo`（5 用例，run_tests.sh 节 60）。
- **SSE Last-Event-ID 断点续传**（P1-1，`src/nova/http/sse.mojo` + `src/nova/core/request.mojo`）：`sse_event_with_id(id, payload)` 产出带 `id:` 行的 SSE 帧；`sse_resume_id(req)` 优先读 `Last-Event-ID` 头、回落 `lastEventId` 查询参数；`SseReplayBuffer`（默认容量 256 的有界 FIFO）`replay_after(last_id, ch)` 按事件 id 重放断点之后帧、未知 id 全量补发、空 id 不重放。`NovaRequest` 透传白名单新增 `Last-Event-ID` 头。测试：新增 `tests/test_sse_replay.mojo`（9 用例，run_tests.sh 节 61）。
- **WSGI/ASGI 网关**（P1-2，新增 `src/nova/gateway.mojo`，导出 `nova.gateway.WSGIApp` / `ASGIApp`）：把现成 Python WSGI/ASGI 应用挂进 Nova 路由——`WSGIApp(app)` 按 PEP 3333 构建 environ（`wsgi.input`=BytesIO、`HTTP_*` 映射、`CONTENT_TYPE`/`CONTENT_LENGTH` 特判），收集 start_response status/headers 并拼接 body；`ASGIApp(app)` 按 ASGI 3.0 构建 scope、`receive()` 返回单 `http.request`、`asyncio.run()` 驱动协程后重组 `http.response.start` + `http.response.body`；统一桥回 `flare.Response`。测试：新增 `tests/test_gateway_wsgi_asgi.mojo`（10 用例，run_tests.sh 节 62）。
- **纯 Mojo SQLite FFI 驱动**（P1-3，新增 `src/nova/orm/sqlite_ffi.mojo`，导出 `nova.orm.SQLiteFFIDriver`）：零 Python 依赖直连 libsqlite3——`sqlite3_open/prepare/step/column_*` FFI，WAL + foreign_keys PRAGMA；`executemany` 走 ctypes 一次性序列化 + 纯 Mojo 绑定循环（每值类型独立压缩数组游标，修复行主序索引错位导致的 `bindText`/`strlen` 段错误），10k 行批插 FFI 14.9ms vs Python sqlite3 4.9ms（此前 Python 逐参数 interop 1203ms，提速约 80 倍）；类型覆盖 int64/float/text(UTF-8)/blob/null，事务与错误路径齐全。注意：JIT 无法解析 libsqlite3 符号，需 `mojo build -Xlinker -lsqlite3`。测试：新增 `tests/test_sqlite_ffi.mojo`（23 用例，run_tests.sh 节 63）。

### Changed

- **发布 0.7.0**：`VERSION` 与 `pixi.toml` / `src/recipe.yaml` 同步 bump 至 0.7.0；`tests/run_tests.sh` 新增节 58-63（阻塞池 / 跨进程总线 / 调度器 / SSE 续传 / 网关 / SQLite FFI），63 节全量。

## [0.6.0] - 2026-08-26 — Agent 栈 P0/P1/P2 全线闭环

### Fixed

- **中文请求体被替换为 `?`**（`nova.core.request.NovaRequest.body_text`）：此前把非 ASCII 字节逐字节替换为 `?`（"ASCII-safe"），任何含中文/emoji 的 JSON 请求体必然损坏。现在 NUL 才替换为 `?`，其余字节（含多字节 UTF-8 序列）整段复制（`String(unsafe_from_utf8=Span[UInt8, _](bytes))`），JSON 请求体 UTF-8 字节精确。
- **错误响应 JSON 双重编码**（`nova.core.exception._format_error_json`）：detail 转义改用字节区间复制，多字节 UTF-8 不再逐字节 `chr()` 重编码（em dash 之前输出 `C3 A2 C3 80 C3 94`，现为干净的 `E2 80 94`）。
- **`jwt._slice` / `jwt._b64url_to_string` / `core._slice_from` / `core._slice_at` 双重编码**：改为 `String(unsafe_from_utf8=...)` 整段字节复制；`agent.http._bytes_to_str` / `testing.client._bytes_to_string` / `openapi.gen._js` 同样修复。
- **json 包 UTF-8 字节精确**（依赖升级为 json ≥ 0.1.1）：`_escape_string` / `_format_json`（递归缩进）/ `_escape_unicode_chars`（UTF-16 代理对）/ `_escape_forward_slashes` / `config` / `errors` 全部按字节区间复制，配套 12 组回归测试。
- **MCP mock 服务器 keep-alive 卡死**（`tests/mcp_mock_server.py`）：JSON-RPC 通知（无 `id`）的 202 响应此前不发送 `Content-Length`，HTTP/1.1 keep-alive 下消息无法定界，池化（`McpClient(use_pool=True)`）复用连接时 flare 客户端读 body 挂起（`test_call_tool_with_pool` 卡死）。现在补 `Content-Length: 0`，池化与单请求路径均正常。
- **`wall_clock_ms` / `wall_clock_ns` 秒级量化**（`src/nova/core/clock.mojo`）：此前实现为 `wall_clock_s() * 1000`，只读 `timespec.tv_sec`，毫秒/纳秒精度实际不存在。80ms SSE 心跳间隔测试因此只在 120ms sleep 恰好跨秒边界时通过（约 88% 概率假失败），日志时间戳也被量化到整秒。现在同时读取 `tv_nsec` 计算真实毫秒/纳秒，`test_sse_auth_heartbeat` 16/16 连续多次稳定通过。
- **Master SIGTERM 优雅关闭泄漏 worker**（`src/nova/worker.mojo`）：`master_monitor` 只在 `except KeyboardInterrupt` 走 `_shutdown_workers`（文档承诺 "SIGTERM → wait 10s → SIGKILL"），但 Python 默认 SIGTERM 处理是立即退出，`kill <master>` 后 4 个 `--worker` 子进程全部泄漏并继续占着 :8080（SO_REUSEPORT），导致后续测试 run 误判 "stale Nova process"。现在 master 启动监控前把 `SIGTERM` 重定向到 `signal.default_int_handler`（等价 Ctrl+C），实测 `kill master` → `[Master] Sent SIGTERM to all workers... All workers terminated`、端口释放。`tests/run_tests_local.sh` benchmark 节同步补 `pkill -P $SERVER_PID` + `pkill -f "nova --worker"` 兜底清扫。
- **MCP SSE 长连接握手必然 400**（`src/nova/core/request.mojo`）：`NovaRequest.__init__` 只透传白名单 header，`MCP-Session-Id` 不在其中——真实 HTTP 客户端按协议规范带该头调用 `GET /mcp` 也会被 `mcp_handler_get` 判为缺失而返回 400（此前只有 TestClient 未覆盖此路径）。现在把 `MCP-Session-Id` 加入透传白名单，SSE 长连接握手在真实服务器路径可用。

- **MCP client `list_tools` 忽略 `inputSchema`**（`src/nova/mcp/client.mojo`）：此前只解析 `name` / `description`，agent 向 LLM 广告的所有 MCP 工具参数 schema 恒为 `{"type":"object","properties":{}}`，LLM 无从得知参数形状。现在做 best-effort 扁平解析进 `ToolInputSchema`（`properties` 标量属性 + `required` 数组；嵌套/`$ref` 等非扁平文档退化为空 schema，宁缺毋错）。
- **MCP 客户端未解析 `outputSchema`**（`src/nova/mcp/client.mojo` / `src/nova/mcp/types.mojo`）：新增 `JsonSchema`（raw JSON 文档载体，`is_empty()` / `to_value()`），`McpTool` 增加 `output_schema` 字段并在 `tools/list` 渲染 `outputSchema`（非空时）；`list_tools` 把服务端声明的 `outputSchema` 原文保留，供调用方校验工具结果。

### Added

- **工具调用结果 schema 校验**（P0 #1 剩余缺口，`src/nova/agent/agent.mojo` + `src/nova/mcp/types.mojo`）：`_invoke_tool`（串行）与 `_invoke_parallel`（并行第 4 步）在把结果回喂 LLM 前，用匹配工具的 `output_schema` 做 JSON Schema 校验（`json.schema.validate`）。无 schema 的工具（`greet` 等纯文本）行为不变；有 schema 时结果须可解析为 JSON 且满足 schema，否则回喂结构化 mismatch 载荷（`error` / `reason` / `expected_schema` / `tool_output`）而非原始文本，驱动 LLM 自纠。测试：`tests/mcp_mock_server.py` 为 `add` 声明 `outputSchema: {"type":"integer"}` 并支持 `bad` 参数返回非 JSON；`tests/openai_mock_server.py` 新增 `tool_bad` 模式；`test_mcp_client.mojo` 扩展 `test_list_tools`（input/output schema 解析断言）；`test_agent.mojo` 新增 `test_tool_output_schema_validation`（合法 "3" 原样透传 + 非法 "not-a-number" 产出 mismatch 载荷且 run 仍到达最终答案）。
- **MCP server→client SSE 长连接测试**（新增 `tests/test_mcp_sse.mojo`，10 用例，`run_tests.sh` 节 22b）：覆盖 `GET /mcp` 握手（缺 `MCP-Session-Id` → 400 + JSON-RPC 错误、带 → 200 + `text/event-stream` + `no-cache`）、订阅者注册与 hello 帧、`McpEventSource` FIFO 帧序 / 空闲心跳 / closed+drained EOS / 取消标记 closed、`mcp_notify` 全量广播与闭订阅者懒剪除、端到端 subscribe→notify→idle→close 流程。P0 #4 补齐（此前 `mcp_handler_get` / `mcp_notify` 零测试覆盖）。
- **Agent 自动埋点**（P1 #5，`src/nova/agent/agent.mojo` + `src/nova/observability/`）：ReAct 循环接入 trace/metrics —— 每 turn 生成 `agent.turn` span（ok/error 分支闭合）、LLM 调用生成 `agent.llm` span（含 backup 失败独立 span）、工具调用生成 `agent.tool` span；注册 `nova_agent_turns_total` / `nova_agent_llm_calls_total` / `nova_agent_tool_calls_total` / `nova_agent_fallbacks_total` / `nova_agent_tokens_total` 计数器与 `nova_agent_llm_duration_seconds` / `nova_agent_tool_duration_seconds` 直方图。`trace._current_context` 改 `getattr(t, 'current', None)` 容忍未跑过 TraceMiddleware 的线程。测试：`tests/test_agent.mojo::test_agent_observability`（20/20）。
- **A2A pushNotifications / streaming**（P1 #6，新增 `src/nova/a2a/http.mojo` + `src/nova/a2a/client.mojo` / `src/nova/a2a/types.mojo`）：服务端 `A2AAgent.mount(app, path)` 接线 agent card / task create（同步 complete）/ task get / message / stream 端点，`GET tasks/{id}/stream` 以 SSE 推送 created → status 序列 → artifact → completed 事件（`data:` 帧 + `Content-Type: text/event-stream`）；客户端 `A2AClient.stream_task(task_id)` 过滤 `data:` 行、跳过 `[DONE]`/空帧返回事件列表。测试：新增 `tests/test_a2a_http.mojo`（mount 端到端五端点）+ `tests/test_a2a_client.mojo::test_a2a_stream_task`，配套 `tests/a2a_mock_server.py` stream 分支。
- **Agent-as-MCP-tool / Agent-as-A2A-tool**（P1 #7，新增 `src/nova/agent/tool.mojo` + `src/nova/mcp/types.mojo` / `src/nova/a2a/types.mojo`）：`register_agent_tool(server, agent, name, desc)` 一行把 Mojo Agent 包装为 MCP 工具（`tools/call` 在进程内从配置快照重建 Agent 执行 `run(message)`，返回最终答复文本）；`register_as_a2a_skill(a2a, agent, skill_id, name, desc)` 包装为 A2A skill（`execute_skill` 同样拦截执行）。快照-重建模式与 `nova.agent.http` 一致：配置存模块级 store（`mcp_set_agent_tool` / A2A store `agent_skills`），分派器在 Mojo 侧拦截 agent-backed 调用（Python callable 无法重入 Mojo）。测试：新增 `tests/test_agent_as_tool.mojo`（4 用例）。
- **MCP OAuth PKCE + 限流**（P1 #8，新增 `src/nova/mcp/oauth.mojo` + `src/nova/mcp/server.mojo` / `src/nova/mcp/client.mojo`）：`mount_oauth(app)` 挂载 RFC 7591 动态客户端注册 `/oauth/register`（201 + client_id）+ PKCE authorize（S256 校验 + one-time code）+ token 交换（Bearer）；`mcp_set_oauth_required(True)` 开启 `mcp_handler` Bearer 门禁（缺失/非法 → 401，`nova.mcp.oauth` 不随包 `__init__` 导出以避免 `nova.app` 循环初始化，直接子模块导入）；`mcp_set_rate_limit(rpm)` 令牌桶限流（耗尽 → 429），`mcp_rate_limit_reset()` 复位；`McpClient.with_bearer(token)` 为所有 RPC 附加 `Authorization: Bearer` 头。测试：`tests/test_agent_as_tool.mojo::test_mcp_oauth_pkce` / `test_mcp_rate_limit`。
- **内置 Agent 工具集**（P2 #9，新增 `src/nova/agent/toolkit.mojo`）：`Tool` trait（编译期静态分发，六个工具 struct 实现）+ 首批高价值内置工具 —— `read_file` / `write_file`（工作区根内、realpath 防逃逸）/ `glob` / `grep` / `bash`（仅 full 权限，32 KiB 截断）/ `web_fetch`（仅 http(s)，3s 超时，64 KiB 截断），各带 JSON-Schema `parameters`。`Agent.add_builtin_tools(workspace_root, permission)` 一行启用；工具执行走 Python stdlib（fs/glob/re/urllib/subprocess），注册与分派保持编译期静态。测试：新增 `tests/test_agent_toolkit.mojo`。
- **三层权限模型**（P2 #10，`src/nova/agent/toolkit.mojo` + `agent.mojo`）：`ToolPermission`（`read_only` < `workspace_write` < `full`）—— `Agent.set_tool_permission(ceiling)` 控制上限，超上限工具从 `tools/list` 隐藏且调用时返回 `[policy]` 错误喂回 LLM 自纠；`Agent.deny_tool` / `allow_tool` 黑名单（审计日志记录拒绝）；`Agent.add_tool_pre_hook`（非空返回即拒绝，策略错误回喂）与 `Agent.add_tool_post_hook`（可改写结果）。文件类工具全部 confined 到 workspace root（`realpath` 前缀检查，绝对路径 / `../` 逃逸拒绝）。
- **会话持久化与 token 压缩**（P2 #11，新增 `src/nova/agent/session.mojo` + `store.mojo` 扩展）：`AgentSession`（OpenAI 风格消息列表 + token 预算）—— `add_user/assistant/system`、`messages_json()` / `from_json()`、`estimate_tokens()`（复用 `nova.llm.extra`）、`over_budget()`、`compact()`（超预算时保留 system + 最近 `keep_recent` 条，中间消息折叠为单行 `[compacted N messages]` system 摘要，FireClaw `/compact` 同思路本地实现、零额外 LLM 往返）；store 新增 `agent_sessions` 表 + `persist_save/load/list/delete_session`（UPSERT）。测试：新增 `tests/test_agent_session.mojo`。
- **Python Agent SDK**（P2 #12，`src/nova_sdk/`）：零依赖（stdlib urllib）HTTP 客户端 `NovaAgent` —— `run()` / `run_raw()` / `run_stream()`（SSE 帧过滤）/ `approve()` / `reject()` / `approval_status()` / `list_tasks()` / `get_task()` / `stream_events()`；非 2xx 抛 `NovaAgentError(status, body)`，逐请求 timeout，可选 Bearer。README 含端点对照表。
- **Mojo 1.0.0 稳定版定位**（P2 #13，README）：对外定位明确为"Mojo 1.0.0 稳定 API 上最完整的 agent + web 一体化框架"——编译器 Apache 2.0 开源、Python interop ~12x、interior origins 防悬垂对长驻 agent 友好；对比 bellows b2 仍在迁移窗口内，Nova 独享 1.0.0 final 生态身位。

### Changed

- **发布 0.6.0**：`VERSION` 与 `pixi.toml` / `src/recipe.yaml` 同步 bump 至 0.6.0；recipe 依赖 `json` 收紧为 `>= 0.1.1,<0.2`（UTF-8 字节精确）。CLI Runner 的 shell 命令改走 libc `system(3)`（FFI，去 Python hop）。

## [0.5.5] - 2026-08-24 — 流式 SSE 帧格式精简

### Fixed

- **`chat_to_sse_stream` 帧格式精简**（新增 `nova.llm.provider.ContentDeltaSseSource` 包装 `nova.llm.streaming.OpenAISseSource`）：此前流式响应逐帧透传上游 OpenAI chunk，每帧 `data:` 携带 `id` / `created` / `model` / `system_fingerprint` / `service_tier` / `obfuscation` 等冗余字段，首帧还是 `created:0` / `id:""` 的空帧，客户端必须解析完整 JSON。现在改为逐帧提取 `delta.content`（含 reasoning 回退链路），重组为 `data: {"content":"<json_escape(delta)>"}` 帧，role 帧 / usage 帧 / `[DONE]` / 空 content 帧一律丢弃，typewriter 效果不变。
- 帧负载以 `_json_escape` 转义，SSE 帧边界（引号/换行/控制符）不受 delta 内容污染。

### Changed

- **0.5.5 发布**：`VERSION` 与 `pixi.toml` / `src/recipe.yaml` 同步 bump 至 0.5.5。注意帧格式为行为变更（此前是上游 OpenAI chunk 原样透传），直接消费 `nova.llm.provider.chat_to_sse_stream` 输出的客户端需按新帧格式适配；非流式 `chat_to_sse` 与 `/api/chat` 不受影响。

## [0.5.4] - 2026-08-24 — 真流式 SSE 与 UTF-8 修复

### Added

- **真流式 SSE（typewriter 效果）**（`nova.llm.provider.OpenAIProvider.chat_to_sse_stream` / `nova.llm.extra.OpenAICompatProvider.chat_to_sse_stream` / 新增 `nova.llm.streaming.OpenAISseSource`）：此前的 `chat_to_sse` 会先把整个上游流缓冲完再一次性转发（handler 同步阻塞超过写超时曾导致 2 帧断流）；现在把增量上游下载交给 reactor，每个 writable edge 通过 `next()` 逐帧拉取（`HttpClient.post_streaming`，TLS HTTP/1.1，`SO_RCVTIMEO` 60s 读超时），内容 delta 随模型产出即时到达客户端。
  - 帧边界（空行 `\n\n`）边读边检测：一个帧可跨多个上游 chunk、一个 chunk 可含多帧；EOF 时无最终空行的尾部字节原样 flush。
  - 待处理字节超过 64KiB 时压缩已消费前缀，避免长流内存膨胀。
  - 依赖 flare ≥ 0.1.5（`post_streaming`）。

### Fixed

- **`_json_escape` UTF-8 双重编码**（`nova.llm.provider`）：逐字节 `chr(b)` 会把 UTF-8 字节 0xE7 当作码点 U+00E7 再重编码为 C3 A7。改为字节区间整段复制，仅在转义集（引号/反斜杠/控制符）处切分，run 边界恒落在 ASCII 字节上，多字节 UTF-8 字符原样保留。

### Changed

- **发布 0.5.4**：`VERSION` 与 `pixi.toml` / `src/recipe.yaml` 同步 bump 至 0.5.4；recipe 依赖收紧为 `flare >= 0.1.5,<0.2`。

## [0.5.1] - 2026-08-21 — 推理模型流式修复与超时修正

### Fixed

- **SSE 流式传输被写超时截断**（`nova.app._serve`）：Flare `ServerConfig.write_timeout_ms` 默认 5000ms，handler 同步阻塞（如 LLM 全量缓冲上游 SSE 流后才返回）超过 5s 即触发写超时，连接在响应写出前几帧后被清理——实测表现为 2 帧断流 + curl exit 18。与既有 `idle_timeout_ms` 同步提升到 120s。

### Added

- **推理模型 reasoning 字段透传**（`nova.llm.types`）：Qwen3 / DeepSeek-R1 等推理模型流式响应 `delta.content` 大部分帧为 `null`，思维链走 `reasoning_content` / `reasoning` 字段；`ChatResponse.from_openai_json` 与 `StreamChunk.from_openai_sse` 此前丢弃这些帧，导致 188 帧中仅剩 2 个 content 事件。现在 `content` 为空时依次回退 `reasoning_content` → `reasoning`，保留完整思维链。

## [0.5.0] - 2026-08-19 — 可观测性、异步 ORM 与发布流程就绪

### Added

- **Zero-SDK OTLP/HTTP 导出**（`nova.observability.otlp`）：把内存 span store 序列化为 OTLP/HTTP+JSON `ExportTraceServiceRequest` 并 POST 到标准 OTLP collector（OpenTelemetry Collector / Grafana Tempo / Jaeger v2），补齐 PLAN 第三优先「生产运维收尾」的 OpenTelemetry 导出缺口（此前 W3C TraceContext 仅本地追踪）。
  - `OtlpExporter`：`build_payload()`（纯序列化，可测试）/ `export()`（同步，2xx 后清空 store，失败保留可重试）/ `export_async()`（后台守护线程，不阻塞请求线程）。
  - `otlp_export_now()`：环境变量默认配置（`NOVA_OTLP_ENDPOINT` / `NOVA_OTLP_SERVICE_NAME` / `NOVA_OTLP_TIMEOUT_S`）。
  - 编码要点：`traceId`/`spanId`/`parentSpanId` 为 base64 字节；time 字段为字符串纳秒；`kind=2`（SERVER）；`status.code` 1=OK / 2=ERROR；未闭合 span 导出时以当前时间闭合。
  - 依赖仅 Python 标准库（base64 / json / urllib），维持零 SDK 哲学。
- CI：`pixi.toml` `test-otlp` + `tests/run_tests.sh` section 56（`tests/test_otlp.mojo` 8 项：payload 结构 / error status / 空 store / parent 省略 / mock collector 200 导出并清空 / 连接失败保留 / async 后台导出 / 空 store 不发送）。
- **AsyncEngine（异步 ORM，PLAN #9）**（`nova.orm.async_engine`）：基于 Python asyncpg 的异步 PostgreSQL 引擎，在专用后台 asyncio 事件循环线程上运行连接池，解除高并发下同步 ORM 阻塞事件循环的问题。
  - `connect(url, min_size=2, max_size=10)` 静态构造 + `close()`；API：`async_exec` / `async_fetch_all` / `async_fetch_one` / `async_fetch_val` / `async_transaction` / `async_create_table` / `async_create_all` / `async_drop_table` / `async_save` / `async_find_all` / `async_find_by_id` / `async_delete_by_id` / `async_count`。
  - 关键机制：`?` 占位符自动转 PostgreSQL `$N` 编号（Python `re.sub`）；`comptime_pg_column_defs` 反射生成 PG 方言 DDL（id 列 `INTEGER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY`）；INSERT 用 `RETURNING id` 同语句取回自增 id；多语句事务 `async with pool.acquire()` + `conn.transaction()` 失败整体回滚。
  - 依赖：`pip install asyncpg`（非 pixi 依赖）；测试无 asyncpg 或无可达 PostgreSQL 时自动 SKIP 退出 0，CI 无 PG service 保持绿色。
- CI：`pixi.toml` `test-async-orm` + `tests/run_tests.sh` section 57（`tests/test_async_orm.mojo` 5 项：create+save / multi-save+delete / create_all / raw SQL / transaction rollback）。

### Docs

- **公开性能基准报告**（`docs/benchmarks.md`）：用 117,614 QPS 实测数据产出可对外发布的基准文档，补齐 PLAN 第三优先「生产运维收尾」的公开基准缺口。含执行摘要、测试环境与方法、单 Worker 31,182 / 4 Worker 117,614 结果表、3.77x 扩展性分析、`scripts/benchmark.sh` 5 阶段分层基准、CI 双层性能门禁（smoke min 8k + wrk 扩展性 min 60k）、复现步骤、参考对比（FastAPI）、解读与限制（热路径语义、硬件依赖、未覆盖场景、未参与 TechEmpower）。注册到 `mkdocs.yml` 导航，README 性能段添加链接。
- **贡献者治理资产**：新增 `CONTRIBUTING.md`（开发环境 / 构建 / 测试 / 零警告编码规范 / Conventional Commits 提交规范 / 分支与 PR / 发布流程）、`SECURITY.md`（支持版本表、GitHub 私有漏洞报告 + 邮件渠道、24h 确认 / 7d 修复计划 / 协调披露）、`CODE_OF_CONDUCT.md`（贡献者公约 2.1）、`.github/PULL_REQUEST_TEMPLATE.md` 与 `.github/ISSUE_TEMPLATE/`（bug / feature 模板），README 新增「贡献与治理」段落挂接。补齐 PLAN 第三优先「包发布与贡献者治理」中不依赖发布策略决策的治理资产部分。
- **发布策略与流程**（`docs/release.md`）：SemVer 版本决策规则与发布时机、发布就绪检查清单、端到端发布流程（CHANGELOG 整理 → VERSION bump → 门禁 → `make build` → `pixi run publish` 上传 Prefix `mojo-force` channel → 安装验证）、回滚策略、0.5.0 Release Notes 归档。渠道形态：Prefix conda channel（主）+ GitHub Releases 源码分发（规划中，当前无 git 远程）。

### Changed

- **0.5.0 发布**：`VERSION` 与 `pixi.toml` 同步 bump 至 0.5.0（MINOR：OTLP / AsyncEngine / 基准 / 治理四大 feature 累积）；`[Unreleased]` 整理为本版本段；README 徽章与版本段同步；发布流程文档化。本版本无已知破坏性变更。

## [0.4.1] - 2026-08-18 — 性能里程碑与版本单一来源

多 Worker 模式达成 100k+ QPS 目标（实测），并兑现「版本号单一来源」承诺。

### Performance

- 实测达成 **117,614 QPS（4 Worker, wrk keep-alive, 8 线程/400 连接/10s）**，扩展比 3.77x（近线性），达成 0.3.0 设立的多 Worker 100k+ QPS 目标。
- 单 Worker 实测 31,182 QPS（O3 编译，wrk 同口径）。

### Fixed

- `src/main.mojo`：启动 banner 硬编码 `v0.3.0`，改为运行时从 `VERSION` 文件读取（带 fallback），兑现「版本号单一来源为根目录 VERSION 文件」承诺。
- README：性能数据更新为实测值（单 Worker 31k / 4 Worker 118k）；对比表补充多核 QPS 行。

### Changed

- CI benchmark 门禁升级：`tests/bench.py` raw-connect smoke 门禁（min 8k）+ `wrk` keep-alive 扩展性门禁（min 60k，按 runner 核数缩放 worker 数），真实守护 100k+ 目标。
- `start_workers.sh`：裸起 N 个无监督 worker 改为 master 监督模式（`--workers N`，含崩溃重启）。

## [0.4.0] - 2026-08-18 — 治理化基线

这是 Nova 的治理化基线版本：在此版本上正式启用语义化版本与向后兼容承诺，补齐 CI 门禁与生产部署资产，并修复测试基础设施漂移。

### Added

- 版本治理：`VERSION` 文件 + SemVer 2.0.0 + 向后兼容承诺（见 README「版本与兼容性承诺」）。
- CI 门禁：`.github/workflows/ci.yml`（lint → build → 全量测试 → 性能回归基准）。
- 生产资产：`Dockerfile`（多阶段构建）、`.dockerignore`、`deploy/nova.service`（systemd unit）。
- WebSocket 房间生命周期语义测试（join / leave / drain 队列语义）。

### Fixed

- `pixi.toml`：`test-websocket` 任务指向不存在的 `tests/test_websocket.mojo`，改为实际存在的 `tests/test_wsroom.mojo`。
- `tests/run_tests.sh`：55 个 section 编号乱序（1-24 → 44-52 → 25-43 → 55 → 53 → 54 → 39），重排为按执行顺序连续编号 1-55。
- README：过时徽章与数据（Mojo `v24.4+` → `1.0+`；性能 23k → 37.5k QPS）；Roadmap 更新为 31/31 全部完成状态。

## [0.3.0] - 2026-08-XX — 多 Worker 模式

- 三种运行时模式：单进程（默认）、Worker（`--worker`）、Master（`--workers N`）。
- Master 进程监控 Worker（500ms 轮询 + 失败重启）；SIGTERM → 等待 10s → SIGKILL 优雅关闭。
- 基于 SO_REUSEPORT 的内核级连接分发，目标多 Worker 100k+ QPS。

## [0.2.0] - 2026-08-XX — AI Agent 协议栈

- MCP Server/Client（JSON-RPC 2.0，server 面 tools/resources/prompts 全量）。
- A2A Client + Agent 编排（ReAct、HITL、SSE、审计、故障转移、多智能体并行）。
- LLM Provider 家族（OpenAI/Anthropic/DeepSeek/Qwen/Gemini/Mistral/Ollama）+ 成本追踪 + Fallback。
- 可观测性：metrics / health / 结构化日志（轮转）/ W3C 分布式追踪（traceparent + tracestate）。
- TLS + HTTP/2（PLAN #14/#15 完成）。

## [0.1.0] - 2026-08-XX — 初始版本

- 核心路由（Arena-based Segment Trie）、洋葱模型中间件、CORS/Recovery/Logger。
- 序列化、ORM（SQLite/Postgres/MySQL + ConnectionPool + Migration）、DI、GraphQL、WebSocket 房间。
- 安全：JWT、bcrypt 风格哈希、CSRF、安全响应头；Validation、API Versioning、Hot Reload。
