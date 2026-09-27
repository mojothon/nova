# 2.0 发布范围提案

> **这份文档是什么。** [roadmap-v2.md](roadmap-v2.md) 是债务账（每条写清现状与判定理由）；本文是**范围提案**——回答「2.0.0 这一版到底装什么、不装什么、为什么」，供拍板。静态盘点日期 2026-09-21（grep + 读码，未跑活体；性能数字引用的是此前 09-14/09-20 的实测记录，出处随条注明）。拍板后本文的「建议」列改写为「决定」，并回写 roadmap-v2.md 对应条目。
>
> **2026-09-22 复核**：条目数与落地进度按当日重新统计（`[Unreleased]` 66 → **113** 条；全量测试 120 passed / 0 failed；热路径门禁 PASS 513 处）。原盘点里的过期数字已就地更正，不另开新文件。

## 一、发布 2.0 的触发条件核对

开启口径（历史约定）：`[Unreleased]` 攒够能讲一次迁移、或下游出现真实互操作压力。当前状态：

- `[Unreleased]` 于 09-22 结算为 **123 条**（Fixed 24 / Tests 13 / Added 44 / Changed 24 / Performance 7 / **Breaking 11**）：11 条 Breaking = 三条行为翻转（V2-02 的 405 + `Allow`、V2-04 的 docs 显式挂载、V2-06 的 `rate` 参与判定）+ 三条 🟥 必做（V2-01 / V2-13 / V2-14）+ 五条早先入账的（DI 的 `db` 通道、中间件配置键、`req.di` 延迟物化、A2A 与 graphql 的 wire 字节）。**已出成 1.1.0（112 条非破坏性）与 2.0.0（11 条 Breaking）**；09-23 起新一轮：V2-15 的四条进 3.0，V2-03 的文档半边与 V2-10 进 2.1。
- 下游互操作压力：暂无外部用户报告；但 flare 0.2.1 的经验（conda 依赖约束不到 build ⇒ 修复必须抬版本才能被钉住）说明依赖面已经开始需要版本语义。
- 迁移叙事：三条 🟥 必做（V2-01/13/14）恰好都是「API 形状变化」，可以合并讲成一次「错误形状 + A2A task + graphql resolver」的迁移。
- **十条候选项的落地进度（09-23 第五次复核）：10 / 10** —— V2-03 只落地一半（`req.di` 延迟物化已进 Breaking，同一条里的其余判据未做）、V2-11 是政策空转（1.x 至今零 deprecated，照抄执行即可）、**V2-02 / V2-04 / V2-06 同日落地**（未知方法回 405 + `Allow`；docs 与 openapi 改为显式挂载；限流的 `rate` 真正参与判定 —— 三条都由全生命周期实测钉住）；**三条 🟥（V2-01/13/14）当天全部落地**（错误体默认 problem+json + 回退开关；A2A task 进 `TaskTable`、`get_task()` 返回 `Task`；graphql resolver 有显式返回契约、errors 元素统一成对象）。**V2-03 的文档半边与 V2-10 同日收尾**（`req.scope` 进 `docs/di.md` 开头；`serves_python()` 的判据改为「声明式纯度」），**V2-15 的四条默认值同日翻转**。至此十条候选项全部结算完毕；四条安全默认值不再钉在 `tests/test_known_gaps.mojo`（只剩 BRPOP 那条，属 V2-17）。

**结论：触发条件成立、这版非发不可；但「够格发」说的是触发条件，不是现在就能切版本——范围先收口、十条逐一落地后才切。**

## 二、范围建议总表（21 条逐一判去留）

| 条目 | 主题 | roadmap 状态 | 本提案判定 | 理由 |
|------|------|------|------|------|
| V2-01 | 默认错误形状 → RFC 9457 | ✅ 2026-09-22 落地 | 已做 | 生产端各自产出 problem+json，形状与安装顺序无关；`Nova.use_legacy_error_bodies()` 是回退 |
| V2-13 | A2A task 存储脱 dict | ✅ 2026-09-22 落地 | 已做 | task 收成 Mojo struct（`TaskTable` 堆单元），`get_task()` 返回 `Task` **副本**；mount 交出单元地址，共享语义不变 |
| V2-14 | graphql resolver 返回值契约 | ✅ 2026-09-22 落地 | 已做 | resolver 返回 JSON 文档的字符串（Python 对象仍可用）；errors 元素统一成 `{"message": ...}`；带 `data` 的路径已无跨界往返 |
| V2-03 | `req.di` 不再默认物化 | ✅ 2026-09-23 落地 | 已做（分两半） | 延迟物化随 2.0（Breaking）；`req.scope` 成为文档第一选择随 2.1 |
| V2-10 | 默认路径零 Python | ✅ 2026-09-23 落地 | 已做（设计：纯度靠声明） | 普通路由可声明 `python_free=True`；`serves_python()` 不再是「有普通 handler 就真」。`build_scope_dict` / `http/streaming` 是 DI / SSE 的代价，不在默认路径 |
| V2-15 | 安全默认值翻转（secure/CSP/CSRF/nbf） | ✅ 2026-09-23 落地 | 已做，随 **3.0** | 四条翻转，退出开关留在原地（角色从「开启」变「关闭」）；三条缺口钉子已删，事实搬进各自模块的测试 |
| V2-02 | 未知方法回 405 | ✅ 2026-09-22 落地 | 已做 | 行为翻转 + `Allow` 头；今日 404 的钉子已随之翻转，`Allow` 含 raw 车道、顺序规范化、洋葱路径走管道收尾 |
| V2-04 | docs/openapi 显式挂载 | ✅ 2026-09-22 落地 | 已做 | `auto_docs_enabled` 默认 False，`enable_openapi_docs()`（延迟到 `run()`）/ `mount_openapi_docs()`（就地）两道入口；代价（挂两条普通路由 ⇒ `python_free()` 转假）写在明处 |
| V2-06 | 限流 `rate` 参与判定 + per-client 桶 | ✅ 2026-09-22 落地 | 已做 | 令牌桶：`rate` = 稳态放行速度，`burst` = 突发容量；per-client 分桶做成显式开关，默认仍是一桶 |
| V2-11 | 删除 deprecated 面 | ✅ 2026-09-22 结算 | 已做 | 1.x 至今零 deprecated 项；jinja2 通道经复核**不是** legacy（见 roadmap 该节），不删。结算的产出是账本 + `pixi run gate-deprecation` |
| V2-17 | 任务队列 ack | 🟧 候选 | **延后 2.x** | 是功能缺口不是形状变化，放 2.1 不违约；与「BRPOP 丢任务」钉子同侧 |
| V2-18 | TLS 并发 accept | 🟧 候选 | **延后 2.x** | 同上，性能项；`serve_tls` 单线程串行是当前文档如实描述的边界 |
| V2-05 | Accept-Language 宽容回退 | ⬜ 设计如此 | 不进 | 若收紧则做成开关，另行立项 |
| V2-19 | 多区间 Range | ⬜ 设计如此 | 不进 | 维持忽略并回 200 |
| V2-07/08/09/12/16/20/21 | —— | ✅ 已收口 | —— | 不欠账 |

**进 2.0 合计：10 条**（3 必做 + 2 Python 面 + 1 安全 + 3 顺手 + 1 政策空转）。

## 三、Python / PythonObject 替换面（2.0 与「永不」之间的三层）

静态盘点（09-22 重数）：**95 个文件含 `PythonObject`**（与 09-21 一致）；`src/nova` 内 `Python.evaluate` **530 处** + `import_module` **137 处**（合计 667，tests/ 另有 754 处）。`import_module` 按模块频次：sys 37 / json 17 / threading 6 / builtins 6 / time 5 / os 5 / concurrent.futures 4 / sqlite3 3 / uuid·urllib·subprocess·queue·pathlib·logging·datetime 各 2 / watchdog、urllib.request、struct、socket、signal、secrets、re、psutil、nova_reload_handler、mojo_bcrypt、logging.handlers、hashlib、ctypes、base64 各 1。

> 边界口径与 V2-10 一致：目标**不是消灭 PythonObject**，而是「默认请求路径零 Python + 深依赖保持可选」。推到更远就变了味——WSGI 桥、dev 工具链换成 Mojo 没有收益。

### 第一层：可以换，纯体力，不必等 2.0（1.x MINOR 即可做）

| 现用 Python | Mojo 替代 | 调用点 |
|---|---|---|
| `json` 模块 | `json.prelude` 的 `Value/loads/dumps` | a2a/types、tasks/broker 等 17 处 import |

> **json 行的甄别结论（2026-09-21 落实当日复核）**：17 处 `import_module("json")` 逐一核对后，**1.x 侧无可换点**——全部满足以下两类之一：①数据源头是 Python dict（broker envelope、A2A task、agent 消息、cache entry、trace spans、MCP result），散点换 dumps 会引入跨界往返（实测慢 23%），须等 V2-13/14 连根换；②1.0 兼容物化（`jwt_verify` 返回 Python dict 是冻结面，内部已是 `Value`，最后一步 `loads(dumps(claims))` 纯为形状承诺服务）。第一层其余六项（time/文件IO/uuid/datetime/PKCE/fnmatch+re）当日已完成并逐项提交。
| `time` | `nova.core.clock.monotonic_ms` / flare `_libc_time`（已存在） | scheduler 等 5 处 |
| `uuid` | 读 `/dev/urandom` 自实现 RFC 4122 v4，约几十行 | tasks/broker、a2a/http |
| `datetime` | libc `strftime`/`gmtime` 封装 | tasks/history、tasks/broker |
| `base64` + `secrets` + `hashlib` | base64 手写；secrets 换 urandom；sha256 走 FFI libcrypto 或纯 Mojo 实现 | mcp/oauth（PKCE） |
| `open(p).read()` | Mojo 文件 IO | http/template.add_file 等 |
| `fnmatch` / `re` | 手写 glob / 简化匹配（各仅 1 处） | events/bus、cli/scaffold |

json 替换的实测依据（09-14，n=3000）：错误信封 Python dict+dumps 35µs → `Value` 4µs（8.8×）；但**数据源头仍在 Python 时跨界往返慢 23%** ⇒ 换 json 必须连源头一起换，散点替换不划算——这也是 V2-13/14 必须在 2.0 一起做的原因。

### 第二层：换得掉，但等于重写子系统（2.0 范围内只做标注 ⭐ 的两项）

- ⭐ **`sqlite3` → libsqlite3 FFI**：FFI 直连的先例已在 `orm/sqlite_ffi.mojo`；`sqlite_ffi` 内残留的 `ctypes.string_at`（读 C 字符串）已换成 Mojo 指针读。**全清单性价比最高**，建议随 2.0 落地。剩余调用点的现状见下方盘点块（09-22 已逐处核对，按「结构性阻塞 / Python 域」分类，不再按文件罗列）。
  > **现状盘点（09-21）**：清单的三件事里两件已做 —— `string_at` → 裸指针读（`b0c50a8`）、`orm/sqlite.mojo` 的 `SQLiteDriver` 委托 FFI（`3883c3a`，公共 API 不变）。`orm/pool.mojo` / `agent/store.mojo` 未动，且**清单漏了 3 处**：`orm/async_engine.mojo`、`mcp/resources.mojo`、`agent/http_pipeline.mojo`（后两处是 `exec` 出来的 Python 源码字符串，`http_pipeline` 那条连 `import sqlite3` 都搜不到，写作 `json as j, sqlite3, datetime`）。
  > 剩下的按性质分两类：**结构性阻塞 2 处**（pool / agent store —— 连接以 PEP-249 `PythonObject` 在签名里流动，而 `SQLiteFFIDriver.connect(url) -> Self` 是 Mojo struct，换 import 解决不了）；**Python 域 3 处**（内嵌源码 / 用户脚本，按「设计如此」归档）。详见 `docs/plans/` 的 sqlite FFI 迁移条目。
- ⭐ **PythonObject 当共享可变状态 → Mojo 单元 + sys 挂地址**：metrics registry 先例（09-20 已落地，请求路径零帧 Python）可直接复制到 events / tasks / agent store。根因是 Mojo 无模块级可变变量，计数器/房间表只能挂 `sys`。
- **`threading` + `concurrent.futures` + `queue`**（scheduler / events / tasks）：Mojo 无 `std.threading`，要 FFI pthread + 自建队列与条件变量、重写调度事件循环。⚠️ 已知「不可从 Mojo pthread 调用 PythonObject（段错误）」⇒ 这块只能全或无，混合比现状更危险。**判：2.0 不动**，作为独立工作项另立项。
- ✅ **`logging.handlers` 轮转文件**（observability/logger.mojo，09-21 已落地）：自实现 `RotatingFileSink`——libc `FILE*` 常开追加 + 自维护字节计数 + `rename`/`remove` 的备份链，状态走 Mojo 单元 + `sys` 挂地址（与 metrics registry 同形）。语义对齐 Python：写前判断越界、`backup_count=0` 丢弃不备份、最老备份先滚出。`fsio` 补了 `file_size` / `file_exists` / `rename_file` / `remove_file` / `open_append` / `write_handle` / `flush_handle` / `close_handle`。钉子：`tests/test_logfile.mojo` 6 个用例（新增 `rotation_preserves_records`：新记录在、记录不重复、每行仍是完整 JSON——截断会被它抓住，已做变异验证）。
- ✅ **bcrypt（`mojo_bcrypt` 垫片）→ 纯 Mojo blowfish**（09-21 已落地）：系统无 libbcrypt，且 mojo-bcrypt 只出预编译 `.so`、不在分发包内 ⇒ FFI 只在开发机有效、发布环境仍回退 Python bcrypt，等于没去掉依赖。改走纯 Mojo：`security/sha512.mojo`（FIPS 180-4）+ `security/blowfish_tables.mojo`（π 常量冻结）+ `security/blowfish.mojo`（EksBlowfish：expandstate/expand0state/blf_enc）+ `security/bcrypt_pbkdf.mojo`（bcrypt_pbkdf，64 轮状态展开 + 外层 rounds 异或累积 + stride 散布）。新哈希（`$nova-bcrypt$`）全程无 Python；legacy `$2a$/$2b$/$2y$` 仍委托 Python bcrypt —— 那是另一套 KDF，重实现会与已存哈希不一致。钉子：`tests/test_bcrypt_pbkdf.mojo`（106 段）：SHA-512 对 `hashlib` 跨 112 字节填充边界、6 条 mojo-bcrypt 冻结 golden、与活体 mojo-bcrypt 对照（导入不到自跳过）、参数校验、hash/verify 往返。坑：bcrypt_hash 的 copy-out 是**小端**（`out[4i+0] = cdata[i] & 0xff`），按大端写会得逐字节反转的结果。
- **psycopg2 / mysql.connector / asyncpg**：唯一 Mojo 路径是 FFI libpq / libmysqlclient（类型转换、连接池、SSL，量最大）。判：**保持 Python 驱动 + extras + `require_python_module()` 闸门**——闸门（09-20 落地，105 段钉子）就是为这个存在的设计，这条不追。

### 第三层：不应该换（桥就是目的）

- `gateway.mojo` 的 `legacy.wsgi_app`：WSGI/ASGI 是 Python 生态协议，没有 Mojo 对应物——nova 的价值恰恰是能挂它们。
- dev 工具链（`watchdog`、`psutil`、`subprocess`、`signal`、`nova_reload_handler`）：全在请求路径外，换掉零收益。

## 四、验收判据（2.0 完成时逐一核）

1. 三条 🟥：不挂中间件也满足 `problem+json`；A2A task 在 Mojo 结构里、`get_task()` 不再是 dict；resolver 返回类型写进签名与文档。
2. `serves_python()` 默认 False；默认应用请求路径零帧 Python（`http/streaming`、`build_scope_dict` 清零）。
3. 四条安全默认值翻转后，`tests/test_known_gaps.mojo`（103 段）**全红**——四条钉子就是验收器。
4. 三处行为翻转（405 + `Allow`、docs 显式挂载、`rate` 参与判定）**09-22 当天全部翻完并各有对应测试翻新** —— 钉子在 `tests/test_router.mojo` / `test_exception.mojo` / `test_openapi_docs.mojo` / `test_python_free_lane.mojo` / `test_middlewares.mojo` 里。
5. sqlite 面按 09-22 盘点结算：结构性阻塞 2 处（连接以 PEP-249 `PythonObject` 在签名里流动 / 共享连接存在 `sys` 槽）与 Python 域 3 处（内嵌源码、用户脚本）各有归档结论。⚠️ 验收口径**不再**用「`import_module("sqlite3")` 在 `src/` 清零」——Python 域三处里 `agent/http_pipeline.mojo` 那处连 `import sqlite3` 这个字面都不出现（它写作 `import concurrent.futures as cf, json as j, sqlite3, datetime`），而 `orm/pool.mojo` 走的是 `__import__('sqlite3')`、也不是 `import_module` 的形状；grep 数不到它们，拿它当判据会得到假绿。
6. migration guide 覆盖全部形变条目。**当前进度：已入库的 8 条 Breaking 已全部登记**（DI 的 `db` 通道 / 中间件配置键 / `req.di` 延迟物化 / A2A 的 wire 字节 / graphql 的 wire 字节 / **09-22 新增的 V2-02 / V2-04 / V2-06 三条**；ORM 的 SQLite FFI 那条写在同一段但是非破坏性），V2-01/13/14 三条在落地时补。`[Unreleased]` 的 117 条全部归入 2.0.0。
7. V2-17 / V2-18 延后决定回写 roadmap-v2.md，并在 README 已知缺口清单同步措辞。
