# 发布策略与流程 (Release Policy & Process)

Nova 自 **0.4.0** 起遵循 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)。本页是发布决策与执行的标准流程（即 RELEASING 文档），与 [版本与兼容性承诺](https://github.com/mojothon/nova/blob/main/README.md) 一脉相承。1.0.0（2026-09-07）发布后进入稳定期：0.x 阶段结束，语义化承诺激活（见下）。

## 版本决策规则

- **MAJOR (X.0.0)**：存在不兼容 API 变更时递增，随发布提供迁移指南。
- **MINOR (0.X.0)**：以向后兼容方式新增功能时递增。0.x 阶段（1.0.0 之前）MINOR 可包含不兼容变更，但必须在 release notes 中逐条标注（该例外自 1.0.0 起失效）。
- **1.0 语义化承诺（2026-09-07 激活）**：不兼容变更只在 MAJOR 递增时引入；MINOR 与 PATCH 严格向后兼容（API 与行为双承诺），公共 API 冻结范围以 `nova` 包顶层导出面为准。
- **PATCH (0.0.X)**：向后兼容的缺陷修复时递增，保证不引入破坏性变更。
- 版本号单一来源为根目录 `VERSION` 文件；`pixi.toml` 的 `version` 字段、README 徽章与文档必须与之同步。

### 破坏性变更的教程复核（强制）

含破坏性变更的发布（MAJOR，或 0.x 阶段 MINOR 中标注不兼容的条目）除迁移指南外，**必须**同步复核入门教程：`docs/tutorial.md` 正文与 `docs/examples/todo-tutorial/` 配套代码（ch1–ch5 快照 + 终点态）是用户第一接触面，任何 API 漂移都会在此扩散。复核 = 更新正文与配套代码到新 API，并跑 `pixi run tutorial-smoke`（逐章编译 + 终点冒烟，见下方门禁）；该门禁已在 CI 常驻（`tutorial-smoke` job），纯增量发布不受影响。教程复核结果记入 release notes 的「流程」段（格式示例见 0.12.0 归档段）。

### 何时发布

满足任一条件即可启动发布流程：

- `[Unreleased]` 段累积了多个功能级变更（建议累积 1 个 MINOR 里程碑或 2+ 个独立 feature 后发布）。
- 存在需要公开的安全修复（PATCH，发布同时按 [SECURITY.md](https://github.com/mojothon/nova/blob/main/SECURITY.md) 公告）。
- 社区有明确需求的稳定化节点（例如公共 API 承诺、生态接入）。

发布前必须通过发布就绪检查清单（见下）。

## 发布渠道

Nova 的发布渠道形态：

1. **Prefix conda channel（主渠道）**：通过 `rattler-build` 打包并上传到 prefix.dev 上的 `mojo-force` channel（0.5.0 起实际在传；0.10.0 存在 build 3/4 两个变体，build 4 含最新源码）。这是 Mojo 生态的标准分发方式，用户通过 `pixi add --channel ... nova` 或 conda 安装。
2. **GitHub Releases（源码分发，暂不启用）**：远程仓库 `mojothon/nova` 当前为私有仓库，不对外提供源码分发；tag 与 Release 流程保留（见下方流程步骤 7），仓库公开后启用。

纯 Mojo 项目不发布到 PyPI；如未来提供 Python 绑定再评估 PyPI 渠道。

## 发布就绪检查清单

- [x] `[Unreleased]` 内容已按 Keep a Changelog 整理为版本段，无遗留草稿条目（1.0.0 归档完成；两处计划内破坏性变更收口）。
- [x] 全量测试通过：`pixi run test`（1.0.0 实测见下方 1.0.0 Release Notes 流程段；外部依赖测试优雅 SKIP 不影响发布）。
- [x] 零警告门禁：`mojo build -I src src/main.mojo -o nova -Xlinker -L<env>/lib -Xlinker -lpython3.14` 编译无警告，src + tests lint 为 0。（HTTP/3 GIL 规避自 0.11.1 起要求链接 libpython。）
- [x] 文档导航已注册到 `mkdocs.yml`：0.12.0 期 i18n.md、plans/strategy-v1.md；0.13.0 期 docs/tutorial.md（教程节）+ docs/index.md 引导。（1.0.0 无新文档，无需注册；既有文档集已同步版本位。）
- [x] README 徽章 / 版本段与 `VERSION` 一致（1.0.0；1.0 语义化承诺激活注记已加入版本段）。
- [x] `docs/release.md` 中本次版本说明草案已归档为正式 release notes（见上 1.0.0 段）。
- [x] `src/recipe.yaml` source/script 有改动时已真跑 `make build` 一次（0.13.0 教训：source 目录 path 收窄为 `- path: nova` 的提交从未真打包——rattler-build 对目录 path 是内容平铺，work/ 丢 nova/ 包目录，`mojo precompile nova` 发布时才炸；已回退 `- path: .`。目录平铺形状现由 `scripts/zero_warning_gate.sh` 静态校验兜底，但打包脚本其他改动仍须发布前本地真打包验证。1.0.0 有 flare run-dep 窗口改动，已本地 rattler 重建验证 depends 含 flare 0.2；发布打包见 1.0.0 流程段）。
- [x] external_call 签名一致性：同一 libc 符号不允许被两份不同签名的 `external_call` 绑住（否则两处落进同一编译单元时 `existing function with conflicting signature` + `failed to legalize`，单独编任一单元都看不出来）。由 `scripts/check_external_call_signatures.py` 静态兜底，随零警告门禁跑。
- [x] 含破坏性变更时：教程已复核（`docs/tutorial.md` + `docs/examples/todo-tutorial/` 随新 API 更新，依赖窗口 `>=1.0.0,<1.1`），`pixi run tutorial-smoke` 通过。（1.0.0 为 MAJOR、含两处计划内破坏性变更收口，本条已勾选，复核记录见 1.0.0 Release Notes「流程」段。）

## 发布流程

1. **整理 CHANGELOG**：将 `## [Unreleased]` 改写为 `## [X.Y.Z] - YYYY-MM-DD — <副标题>`，保留/整理 Added / Changed / Fixed / Docs 小节，并在顶部重新建立空的 `## [Unreleased]` 段。
2. **Bump 版本**：同步更新 `VERSION` 与 `pixi.toml` 的 `version` 字段。
3. **跑门禁**：全量测试 + 零警告构建（见检查清单）；含破坏性变更时加跑 `pixi run tutorial-smoke`（教程复核门禁，逐章快照 + 终点态编译与第 6 章冒烟）。
4. **打包**：`make build`（`rattler-build build -r src`，channels 含 `mojo-force` / `modular-community` / modular 官方 / conda-forge），产物在 `output/`。
5. **上传**：`make upload` 或 `pixi run publish`（`scripts/publish.sh` 逐个上传 `output/**/*.conda` 到 Prefix `mojo-force` channel）。需要环境变量 `PREFIX_API_KEY`。
6. **验证（干净环境冒烟，必做）**：**源码树编译通过 ≠ 包能跑** —— 4.1.0 就是漏了这一步，代价是紧随其后的 4.1.1 hotfix（见 CHANGELOG `[4.1.1]`）。在一个透明 pixi 项目里装**刚上传的包**，跑真实用法：

   ```bash
   pixi init
   pixi project channel add https://conda.modular.com/max/
   pixi project channel add https://prefix.dev/mojo-force
   pixi add "mojo>=1.0.0,<1.1" nova
   ```

   - `pixi add` **没有** `--channel` 选项，频道须先 `pixi project channel add`。
   - ⚠️ **钉住 mojo 主版本**：发布的 `.mojoc` 由 1.0.0 编译，让 pixi 解析到 1.1.0 会报 incompatible。
   - ⚠️ **冒烟要覆盖本次改动的非默认路径**，不能只跑 hello-world。`external_call` 的符号在 **JIT 物化时**解析：像 libpython 这种不在链接行上的库，源码树里永远绿，包里则是 `JIT session error: Symbols not found`，而且会连累同一模块的其他代码路径。跨线程/跨进程能力与条件编译分支都属于这类"默认路径照不到"的面。
7. **打 tag + Release（流程保留，仓库私有期不对外公开）**：tag `vX.Y.Z`，release notes 引用 CHANGELOG 对应段；安全修复按 SECURITY 流程同步公告。

## 回滚策略

发布后发现严重缺陷时**不撤回已发布版本**（0.x 阶段用户按需升级；1.0 稳定期同理），而是立即发 PATCH 修复。若破坏性变更误入 MINOR，在下一版本 release notes 中明确标注并给迁移说明。

## 5.0.1 build _1 重发记录（2026-11-06）

**_0 的 repodata 与文件自相矛盾，重发 _1 让两者对齐。** 5.0.1 首发（2026-10-12）后，
`nova-5.0.1-hb0f4dca_0.conda` 的文件被原地替换为 mojo 1.2 构建，而频道 repodata 仍记着
首发时的旧 pin（`mojo <1.1` / `json <0.2` / `flare <0.4`）⇒ `pixi add nova` 解算出不兼容组合、
必然失败（README 曾以「已知问题」形式记录）。prefix.dev 同版本同 build 不可覆盖，故抬 build 号。

- **pin**：`mojo >=1.2.0,<2` / `json >=0.2.1,<0.3` / `flare >=0.4.2,<0.5`（与 pixi.toml、
  CHANGELOG Unreleased 的三连升条目一致；`max` 不变）。
- **产物**：`nova-5.0.1-hb0f4dca_1.conda`（7.97 MiB，`number: 1`），`info/index.json` 的
  depends 已解包核对与配方一致。
- **流程**：
  - 门禁：`pixi run fmt` + `pixi run gates`（fast 5/5，含新纳入的 `version.mojo` 版本同步检查）。
  - 打包：本地 `pixi run build` 真跑（source/script 未改，但 `number` 改了，仍按清单验证产物）。
  - 上传前 smoke：解包 `pkg-nova-…_1.tar.zst`，用包内 `nova.mojoc` 编译运行 ——
    `__version__ = 5.0.1`、CLI 横幅 `v5.0.1`、`Nova()` 构造成功。
  - 上传：`PUBLISH_DRY_RUN=1 bash scripts/publish.sh` 先确认只选 `_1`（跳过 12 份旧产物），
    再 `pixi run publish`。
  - 干净环境验证（清单第 6 步）：透明 pixi 项目（仅 4 个频道 + `nova` / `mojo` / `python`）
    `pixi install` **成功**，装到 `nova 5.0.1 hb0f4dca_1` + `flare 0.4.2` + `json 0.2.1` +
    `mojo 1.2.0`；包内 `mojo run` 冒烟覆盖三条面：版本串、`Nova()` 构造、
    **Python interop + json 外部依赖**（libpython 符号在 JIT 物化时解析 —— 4.1.0 正是死在这里）。
- **同批修掉的两个工具缺陷**：`nova/version.mojo` 的版本副本漂移（CLI 自报 `v5.0.0`，
  已纳入 `check_version_sync.sh`）；`publish.sh` 在同版本多 build 时会把旧 build 一起上传
  （改为每组取最高 build，并加 dry-run）。

## 5.0.2 Release Notes（2026-12-08）

**2026-12-08 发布 5.0.2**——出站 HTTP/1.1 客户端协议正确性收口，404–410 七个轮次。

**范围决策（用户确认）**：从当前 `main` 打包，版本号按用户决策取 PATCH；
CHANGELOG `[5.0.2]` 段逐条列 404–410，其余 5.0.1 之后累积的提交仍留 `[Unreleased]`。
包内实际含 5.0.1 之后全部 595 个提交（含 MCP OAuth 身份边界等 breaking 条目），
这是用户明确接受的「版本号与实际内容不符」——已在 CHANGELOG 段首与本节如实注记，
不作为后续版本的先例。

Fixed（详见 CHANGELOG `[5.0.2]`）：

- 404 池路径重定向跟随；405 gzip 透明解压；406 deflate/brotli 透明解压；
  407 1xx/204/304 无体判定；408 重复响应头保留；409 1xx 中间响应跳过 + 101 升级；
  410 两个全量红（graphql mutant 误提交还原 / agent-toolkit）+ 全量测试入门禁 +
  402 轮遗留 Mojo 旧语法与无效转移告警清零。

流程：

- **门禁**：`bash scripts/gates.sh --full` 13 道全过（1092 s）——含 version-sync、
  zero-warning、doc-snippets/doc-refs，以及本轮新入 full 档的 full-suite（全量 268 OK / 0 FAIL）。
  无破坏性变更在新的 5.0.2 段内，不触发教程复核；`[Unreleased]` 中存档的 breaking
  条目属此前已落地内容，本版不改变其兼容状态。
- **打包**：`make build` 真跑（source/script 未改但版本位改了，按清单验证产物）。
  产物 `nova-5.0.2-hb0f4dca_1.conda`（8.24 MiB），`info/index.json` 解包核对：
  version 5.0.2 / build_number 1；depends `mojo >=1.2.0,<2`、`json >=0.2.1,<0.3`、
  `flare >=0.4.2,<0.5`、`max >=26.5.0,<27,!=26.6.0.dev.*`，与配方一致；载荷含 `nova.mojoc`。
- **上传前包内冒烟**：解包 `pkg-nova-…tar.zst`，用包内 mojoc 跑版本串 `5.0.2`、
  `Nova()` 构造、gzip/deflate/brotli 解码器、Python interop（JIT 符号面）——全过。
- **上传**：先 `PUBLISH_DRY_RUN=1 bash scripts/publish.sh` 确认仅选 `_1`（跳过 14 份旧产物），
  再 `pixi run publish` 上传成功。
- **干净环境验证（清单第 6 步）**：透明 pixi 项目（max + mojo-force 两频道）
  `pixi add "mojo>=1.2.0,<2" "nova=5.0.2"` 成功，装到 nova 5.0.2 `_1` + flare 0.4.2 +
  json 0.2.1 + mojo 1.2.0 + python 3.14.10。包内 `mojo run` 冒烟覆盖：版本串、`Nova()`、
  三解码器（本次改动的 HTTP 面）、`std.python` Python interop（4.1.0 曾死在 JIT 符号面）。
  注：预先 `pixi add python` 会选 3.15，与 mojo 1.2 的 `python <3.15` 冲突——
  干净环境不要预装 python，让解算器选。

## 5.0 Release Notes（归档）

**2026-10-08 发布 5.0.0**——缓存条目搬离 Python，以及一场全站的 Python 接触面清零。

本次 MAJOR 有两条主线。**一是唯一两处破坏性变更**：`ResponseCache` 的条目载体搬出 CPython 后，`get()`（返回 Python dict）失去存在理由，读接口换成纯 Mojo 的 `lookup()`；零调用点的导出类型 `CacheEntry` 一并删除。**二是顺着这条线索做的一次全站清点** —— 把 `Python.evaluate`（编译 + 调用，编译占大头）从热路径里请出去：trace span 住处搬进进程内 mmap、GraphQL 分词不再逐字符编译 lambda、SSE / A2A / MCP 的每帧读取改走 C 层 `PyDict_Contains`、Gateway 每请求字典与若干「只为造一个常量」的 lambda（28 处）清掉，全站棘轮降至 **250** 处。期间四次较大 washer：cache 命中 99 µs → 1.0 µs、trace 每 span 87 µs → 2.0 µs（带 `TraceMiddleware` 的请求 36 ms → 0.6 ms）、GraphQL 分词 2.8–14 ms/请求 → 直查、LLM 整帧 4.065 → 0.837 µs。

Breaking Changes（两条，迁移见 `docs/migration-guide.md`「5.0.0」）：

- **`ResponseCache.get()` 删除**，读缓存改用 `lookup()`（纯 Mojo，返回 `Optional[CacheEntryData]`；`CacheEntryData` 随之成为导出类型）。`lookup()` 与 `set()` 一样是 `mut` 方法 ⇒ 需要**具名变量**，对临时值调用不合法。`RedisResponseCache.get()` 不受影响（跨进程取条目本来就要碰 Python）。
- **导出类型 `CacheEntry` 删除**（零调用点，与 `CacheEntryData` 只差一个后缀）。无代码可迁。

Fixed：

- `PyDict_Contains` 对非 dict 的段错误（它不做类型检查，CPython 3.14 实测崩溃于 `_Py_dict_lookup` → `dictkeys_get_index`，不是返回 `-1`）；五份拷贝已收敛为 `nova/py_capi.py_dict_contains` 并内置类型守卫。
- `_arena()` 把「地址被宿主的别的映射占着」当成住处就绪 ⇒ **每个 span 都写进宿主内存**（静默破坏，不崩溃）。
- `PyList_Size` 声明宽度（`c_int` → `Py_ssize_t`）。
- `app.run()` 与缓存/追踪同处一个编译单元时的 `mmap` 符号冲突编译失败。
- `PooledTransport` 连接池「不复用」确认为**错误观测**（一直在复用，错的是测量），修掉全量里唯一的失败。

Docs：

- 迁移指南新增 5.0.0 小节；`docs/version.md` 当前版本与版本表同步；README 徽章、`CONTRIBUTING.md`、`docs/support.md` 的测试基线（129 → 131 passed）同步刷新。
- 文档站点 `mkdocs build --strict` 此前**直接失败**（从未被人跑过）；本次连同 25 条静默死锚点一起收进 CI `docs-build` job。

流程：

- 全量测试 **131 passed / 0 failed / 0 skipped**（2026-10-08 实测）；零警告门禁 PASS（109 个 `external_call` 符号各绑一次）；热路径棘轮 PASS（合计 250 处）。
- 教程复核（MAJOR 强制）：`pixi run tutorial-smoke` 通过 —— todo / bookmarks ch6 / bookmarks 终点态三个 TestClient 冒烟全绿，coverage 0 orphan；`docs-snippet-smoke` 8 个标记块零警告；`mkdocs build --strict` 通过。
- 打包：`nova-5.0.0-hb0f4dca_0.conda`（7.12 MiB，`number` 归 0）；发行包 `info/index.json` 的 run-deps 已核对为 `flare >=0.3.1,<0.4`（与 recipe 窗口一致）。
- 上传 mojo-force 成功；`sort -V` 选出 5.0.0 为最高版本，8 个旧产物被正确跳过（channel 版本不可覆盖）。
- 干净环境冒烟（独立 pixi 项目，仅声明 `mojo>=1.0.0,<1.1` + `nova`）：解析到 mojo 1.0.0 / flare 0.3.1 / **nova 5.0.0**；自包含应用的 `/health` → `{"status":"ok"}`、`/version` → `{"version":"5.0.0"}`、`/` 正常；`lookup()` 的 miss/hit 两分支都通；带缓存 + trace 两个中间件的 `/cached` 首次 `X-Cache: MISS`、二次 `HIT` 且响应带 `traceparent` —— 两条平时照不到的路径因此都跑到了 —— 缓存的新读接口 `lookup()`，以及 trace 的 mmap 路径。后者正是只有包能证伪的那一类：external_call 的符号在 JIT 物化时才解析，源码树里永远绿，4.1.0 就栽在这里。
- tag `v5.0.0`（仓库私有期 GitHub Release 不对外公开，流程保留）。

兼容性：

- **MAJOR**：含上述两条破坏性变更（`ResponseCache.get()` / `CacheEntry`）。除此之外全部为性能、修复与文档；无依赖窗口变更。

已知未结案（本次发版未处理，非本版引入）：

- ~~CI 的 9 个 job 从未成功启动过（账号 Billing 根因）~~ → **2026-10-09 结案**：自托管 runner `nova-ci-1` 上线后，
  8 个 job 每次 push 都真跑（run `37894874333` 8/8 success；夜跑 `37918721211` 7 success / 1 skipped）。
  **仍未结案的一半**：hosted runner 依旧被账单挡着 ⇒ 执行点仍只有这一台机器。详见 [ci.md](ci.md)。
- ~~`.docs-venv` 未被 `.gitignore` 忽略~~ → **已修**：`.gitignore` 现已忽略它（`docs-build` job 与本地都会生成）。

## 1.0 Release Notes（归档）

**2026-09-07 发布 1.0.0**——首个稳定版本：0.x 阶段收口 + API 冻结。

本次 MAJOR 将 0.x 阶段（0.1.0–0.13.1）正式收口：1.0 前最大项（2026-09-07 拍板，见 docs/plans/）全部落地——GraphQL DataLoader 两阶段批执行与 subscription、OpenAPI 生成器补全（servers 可配 / 多 security scheme / 嵌套 struct `$ref` / 自动托管 `/docs`）、DevTools HTML 面板、gRPC 生态边界回吸（`nova.grpc`）、异步 ORM 统一 API 三后端（PG/SQLite/MySQL）、flare 0.2 事件驱动 WS hub 与纯 Mojo 房间（`nova.ws`），并完成两处计划内破坏性变更收口。自此语义化承诺激活：不兼容变更只在 MAJOR 递增时引入，公共 API 冻结范围以 `nova` 包顶层导出面为准；0.x 全部破坏性变更封存于[迁移指南](migration-guide.md)。

Breaking Changes（0.x 最后两处计划内收口，随本版一次性迁移，见迁移指南「1.0.0」小节）：

- `background_sse_stream` → `sync_sse_stream`（改名，签名与行为不变；真后台路径请用 `background_stream_response`）。
- WebSocket 房间由协作 drain 模型改为 flare 0.2 事件驱动 hub 模型（`nova.ws.WsRoom`，纯 Mojo）：旧 `join/leave/drain/broadcast(exclude_sender)` 协作 API 与全局 `broadcast_to_room` 移除；迁移示例见 docs/websockets.md「事件驱动房间」。

Dependency：

- 分发 run-dep flare 窗口 `>= 0.1.6,<0.2` → `>= 0.2.0,<0.3`（事件驱动 hub / grpc re-export 均需 flare 0.2；决策链见 recipe.yaml 注释）。随本版真打包验证（rattler-build 重建 + 干净环境安装冒烟，见「流程」）。

Docs：

- 迁移指南：版本表新增 0.13.x → 1.0.0 行（两处破坏性变更 + 纯增量清单），0.14.0 小节改 1.0.0 小节并补 WebSocket 房间条目；0.x 封存说明。
- 教程（todo/bookmarks）与文档示例依赖窗口升 `>=1.0.0,<1.1`（1.0.0 跳出旧 `<0.14` 窗口）；tutorial 正文「0.14 起」措辞同步 1.0.0。
- support.md：发布门禁基线刷新为 1.0.0（92 passed / 0 failed / 0 skipped）；「1.0 已知限制」固化（gRPC 无 .proto 编译器排 1.1 等）；性能基线注记刷新为 1.0.0（1 worker 92,690 / 4 workers 339,097 QPS，2026-09-07 采集）。
- README / docs/version.md / PLAN.md 版本位与 0.14.0 悬空引用同步 1.0.0；otlp 版本 fallback `"0.8.0"` → `"1.0.0"`（发布环境无根目录 VERSION 文件，SDK version 必须正确上报）。

流程：

- 全量测试：1.0.0 发布门禁 92 passed / 0 failed / 0 skipped（2026-09-07 实测；外部依赖测试优雅 SKIP 不计失败）。
- 零警告构建（`mojo build` 主程序）+ src/tests lint 0。
- 教程复核（MAJOR 强制）：todo-tutorial 与 bookmarks 无受影响 API 使用（两处破坏性变更均不在教程路径）；`pixi run tutorial-smoke` 通过。
- 打包：`make build` 真打包验证——产物 `nova-1.0.0-hb0f4dca_0.conda` depends 含 `flare >=0.2.0,<0.3`（recipe 窗口修复生效）；`make upload` 上传 mojo-force 成功。
- 冒烟：解压 .conda 用其 `nova.mojoc` 编译自包含 bench app（deploy/bench-repro/bench_app.mojo），起服验证 `/health` → `{"status":"ok"}`、`/` → `Hello, Nova!`（0.13.1 同款冒烟路径；干净 env `pixi add` 安装冒烟可作复核，CDN 不稳时本路径即为发布门禁冒烟）。
- tag `v1.0.0`（仓库私有期 GitHub Release 不对外公开，流程保留）。

## 0.13.1 Release Notes（归档）

**2026-09-04 发布 0.13.1**——分发包运行依赖补齐 + 文档代码块门禁收口。

本次 PATCH 修复 0.13.0 的分发回归：`src/recipe.yaml` 的 conda run-deps 此前未含 `bcrypt`/`jinja2`，而 `nova.security.hash` 的原生 KDF 由 dev 链接的独立 mojo-bcrypt 仓库（不在分发包内）提供——发布环境 `hash_password`/`verify_password` 实际走纯 Python bcrypt 回退、`TemplateResponse.jinja2`/`jinja2_string` 调用时 `import jinja2`，只装 `mojo + nova` 的干净环境使用这两类内置能力即 `ModuleNotFoundError` → 500（2026-09-04 教程 env SIGILL/exit 132 的根因链，此前仅教程 `pixi.toml` 自声明规避）。已补入 recipe run-deps（`bcrypt >=5.0.0,<6` / `jinja2 >=3.1.6,<4`，与主项目 pixi.toml / 教程声明同界），消费者无需再自声明（既有声明保留亦无害）。

Fixed：

- 分发包运行依赖缺口（bcrypt/jinja2），详见 [CHANGELOG 0.13.1 段](https://github.com/mojothon/nova/blob/main/CHANGELOG.md)。

Docs：

- 关闭「CI 抽取文档代码块编译」候选并落门禁边界说明（docs/examples/README.md、scripts/tutorial_smoke.sh 头注释修正）。

流程：

- 全量测试 **88 passed / 0 failed / 1 skipped**（0.13.1 实测，与 0.13.0 同基线；1 skipped 为 HTTP/2 e2e，`h2` 包未装优雅跳过）。零警告门禁 PASS（含 recipe source 形状静态校验）。
- `nova-0.13.1-hb0f4dca_0` 已打包上传 mojo-force（2026-09-04）。干净环境验证（scratch pixi 项目仅声明 mojo + nova + python，**不声明 bcrypt/jinja2**）：`nova smoke test: ok`；`import bcrypt 5.0.0 / jinja2 3.1.6` 随 nova run-deps 透传成功；`nova.security.hash` 生产回退路径（无 mojo-bcrypt、无手动声明）hash_password/verify_password 往返通过——0.13.0 run-deps 缺口随 0.13.1 闭环。

兼容性：

- 纯 PATCH 修复 + 文档，无破坏性变更（无 Breaking Changes 块）。

## 0.13.0 Release Notes（归档）

**2026-09-03 发布 0.13.0**——ORM 类型化读取层 + B 层遗留收口 + 应用就绪验证资产补齐。

本次发布把 0.12.0 之后的跨轨增量收口为一次 MINOR：主线是把 B 层遗留的 DX 摩擦项收口（ORM 结果集按列类型读取 `TypedRow`、TestClient cookie 会话保持、迁移 ADD COLUMN 类型保真），补齐 A 层「应用就绪」验证资产（worker 生命周期 e2e、PG/MySQL docker 冒烟、GPU/MAX 推理路径证据），同期完成架构债务 #4（五个最大文件全部拆分，900+ 行文件清零）与 C 层治理第一波（0.x 稳定性说明、已知限制、first-party 属性标注）。

新增：

- **ORM 按列类型读取层**：`nova.orm.TypedRow[T]` / `typed_rows`，列名→typed getter（`get_bool` 原生吃 python bool/0/1，消解 `Int(py=x)!=0` 歧义；`get_int` / `get_float` / `get_float32` / `get_str` / `cell`），`from_row` 全列行。
- **TestClient 内置 cookie 会话保持**：client 自动维护服务端会话 Cookie，多步登录态流程可连续断言（请求方法签名改 `mut self`，调用侧 `var client` 全兼容）。
- **A 层验证资产 + docs 参考资产**：worker 三模式生命周期 e2e + 单测、PG/MySQL docker 冒烟（compose PG16:15432 / MySQL8:13306 + `db_smoke.sh`）、graceful/logging/cli 单测；GPU/MAX 推理路径 A100 实测证据，metrics 面板与告警模板为运维工件文档（不进内核）。

Changed：

- 迁移 ADD COLUMN 类型保真：`diff[T]` 编译期列名→SQLite 类型映射，ADD COLUMN 不再恒 TEXT（`auto_migrate` / `autogenerate` 按类型附 DEFAULT 0/0.0/''；`column_types` 覆盖仍优先）。
- 资源 `close()` 契约统一：幂等 + 永不 raises（17 处收口）。
- 架构债务 #4 收官：五个最大文件（843–1177 行）全拆分，900+ 行清零，全库最大 `orm/migration.mojo` 797 行。
- 示例应用迁出内核 → 独立仓库 `nova-demo`（内核 `main.mojo` 为极简入口，`/` + `/health` JSON + 三运行模式）；密码哈希运行时实现迁出 → `mojo-bcrypt`（`nova.security.hash` 自动回退纯 Python bcrypt，行为契约不变）。
- flare 运行依赖下限收紧至 `>= 0.1.6`（0.1.6-hb0f4dca_4，prefix.dev）。

Fixed：

- MCP 池化客户端在 HTTP 代理环境挂起（底层 flare 0.1.6 修复 keep-alive 空闲读在代理连接上不返回）。

流程：

- 全量测试 **88 passed / 0 failed / 1 skipped**（0.13.0 实测，含新节 typed_columns / cookie_jar / migration_v2 与 A 层资产节；1 skipped 为 HTTP/2 e2e，python `h2` 包未装优雅跳过）。零警告门禁 PASS。tutorial-smoke 复核：0.13.0 无破坏性变更（非强制），本次仍作为首个教程复核门禁演练执行——`docs/tutorial.md` 依赖示例随版本同步（`>=0.13.0,<0.14`），`docs/examples/todo-tutorial/` 逐章快照 + 终点态在 0.13.0 源码上编译、第 6 章 TestClient 冒烟全部通过。
- `nova-0.13.0-hb0f4dca_0` 已打包上传 mojo-force（2026-09-03），干净环境 `pixi add nova` + 冒烟测试通过（`nova smoke test: ok`）。

兼容性：

- 纯新增 + 修复 + 治理，无破坏性变更（无 Breaking Changes 块）；TestClient 请求方法签名改 `mut self`（`var client` 全兼容）；示例应用迁出仅影响内核仓库自建应用，分发包 API 面不变。

## 0.12.0 Release Notes（归档）

**2026-08-31 发布 0.12.0**——内核轨四项收官（任务历史 + i18n + trace 采样 + 迁移增强）。

本次发布把内核轨排期的四项能力一次交付：任务执行历史持久化与状态查询 API（`nova.tasks.history`，Redis-backed，复用既有 TaskBroker/RedisClient）、i18n / 国际化管线（`nova.i18n` opt-in 独立包，沿用 `nova.session` 独立包 + 按需 import 模式）、trace 采样策略配置（`nova.observability.sampler`，对齐 OTel `AlwaysOnSampler` / `AlwaysOffSampler` / `TraceIdRatioBasedSampler`）、数据库迁移工具增强（`nova.orm.migration_scripts`，autogenerate 可逆迁移 + versions 目录组织，对标 Alembic）。

流程：

- 全量测试 **84 passed / 0 failed / 0 skipped**（含新增节 74 trace 采样与节 75 迁移脚本）；零警告门禁 PASS（`mojo precompile nova` 零警告、src + tests lint 为 0、`mojo build -I src src/main.mojo` 无警告）。`nova-0.12.0-hb0f4dca_0` 已打包上传 mojo-force（2026-09-01），干净环境 `pixi add nova` + 冒烟测试通过（`nova smoke test: ok`）。
- 文档同步：`docs/orm.md` 迁移章节重写（替换不存在的旧 API 示例，新增「自动生成」「迁移文件组织」两小节）；`docs/version.md` / `docs/support.md` 路线图内核轨四项转正；README 徽章与分发声明随 `VERSION` 同步。

兼容性：

- 纯新增，无破坏性变更（无 Breaking Changes 块）；`TaskMessage` 从 `nova.tasks.broker` 下沉至 `nova.tasks.types` 但原导入路径保持向后兼容；0.11.1 起要求构建 H3 应用时链接 libpython 的约定延续。

## 0.11.1 Release Notes（归档）

**2026-08-31 发布 0.11.1**——HTTP/3 GIL 修复（CPython 3.14 后台线程崩溃）。

修复：

- H3 反应器跑在裸 pthread 上，无 Python 线程状态；构造 `NovaRequest` 时首个 `Python.dict()` 在 CPython 3.14 崩于 `PyDict_New`（`_Py_freelists_GET` 读未初始化线程状态的 per-thread freelist）。根因是 MAX Python interop 在独立 pthread 调 Python C API 未持 GIL（工具链缺陷），导致全量测试节 65 必败。
- 修复方式：请求处理期间 `PyGILState_Ensure`/`PyGILState_Release` 手动持锁（任意原生线程可调，首次调用即初始化线程状态）。**构建变更**：含 HTTP/3 的应用须链接 libpython（与 SQLite FFI 同模式）——`mojo build -Xlinker -L<env>/lib -Xlinker -lpython3.14`；`mojo run`/JIT 无法解析外部符号，须 `mojo build`（与 sqlite-ffi 行为一致）。不启用 `http3=True` 的应用不受影响。

流程：

- 全量测试 **79 passed / 0 failed / 1 skipped**（节 65 H3 恢复，5 断言连跑 3 次稳定；节 55 bench 门禁随 0.11.0 已修复）；零警告门禁 PASS。`nova-0.11.1-hb0f4dca_0` 打包上传 mojo-force。

兼容性：

- 运行 API 无破坏性变更；仅 HTTP/3 应用的构建命令需加链接参数（0.11.0 及更早版本的构建命令对非 H3 应用依旧有效）。

## 0.11.0 Release Notes（归档）

**2026-08-31 发布 0.11.0**——AI Agent 栈补齐 + 服务端会话。

本次发布把 08-28 之后累积的 AI Agent 栈补齐项（MCP Sampling / McpClient SSE 通知订阅 / McpClient 提示词方法 / A2A 跨进程 e2e / A2A 标准发现端点）与首个**服务端会话**能力合并为一个 MINOR 里程碑，并同步落地支持政策与供应链 SBOM：

新增：

- 服务端会话（`nova.session`，独立包按需 import）：会话数据存服务器端（`memory` 进程内 dict / `redis` 共享存储），浏览器只持不透明签名 Cookie（`<sid>.<b64url(hmac-sha256)>`，篡改/伪造在存储查询前即拒）。API：`mount_session(app, secret, cookie_name, max_age, secure, http_only, same_site, backend, redis)` 注册中间件；处理器侧 `session_get`（惰性创建）/ `session_set` / `session_touch` / `session_destroy` / `session_rotate`（防会话固定）/ `session_id`。惰性会话——只读请求不创建不落 Cookie；Redis 后端键 `nova:session:<sid>` 原生 TTL + fd 停靠复用，多 worker/多节点部署必须选 Redis。测试 10 节（run_tests.sh 节 72），文档 `docs/sessions.md` 已注册 mkdocs。
- MCP Sampling（服务端发起采样）：`mcp_request_sampling` 广播带 id 的 `sampling/createMessage` 请求帧 + `mcp_poll_sampling_result` 轮询客户端应答；客户端 `McpClient.open_notification_stream()` 配合 `reply_to_sampling` 回帖。
- McpClient SSE 通知订阅：纯 Mojo 传输（flare `TcpStream` + 手写 GET wire，零 Python urllib），`McpNotificationStream.next()` 拉取式消费，超时保活。
- A2A 跨进程 e2e：真实 Nova app 挂载 A2AAgent + `A2AClient` 全流程（card/discovery、任务生命周期、artifact、SSE 事件序列），并注册协议固定路径 `/.well-known/agent-card.json` 标准发现端点。
- AI Agent 栈专题文档：`docs/mcp.md` / `docs/a2a.md` / `docs/llm.md` / `docs/dev.md`（mkdocs 分组导航），修复 mkdocs YAML 语法错误。

流程：

- 全量测试 77 passed / 2 failed / 1 skipped——节 55 bench 门禁修复（argparse `%` 转义）后通过；节 65 HTTP/3 为 Python 3.14 + MAX interop GIL 缺陷的已知环境问题（工具链层，非 nova 代码可修，已记录）。`mojo precompile` 零警告；`nova-0.11.0-hb0f4dca_0` 打包上传 mojo-force。
- Prefix 分发延续：0.10.0 build 4 补传含 MCP/A2A 全栈源码（08-31）；本次 0.11.0 为新版本号从 build 0 起。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本无破坏性变更，均为纯增量能力（会话为可选挂载，MCP/A2A 增强为协议面扩展）。

## 0.10.0 Release Notes（归档）

**2026-08-28 发布 0.10.0**——生产加固四件套 + 架构债务清理 + 评价报告闭环。

本次发布把三批工作合并为一个 MINOR 里程碑：评价报告点名的工程性缺口（可信代理 / 请求体限制 / 安全默认值 / 优雅关闭）全部闭环，架构债务 #1-#6 全部清理，评价报告建议 #6/#7 落地，另有两条与生产加固同时暴露的修复：

新增：

- 优雅关闭请求排空（`Nova.run(..., graceful_shutdown_ms=...)` + `nova.graceful.serve_graceful`）：SIGTERM/SIGINT 后先停收新请求、再排空 in-flight 再退出。实现上探针实测发现 Mojo 运行时在 `main()` 前创建 8 个工作线程（空信号掩码），线程级屏蔽无效，改为进程级 `signal()` 处置（disposition 全线程共享、handler 仅一次原子 store 到 `mmap` 固定地址 flag 页）+ 看门狗轮询调 flare 线程安全 `HttpServer.drain()`。`main.mojo` 的 worker 与单进程模式均挂 `graceful_shutdown_ms=10_000`。

Changed：

- 可信代理（`Nova.set_trusted_proxies(List[String])` + `NovaRequest.client_ip()` / `peer_ip()`）：默认无 trusted 时返回 peer 忽略 XFF（防伪造），nginx/Gin 式右到左扫描；logger IN 行追加真实 client IP。
- 请求体默认 10 MiB 限制（`set_max_body_size(-1)` 恢复无限制）——**行为变更**：此前默认无限制，现默认限 10 MiB 防 DoS，超限 413。
- `responses.json()` 统一带 `X-Content-Type-Options: nosniff`——**行为变更**：安全头默认带上，此前需显式启用 SecurityHeaders。
- 收敛导出面（架构债务 #5）、注释语言统一（评价报告建议 #6）、benchmark 稳定性（评价报告建议 #7，门禁改中位数采样 + 相对基线硬失败）、所有权标注与资源生命周期显式化（架构债务 #6）、拆分上帝文件（架构债务 #4）、合并双日志系统（架构债务 #3）、收敛双底层抽象（架构债务 #2）、解除 app↔mcp 循环依赖（架构债务 #1）。

Fixed：

- `unsafe_alloc` 内存误用 glibc `free` 崩溃（`http3.mojo` 与 `graceful.mojo`，改 `Pointer.unsafe_free()`）。
- `run_tests.sh` 端口就绪检查竞态（探测移到服务器启动之前）。

流程：

- 全量测试（run_tests.sh 69+ 节，新增节 16a/16b/70）全绿；`mojo precompile src/nova/` 与 `mojo build -I src src/main.mojo` 零警告。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本为向后兼容的新增 + 行为收紧（body limit 默认值、nosniff 默认值），均无 API 破坏。

## 0.9.0 Release Notes（归档）

**2026-08-28 发布 0.9.0**——GraphQL over HTTP 挂载层 + OTLP SDK 版本号单一来源修复。

本次发布继续 PLAN 阶段 3（P3-2 GraphQL HTTP 出口、P3-3 OTLP 版本修复），为 0.8.0 的 DevTools 运行时自省补齐 GraphQL 的 HTTP 出口，并修正遥测资源属性中的版本号脱节问题：

新增：

- GraphQL over HTTP（`nova.graphql.GraphQLHandler`）：`register_routes(app)` 挂载 `POST /graphql`（JSON body `{query, operationName, variables}` → `{"data":...}` / 4xx 错误，支持 `application/graphql` 内容类型）与 `GET /graphql?query=...`（introspection 与工具类查询）。schema 经 `export_state()` / `from_state()` 快照为 Python dict 挂到 `sys._nova_graphql` 槽位（路由 handler 是 thin 闭包无法捕获 schema，沿用 P3-1 DevTools 的 sys 槽位模式；快照持有活引用，恢复后与原 schema 同步）。非法 JSON → 400、缺 query → 400、未知字段 → 200 带 `errors`。

修复：

- OTLP SDK 版本号单一来源：`nova.observability.otlp._sdk_version()` 硬编码 `"0.4.1"`，与根目录 `VERSION`（0.8.0）脱节，导致 `telemetry.sdk.version` / scope `version` 资源属性报告错误版本。现改为读取根目录 `VERSION` 文件（镜像 `main._framework_version` 模式），缺失时 fallback `"0.8.0"`；同步把 `main.mojo` 的 fallback 常量从 `"0.4.0"` 更新为 `"0.8.0"`。

流程：

- 全量测试 75 passed 0 failed（新增节 69 GraphQL HTTP：9 用例；OTLP 测试新增 `telemetry.sdk.version` 断言 8/8 全绿）；`mojo precompile src/nova/` 与 `mojo build -I src src/main.mojo` 零警告。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本无已知破坏性变更，两项均为纯增量/修复（GraphQL 端点为可选接入，默认关闭）。


## 0.8.0 Release Notes（归档）

**2026-08-27 发布 0.8.0**——Datastar/HTTP3/Redis 分布式栈 + DevTools 自省。

本次发布完成 PLAN 阶段 2（P2-1 Datastar、P2-2 HTTP/3、P2-3 Redis 任务队列、P2-4 Redis 分布式响应缓存）并启动阶段 3（P3-1 DevTools 运行时自省）：

新增：

- Datastar SSE 超媒体（`nova.datastar`）：`patch_elements` / `patch_signals` 直接生成 Datastar 1.0 协议的 `datastar-patch-elements` / `datastar-patch-signals` SSE 事件（`data: 键 值` 行式协议），`PatchElements` 八态 mode / namespace / View Transition，复用 flare `SseEvent` + `SseChannel` 并天然配合 `SseReplayBuffer` 断点续传。
- HTTP/3 (QUIC) 服务端（`nova.http.http3.H3Server`）：`Nova.run(..., http3=True)` 在同一 host 上额外起 UDP/QUIC 监听（默认与 TCP 同端口或 `http3_port` 指定），H3 反应器跑在后台 pthread，与 TCP 共享同一路由/中间件/异常处理（`ArcPointer[NovaAppHandler]`），QUIC 强制 TLS。
- Redis 任务队列 + 死信队列（`nova.tasks.RedisClient` / `TaskBroker` / `QueueWorker`）：纯 Mojo RESP 客户端（libc socket FFI，零 Python 热路径），LPUSH/BRPOP 跨进程/多 worker 分布式队列，失败自动重试、达 `max_attempts` 进 `<queue>:dlq` 死信队列，附 `pending` / `dlq_size` / `peek_dlq` / `flush` 运维 API。
- Redis 分布式响应缓存（`nova.cache.RedisResponseCache` + `CacheMiddleware.redis()`）：把纯 Mojo `RedisClient` 接入缓存层实现"可插拔缓存后端（内存/Redis）"的 Redis 后端，条目 JSON 序列化与内存后端 shape 一致，`nova:cache:` 命名空间前缀，服务端 `SET EX` 兜底过期，`invalidate_key` / `invalidate_prefix` / `clear` / `size` / `keys` 运维 API——**跨 worker/跨进程/跨主机集群级缓存**（一个 worker 写入、所有 worker 命中）。
- DevTools 运行时自省（`nova.devtools`）：`DevTools.register_routes(app)` 挂载 `GET /__nova__/status` / `routes` / `requests` / `orm` / `middleware`（按名聚合 avg/min/max 耗时）五个 JSON 端点；`dev.install()` 请求日志中间件自动记录 method/path/status/duration 与中间件时间线（`set_max_logs` 裁剪）；共享状态经 `sys._nova_devtools` 槽位幂等挂载。

修复：

- 缓存中间件 miss 误判为命中：Python `str(None) == "None"` 恒非空导致首次请求必走"命中"分支崩溃，改用 `is None` 判定（内存 + Redis 后端同时受益）。
- `If-None-Match` 请求头未透传：`NovaRequest` 白名单缺该头导致 `CacheMiddleware` 的 304 条件请求从未生效，现已加入透传。

流程：

- 全量测试 68 sections 全绿（新增节 64-68：Datastar / HTTP/3 / Redis 任务队列 / Redis 缓存 / DevTools）；`mojo precompile src/nova/` 与 `mojo build -I src src/main.mojo` 零警告。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本无已知破坏性变更，五项新增均为纯增量能力（HTTP/3、Redis 后端、DevTools 端点为可选接入，默认关闭）。

## 0.7.0 Release Notes（归档）

**2026-08-27 发布 0.7.0**——生产缺口闭环：并发/总线/调度 + 生态桥。

本次发布依据 `research_report_nova_gap_analysis.md`（nova 与 Sweet-Framework / bellows / mojo-http / FireClaw / mojo-template / floki 六参考项目差距分析）落地全部 P0/P1 缺口：

新增：

- 阻塞 handler 线程池隔离（`nova.concurrent.run_blocking`，基于 Flare `block_in_pool`）：阻塞 syscall（DB、磁盘、同步上游）移出反应器线程，进程级并发上限与 Flare 池共享。
- 跨 worker 广播事件总线（`nova.events.CrossProcessBus`，loopback UDP 组播）：多 worker（`--workers N`）模式下事件/WS 房间/SSE 信号跨进程扇出，at-most-once。
- Cron / 定时间隔调度器（`nova.tasks.TaskScheduler`）：`add_every` 固定间隔 + `add_cron` 五段 cron（`*`/`*/n`/`a,b`/`a-b`/`a-b/n`），daemon 线程 tick + 线程池执行。
- SSE Last-Event-ID 断点续传（`nova.http.sse`）：`sse_event_with_id` / `sse_resume_id` / `SseReplayBuffer`（256 有界 FIFO），`Last-Event-ID` 头进入请求透传白名单。
- WSGI/ASGI 网关（`nova.gateway.WSGIApp` / `ASGIApp`）：PEP 3333 + ASGI 3.0，把 Python 存量应用挂进 Nova 路由并桥回 `flare.Response`。
- 纯 Mojo SQLite FFI 驱动（`nova.orm.SQLiteFFIDriver`）：零 Python 依赖直连 libsqlite3，`executemany` 快速路径 10k 行 ~14.9ms；JIT 无法解析 libsqlite3 符号，须 `mojo build -Xlinker -lsqlite3`。

流程：

- 全量测试 63 sections 全绿（69 passed / 0 failed / 0 skipped）；`mojo precompile src/nova/` 与 `mojo build -I src src/main.mojo` 零警告；SSE 订阅生命周期修复（Mojo 1.0 move 误杀订阅，refcount 门控析构）。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本无已知破坏性变更，六项均为纯增量新增能力（SSE 续传/网关/SQLite FFI 为可选接入）。

## 0.6.0 Release Notes（归档）

**2026-08-26 发布 0.6.0**——Agent 栈 P0/P1/P2 全线闭环。

新增：

- Agent 栈：SSE 流式输出 + HITL 人工审批（`nova.agent.AgentEventSource`）、Agent 会话持久化（`AgentSession` + `agent_sessions` 表）、内置工具集（`read_file`/`write_file`/`glob`/`grep`/`bash`/`web_fetch`）、三层权限模型（`ToolPermission` + 黑名单 + hooks）、Agent 流水线、多智能体编排、MCP 流式传输与 OAuth PKCE + 限流、A2A 流式传输、Python Agent SDK（`src/nova_sdk/`）。
- 全链路 UTF-8 字节精确修复；CLI Runner shell 命令走 libc `system(3)`；Mojo 1.0.0 稳定版定位。

流程：

- 0.5.0 → 0.6.0 迁移指南已归档（0.5.5 起 SSE 帧格式为行为变更）。

兼容性：

- 无破坏性变更，均为新增能力。

## 0.5.0 Release Notes（归档）

**2026-08-19 发布 0.5.0**——可观测性、异步 ORM 与发布流程就绪。

新增：

- OTLP/HTTP 导出（`nova.observability.otlp`，零 SDK）：span store 序列化 `ExportTraceServiceRequest`，同步/异步导出到标准 collector，环境变量默认配置。
- 异步 ORM（`nova.orm.async_engine.AsyncEngine`）：asyncpg 连接池 + 后台 asyncio 事件循环线程，`?` → `$N` 占位符转换，PG 方言 DDL，事务原子回滚。
- 公开性能基准报告（`docs/benchmarks.md`）：单 Worker 31,182 / 4 Worker 117,614 QPS，3.77x 近线性扩展，含复现与限制。
- 贡献者治理资产：CONTRIBUTING / SECURITY / CODE_OF_CONDUCT / issue·PR 模板，README「贡献与治理」段落。

流程：

- 发布策略与流程文档化（本文档）；Prefix conda channel 渠道确认（`mojo-force`）。

兼容性：

- 0.x 阶段 MINOR 可含不兼容变更；本版本无已知破坏性变更，均为新增能力。
