# 2.0 待办清单（冻结面债务）

> **这份清单为什么存在。** 自 1.0.0（2026-09-07）起 Nova 承诺「API 与行为」双兼容：不兼容变更只在 MAJOR 递增时引入。代价是一批「知道该怎么改、但现在不能改」的东西会变成**半截状态** —— 读代码的人看到一处保守行为，分不清它是「还没做」还是「故意这样」。这份清单把这类状态一次性收拢：每条写清现状、为什么现在动不了、**到底是不是待办**，以及改完怎么算完成。

## 冻结面的准确口径

README「版本与兼容性承诺」给的是两个数：公共 API 的冻结范围以 `nova` 顶层导出面为准；而 **API 与行为双承诺**意味着行为也冻。所以下面四类即使一行导出都不动，也落在 2.0 一侧：

| 类别 | 举例 | 说明 |
|------|------|------|
| 响应体形状 | 默认错误 JSON 的键名 | 客户端按形状解析，改键名即破坏 |
| 状态码 | 未知方法回 404 还是 405 | 同上，而且影响缓存与网关层判定 |
| 默认挂载 | `run()` 自动挂 `/docs` | 现在能关（`disable_openapi_docs()`），但**默认值**要翻转就得等 MAJOR |
| 默认开关 | 是否默认物化 `req.di` | 影响「走这条路是否碰 GIL」，属于行为 |

## 判定规则（新来一条时先过这三问）

1. **形状会不会变？** 会 → **2.0**（🟥/🟧）。
2. **只是加法，或更快的内部实现？** → **1.x 的 MINOR/PATCH**（🟩）。冻结面保护的是已有用法，不保护「还没写的功能」。
3. **文档明明承诺了、实现却没做到？** → **1.x 的缺陷修复**（🟩）。「一直如此」不是冻结面豁免的理由。

三条都过完还悬着 → 记成 🟦 **待判定**，并在动手前把判定理由补进本清单（这也是「没人知道它是待办还是设计」的解法：把判定过程留在仓库里，而不是留在某次对话里）。

## 清单

| 编号 | 主题 | 状态 | 完成判据（可见的地方） |
|------|------|------|------------------------|
| [V2-01](#v2-01-默认错误形状统一为-rfc-9457) | 默认错误形状统一为 RFC 9457 | ✅ 2026-09-22 落地 | 不挂中间件也满足 `problem+json`，且结果不再由安装顺序决定 |
| [V2-02](#v2-02-未知方法打已存在路径回-405) | 未知方法打已存在路径回 405 | ✅ 2026-09-22 落地 | 方法不匹配 → `405` + 必带 `Allow`；两种未命中已分家（含 raw 车道、顺序规范化） |
| [V2-03](#v2-03-reqdi-不再是默认物化的-python-dict) | `req.di` 不再是默认物化的 Python dict | ✅ 2026-09-23 落地 | 延迟物化随 2.0（Breaking）；`req.scope` 成为文档第一选择随 2.1 |
| [V2-04](#v2-04-docs-与-openapijson-改为显式挂载) | `/docs` 与 `/openapi.json` 改为显式挂载 | ✅ 2026-09-22 落地 | 默认不再出现这两条路由；`enable_openapi_docs()` 才挂，代价（Python-bound）写在明处 |
| [V2-05](#v2-05-accept-language-的宽容回退) | `Accept-Language` 的宽容回退 | ⬜ 设计如此 | 不进 2.0（若收紧则是加开关） |
| [V2-06](#v2-06-限流的-rate-与-per-client-桶) | 限流的 `rate` 与 per-client 桶 | ✅ 2026-09-22 落地 | 令牌桶：`rate` = 稳态放行速度，`burst` = 突发容量；per-client 做成显式开关 |
| [V2-07](#v2-07-内存缓存不过期不淘汰) | 内存缓存不过期、不淘汰 | ✅ 已修（1.x，09-20） | TTL 真的生效（`test_middleware_ttl_expires_then_recomputes`） |
| [V2-08](#v2-08-wsgi--asgi-网关挂不上路由) | WSGI / ASGI 网关挂不上路由 | ✅ 已修（1.x，09-20） | 路由能代理任意方法（`Nova.any`） |
| [V2-09](#v2-09-chunked-上行与-upgrade-h2c) | chunked 上行 / `Upgrade: h2c` | ✅ 已收口（09-20） | `Upgrade: h2c` 此前记错（已通、已钉）；chunked 同日在上游 flare 修掉 |
| [V2-10](#v2-10-默认路径零-python) | 默认路径零 Python | ✅ 2026-09-23 落地（设计：纯度靠声明，不靠推断） | 普通路由可声明 `python_free=True`；无中间件/钩子/静态/异常处理器时整应用 False |
| [V2-11](#v2-11-删除-1x-累积的-deprecated-面) | 删除 1.x 累积的 deprecated 面 | ✅ 2026-09-22 结算（零 pending） | 账本为空；三处记账已由 `pixi run gate-deprecation` 盯住 |
| [V2-12](#v2-12-传递-python-依赖可选化) | 传递 Python 依赖可选化 | 🟩 不必等 2.0（09-20 判定，packaging 侧） | 依赖做成 extras；换原生后端那天再回本清单 |
| [V2-13](#v2-13-a2a-的-task-存储不再是-python-dict) | A2A 的 task 存储不再是 Python dict | ✅ 2026-09-22 落地 | task 存在 Mojo 结构里（`TaskTable`），`get_task()` 返回 `Task` 副本而非 dict |
| [V2-14](#v2-14-graphql-resolver-的返回值契约) | graphql resolver 的返回值契约 | ✅ 2026-09-22 落地 | resolver 返回 JSON 文档的字符串（Python 对象仍可用），`data` 直接进 Value |
| [V2-15](#v2-15-安全默认值的翻转) | 安全默认值的翻转（secure / CSP / CSRF / nbf） | ✅ 2026-09-23 落地 | 四条默认翻转，退出开关留在原地；三条缺口钉子已删，事实搬进各自模块的测试 |
| [V2-16](#v2-16-挂载的静态目录拿不到-if-modified-since) | 挂载的静态目录拿不到 `If-Modified-Since` | ✅ 已修（1.x，09-20） | 挂载目录下带未来 IMS 的 GET 回 304（`_test_date_axis_survives_the_onion`） |
| [V2-17](#v2-17-任务队列没有-ack) | 任务队列没有 ack | ✅ **4.0.0（2026-09-24）结算**：默认路径已换成 reserve→ack | 默认 `consume` 走 reserve→ack；未 ack 的任务可回收，崩溃不丢；`reliable=False` 退回旧的弹出即删 |
| [V2-18](#v2-18-tls-服务器是单线程串行-accept) | TLS 服务器是单线程串行 accept | 🟩 **3.3.0 已在 raw lane 上解决；4.1.0 起 python lane 也可**（普通路由需显式 `ssl_concurrent_python=True`） | 并发上限 2026-09-23 测出（400 并发 1,018 QPS，反向缩放）；2026-09-24 `ssl_concurrent=True` 让连接不再互相阻塞（raw lane 2,938 → 127,426 QPS，慢 peer 旁的第二客户端 11.6s → 212ms，见 [docs/benchmarks.md](../benchmarks.md)） |
| [V2-19](#v2-19-多区间-range-不实现) | 多区间 Range 不实现 | ⬜ 设计如此 | 不修；维持「忽略并回 200」 |
| [V2-20](#v2-20-事务期间的-crud-各借各的连接) | 事务期间的 CRUD 各借各的连接 | ✅ 已修（1.x，09-20） | 事务期内 CRUD 复用事务连接，`rollback()` 退得回来 |
| [V2-21](#v2-21-出站调用未统一到-timeout--retrypolicy--clientconfig) | 出站调用未统一到 `Timeout` / `RetryPolicy` / `ClientConfig` | ✅ 已收口（1.x，09-20） | MCP 两条路径（`use_pool` 开关）能被同一份 `ClientConfig` 配到超时与重试，默认行为一字不变（OTLP / MCP OAuth 刻意不接） |

状态图例：🟥 必做 · 🟧 候选 · ⬜ 设计如此（不是债） · 🟦 待判定 · 🟩 不必等 2.0 · ✅ 已在 1.x 收口（条目保留，供后来的人看清它曾经是什么）。

---

### V2-01 默认错误形状统一为 RFC 9457

✅ **已落地（2026-09-22）** —— 默认形状翻转（下面「为什么现在不能改」那段仍然成立：这是行为变更，攒到 2.0 才动是对的）。

- **改法（生产端，不是管道上再加一层）**：四处开始自己产出文档 —— ①异常处理器 `_default_error_response`
  直接用 `problem(...).to_response()`，于是 404/405/413/503 一路通吃；② `Recovery` 的 500（`include_detail`
  照旧决定是否带 detail）；③ 校验的 422，字段数组挪进 `errors` 扩展成员、单条时 msg 也进 `detail`；
  ④ **会拒绝的中间件自己**（CSRF 的 403、限流的 429）—— 这一处是「顺序不再决定形状」的关键。
- **完成判据已达成**：裸应用（不挂任何中间件）的 404 / 422 / 500 / 403 四类全部 `problem+json`；两种安装顺序
  （problem 在 CSRF 内侧 / 外侧）产出的 body **逐字节相同** —— `case_a_rejecting_middleware_owns_its_own_shape`
  就是这个对照。`case_rejections_escape_when_problem_is_inside` 已删除：它钉的正是这次拆掉的顺序依赖。
- **404 那条为什么特殊**：路由不匹配由管道 terminal（ `_not_found_terminal`）回答，而 terminal 是 `raises thin`
  —— 一次字符串拼接都干不了，更别说 `problem(...)`。它的 body 只能在**最外层中间件返回之后**由 dispatcher 补上
  （`nova.http.app_handler._ensure_problem_body`）。既然补在最外层之上，链内任何中间件都碰不到它 ⇒ 回退必须
  同时把这个形状标志交给 handler，这就是 `Nova.use_legacy_error_bodies()` 一次干两件事的原因。
- **热挂载那条「管道可以被绕过」依然成立，但不再适用于形状**：`mount_static(..., middleware=False)` 绕开的是
  中间件，它的 404 现在也带 problem body —— 生产端在链外，绕不过去。
- **退出的方式保留了**：`app.use_legacy_error_bodies()` ≈ 装 `LegacyErrorBodiesMiddleware` + 给 handler 下形状
  标志，错误回到 `{"status": N, "detail": ...}`。诚实边界写在
  [exception-handling.md](../exception-handling.md)：1.x 从来没有单一形状（recovery 是 `{"error":...}`、路由不匹配
  是空 body、校验是 `{"detail":[...]}`），所以「回退」给的是一个统一形状，不是逐字节还原。
- **handler 手写的响应体依然不会被改动**：`ProblemDetailsMiddleware` 保留下来专管这件事（职责从「开启」翻转为
  「改写」），并顺带新增「把已产出文档里的 `instance` 事后擦掉」（`nova.http.problem.strip_instance`）—— 默认值现在
  总带 `instance`，「关掉它」的含义因此从「不写」变成了「擦掉」。
- **原「现状」**（改之前）：错误体是一个端点一个端点长出来的 —— recovery 中间件给 `{"error": "..."}`、异常处理器给 `{"status": N, "detail": "..."}`、校验给 `{"detail": [...]}`、agent / A2A 挂载各有各的一次性写法。全是 JSON，互不相同；客户端想知道发生了什么，先得知道是哪条代码路径回的。详见 `src/nova/http/problem.mojo` 的模块 docstring。
- **已经做好的部分**：`nova.http.problem` 是唯一产出 RFC 9457（`application/problem+json`）的地方，`ProblemDetailsMiddleware` 能把上述任意形状收敛成同一份（含 `type` / `title` / `status` / `detail` / `instance` + 扩展成员）。**四类错误的收敛已在 1.x 实测**（2026-09-18，落地为 `tests/test_problem_details.mojo` 的三个用例）：problem 位于最外层时，404 / 422 / 500 / 403 全部产出 `problem+json`，422 的校验数组以 `errors` 扩展成员保留。顺带补一个此前没记录的事实：**路由不匹配的 404 默认 body 是空的**，只有改写后才带上 `detail` / `instance`。
- **opt-in 关不掉这条的硬理由（实测）**：中间件链按注册顺序从外往里执行，改写只对「内侧」的响应生效。CSRF 这类会自己拒绝的中间件若装在 problem 之外（更早 `add`），它的 403 直接向上返回，problem 根本不会执行 —— 此时该响应仍是 `{"error":"CSRF token missing or invalid"}`。所以「挂上中间件就统一」这句承诺在 1.x 不可能为真：它要求用户把 problem 摆在所有会拒绝的中间件之外，而这框架无法保证。**这才是只能靠改默认值收口的真正原因**（wire format 那条判定仍然成立，但它不是唯一的理由）。修正前 `docs/exception-handling.md` 写的是「所有 4xx/5xx 响应都会被重写」，已于 2026-09-18 改掉。另一个实测边界：`mount_static(..., middleware=False)` 的热挂载让响应绕开整条中间件链，它的 404 既不是 problem+json 也没有 body（`case_bypassing_mount_escapes_the_rewriter` 并置了默认挂载作对照）。**管道可以被主动绕过** ⇒ V2-01 的解必须是改生产端默认值，而不是在管道上再加一层。
- **为什么现在不能改**：默认错误体是 wire format。把它从「各处手写」换成 `problem+json`，等于要求所有依赖当前形状的客户端在同一版本里改解析。**这是行为变更，不是新功能**，因此只能随 2.0。
- **2.0 要做什么**：不挂中间件也默认产出 `problem+json`；中间件的角色从「开启」翻转为「改写/关闭」（例如承载 `type` 前缀、追加扩展成员、或对某条路由保留旧形状）。退出的方式要保留 —— 已经按旧形状写的客户端不能被强制改。
- **完成判据**：默认应用下，404（路由不匹配）、422（校验）、500（handler 抛异常）、401/403（中间件拒绝）四类响应都满足 `problem+json`，并且不再需要「先挂中间件」这个前置，`tests/test_problem_details.mojo` 才成立；进一步，收敛结果**不得依赖安装顺序** —— 今天顺序装错 403 就逃逸，这个前提在 2.0 必须消失（`case_rejections_escape_when_problem_is_inside` 届时应被删除或反转）。
- **想保留旧形状**：一句 `app.use_legacy_error_bodies()`，见 [docs/exception-handling.md](../exception-handling.md)；
  想让 handler 手写的 body 也统一，照旧挂 `ProblemDetailsMiddleware`（它的职责现在是「改写」，不是「开启」）。

### V2-02 未知方法打已存在路径回 405

✅ **已落地（2026-09-22）** —— **行为变更，不是 bug 修**（下面「为什么」那段仍然成立，这条攒到 2.0 才动是对的）。

- **改法**：trie 未命中后不再直接 `not_found(...)`，而是问一句「这条路径在别的动词下有没有 handler」（新增 `Router.allowed_methods`）—— 空 ⇒ 路径不存在 ⇒ `404`；非空 ⇒ `405` + `Allow`。这一问与请求级的那条 walk 共用同一个「静态优先、参数其次」的实现（抽出 `_match_path_from`，`_walk_from` 与 `allowed_methods` 都调它）：两个答案若各写一份，迟早会在某次 trie 改动后漂移 —— 而漂移的表现是「路由表说没有」与「客户端被 405 拦下」互相矛盾。
- **`Allow` 的三条口径**：① **两条车道都算** —— `app.raw_get` 注册的路径在 trie 里根本不存在，但对客户端是存在的，不问就漏（`RawRouter.methods_for` 反向扫键，只在 404 路径上跑）；② 同一动词只列一次；③ **顺序规范化**（`GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, TRACE`，其余按注册顺序接在后面）—— 顺序跟着注册走的话，有人把 `app.post` 挪到 `app.get` 上面就能改变线上每个 405 的一个头部，服务端毫无理由的变化。
- **洋葱路径（客户端真正走的那条）**：不能在 `serve()` 里提前 `return` 405 —— 中间件得先看一眼请求，CORS 预检就是靠这个。所以允许列表由分发层放进 `NovaRequest.state` 的 `nova.method-not-allowed` 槽，由管道收尾的 `_not_found_terminal` 取出来装到响应上（`Pipeline` 的核心是一个「只收请求」的函数，带不了参数，而请求自己的 state 袋正是为这种交接准备的）。无中间件时改的做法不同：405 照常走一次错误分发，于是 `add_exception_handler(405, ...)` 能接管它，problem 中间件也照样把它收成 problem+json。
- **完成判据已达成**：路径存在而方法不在 ⇒ `405` + `Allow`；路径不存在仍是 404 且**不带** `Allow`。README 已知缺口第 11 条从「误会」改写为行为表；`tests/test_router.mojo` 那两条 TDD 钉子与 `test_exception.mojo` 的洋葱层那条如期翻转 —— 它们在完成判据里本来就是「待改」而不是「待修」。变异验证：漏掉 raw 车道、去掉规范化排序、洋葱路径忘了交接 state，三处分别让对应的新用例转红。
- **一处顺带发现、本次未动**：Nova 没有隐式的 `HEAD → GET` 映射（`app.head` 是一次独立注册，与本次无关）。于是 GET-only 的路径挨 `HEAD` 现在是 `405` + `Allow: GET`（改之前是 404）—— 两次都「不满足」，但 RFC 9110 §9.3.2 期待二者同源。已在 CHANGELOG 与迁移指南写明；要不要做，是另一次的活。
- **原「现状」**（改之前）：`src/nova/routing/router.mojo` 的 `dispatch()` 在 trie 没命中时统一 `return not_found("Nova 404: Route not found -> ...")`。路径存在但方法不对、与路径根本不存在，落到同一个 404。
- **为什么不能直接当 bug 修**：状态码是行为。今天把 404 换成 405，正在按 404 分支处理的应用会立刻走错分支；下面 V2-01 落地后，这条还额外牵连错误体的默认形状。两条一起在 2.0 改，比拆开改两次便宜。
- **完成判据**：路径存在而方法不在 `Allow` 列表里 → `405` + `Allow` 头；路径不存在仍是 404。为此要先给 router 补一次「路径命中 / 方法不匹配」的区分。
- **已钉**（2026-09-20 落地，取代下面那条「未钉」）：仓库终于有对应断言了 —— `tests/test_router.mojo` 的两条（`test_method_mismatch_is_404_not_405`：五种方法打 GET-only 路径全 404、无 `Allow`、body 里不出现 `Method Not Allowed`；`test_missing_path_and_wrong_method_are_the_same_miss`：两种未命中在 `match()` 里同为 `None`）与 `tests/test_exception.mojo` 的 `test_unknown_method_on_known_path_is_404`（洋葱路径上的客户端视角）。钉的是**今日的 404**，不是期望的 405：变异验证把期望改成 `405` + `Allow` 后三条一起转红。**2.0 翻行为时要把这组用例连同 README 第 11 条一起改**，改它们是本条完成判据的一部分。
- **曾经的欠账**（2026-09-20 之前）：README 已知缺口第 11 条早就列了这一条，但**仓库里没有断言**（当时全仓只有 CORS 的 `Access-Control-Allow-*`），它是本清单里唯一「现状只写在文档里、没钉在测试里」的条目。上面那条把这个洞补上了，理由留在这里，是为了让下次翻这条的人知道「为什么非要有这组测试」。

### V2-03 `req.di` 不再是默认物化的 Python dict

✅ **2026-09-23 落地**（机制随 2.0，文档侧收尾随 2.1）。

- **已落地（两半，分两个版本出）**：
  - **机制（2.0，Breaking）**：`req.di` / `req.di_overrides` 从「`NovaRequest.__init__` 里无条件建成两个 Python dict」退化为**延迟物化** —— 初始化为 `None`，由 `req.di_ensure()` / `req.di_ensure_overrides()`（DI 中间件走 `req.di_install()`）在第一次真正取值时才建。不装 DI、不用 session / i18n 的应用，请求路径上零 Python 分配。这条随 2.0 出（属行为变更：把 `req.di` 当暂存字典用的 handler 会撞在 `None` 上）。
  - **文档（2.1，非破坏）**：`req.scope` 成为文档里的**第一选择** —— `docs/di.md` 开头就是两个袋子的对照表（什么时候碰 Python、什么时候建、典型用途），`req.di` 只留给「值本身就是 Python 对象」的那半边（DI 容器交出的 `sqlite3.Connection` 之类）；`scope` 的 `objs` 槽被写明是逃生口而不是第二个默认选择。`src/nova/core/scope.mojo` 的「This is additive」一节补上「自 2.0 起这个偏好是写下来的，不是暗示的」。
- **为什么拆成两半**：换默认容器（`req.di["x"]` → `req.scope.get_string("x")`）会改中间件 / handler 的写法，属破坏；但**让 dict 不再默认建**与**把 `scope` 写成首选**都不改任何调用点的编译结果 —— 前者是行为（谁付代价）、后者是文档。所以「候选」的那一半（换容器）**没有做，也不必做**：延迟物化已经把代价从「每个请求」降到「真正用 DI 的请求」，剩下的收益要靠改写法才能拿到，不值一个 MAJOR。
- **完成判据核对**：默认应用（不装 DI、不用 session、不用 i18n）在请求路径上一次 Python 都不碰 —— 由延迟物化达成，钉在 `tests/test_python_free_lane.mojo`；`serves_python()` 不再因为 DI 而为真 —— 见 [V2-10](#v2-10-默认路径零-python)。

### V2-04 `/docs` 与 `/openapi.json` 改为显式挂载

✅ **已落地（2026-09-22）** —— 默认值翻转同样是行为变更，处理方式与 V2-02 一致：出现在 Unreleased 的 Breaking 段，随下一个 MAJOR 出。

- **改法**：`Nova.auto_docs_enabled` 从 `True` 翻到 `False`，`run()` 不再无条件挂载；换来两道显式入口 —— `enable_openapi_docs()` 把挂载推迟到 `run()` 里绑定端口之前（文档快照因此覆盖**全部**路由，注册顺序影响不到结果），`mount_openapi_docs()` 就地挂载（快照只覆盖调用前注册的那些，`TestClient` 不跑 `run()`，所以测试用它）。`disable_openapi_docs()` 保留下来作开关的另一半：删掉它会让已经写了这句的应用编译不过，而留着它没有代价。
- **为什么值得翻**：① **路由表属于应用** —— 默认挂两条，等于「不是我写的路径出现在我的应用里」；关得掉不等于默认值对，默认值错的时候每个新应用都得先知道有这个坑。② **代价是真的** —— 这两条是普通路由，而 `python_free()` 的判据只要存在一个普通 handler 就为真，于是每个 served 应用仅因为一个调试页面就默认回退成「可能碰 Python」（H3 反应器据此决定是否取 GIL，见 [docs/http3.md](../http3.md)）；把这条解开，[V2-10](#v2-10-默认路径零-python) 少一个默认来源。
- **完成判据已达成**：默认应用不再出现这两条路由，而且这条结论是**走一遍 `run()` 的准备段**得出的 —— 新增 `_prepare_for_run()`（startup 钩子 → 开关 → handler）就是 `run()` 在绑定端口之前做的全部事情，测试驱动它而不是照着 `run()` 的正文重述一遍；开关默认关闭且两侧可翻；python 代价的方向在 `tests/test_python_free_lane.mojo` 末尾两个用例里两侧实测（默认 served 应用仍是纯的，显式开启后回到 Python-bound）。变异验证：把默认值翻回 `True`、`_prepare_for_run()` 无视开关、`enable_openapi_docs()` 改成空转 —— 三处分别让对应用例转红。
- **迁移**：见 [迁移指南](../migration-guide.md)「`/docs` 与 `/openapi.json` 要显式开启」。

### V2-05 `Accept-Language` 的宽容回退

⬜ **设计如此**，不进 2.0 —— 写在这里是为了让它**不再被当成待办**。

- **现状**：`nova.i18n` 中间件刻意偏离 RFC 4647：`zh-CN` 能落到 `zh`、`*` 不当通配符、`q=0` 仍然接受、只截一次到主语言子标签。标准过滤原语也有（`nova.http.negotiation.best_language_match`），但中间件没用它。
- **为什么是设计**：已有应用依赖这个回退；严格过滤会让 `zh-CN` 掉回默认 locale，那是**更差**的结果。偏离口径连同「两个函数**应当**不一致」的三组对照断言钉在 `tests/test_i18n_fallback.mojo`，行为表见 [docs/i18n.md](../i18n.md)「回退策略」。
- **如果 2.0 想收紧**：唯一稳妥的做法是给中间件加一个「严格模式」开关（加法，**1.x 就能做**），默认值不动。把默认值翻过来不在本文档的建议范围内。

### V2-06 限流的 `rate` 与 per-client 桶

✅ **已落地（2026-09-22）** —— 行为变更（两个方向都会变），随下一个 MAJOR 出，CHANGELOG 与迁移指南已登记。

- **改法**：请求路径从「1 秒窗口计数器」换成真正的令牌桶。令牌按纳秒记账（一个令牌 = `TOKEN_ONE`），每次请求先按「距上次记账 × `rate`」补桶、补到 `burst` 为止，再用一次 compare-exchange 花掉一个 —— 花不掉才回 429。**稳态放行速度 = `rate`，背靠背能过多少 = `burst`**：两个参数从此各管一件事，不再是「`burst` 才是每秒上限」。
- **规则 1 当时判对了方向，判错了大小**：补上 `rate` 让 `rate=100, burst=20` 的稳态从约 20/s 升到 100/s（突发仍是 20），而把 `rate` 调小的部署会更早收到 429 —— 两个方向都是行为变更，同样只能随 2.0 出。
- **per-client 分桶做成了显式开关**：`RateLimitMiddleware(per_client=True)`，默认仍是全进程一桶（旧行为）。key 取 `client_ip()`，所以在反代后面必须先 `set_trusted_proxies(...)`；桶放在固定 64 槽的表里（线性探测，无锁、不扩容），同时活跃的不同客户端超过槽位会有人被挤掉 —— 固定表的后果，不是 bug，精确按 API key / 租户的限流仍然要放 Redis。**没有做按请求头分桶**：中间件只看得见 `NovaRequest` 携带的那份头部白名单（`src/nova/core/request.mojo`），一个没被抓进来的头部会让所有客户端落进同一个桶，同时看起来是「配好了」——宁可不提供，也不提供一个会骗人的开关。
- **完成判据已达成**：调小 `rate`，稳态放行量跟着变小 —— `tests/test_middlewares.mojo` 的 `test_ratelimit_rate_sets_the_refill_speed` 直接驱动 `_take_token` 并**手工给时钟**（同一秒间隔下 rate=1 只给回一个令牌、rate=10 给回整桶），不靠 `sleep` 也不靠运气；per-client 的两侧（默认共用一个桶 / 打开后各自一桶）用 `X-Forwarded-For` + `set_trusted_proxies` 实测。变异验证：让 `rate` 重新不参与乘法、忽略 `per_client` 开关、无视开关一律分桶 —— 三处分别让对应用例转红。README 已知缺口第 9 条与 [docs/rate-limiting.md](../rate-limiting.md) 已按新行为改写。
- **顺带**：`Retry-After: 1` 现在是有依据的 —— 请求只在桶里不足一个令牌时被拒，而 `rate >= 1` 时一秒必然补回一个，所以「等 1 秒再来」永远够用。多 worker 每进程一份配额那条是进程模型的后果，出路在 [docs/worker.md](../worker.md)，与本条无关。
- **迁移**：见 [迁移指南](../migration-guide.md)「限流的 `rate` 开始参与判定」。

### V2-07 内存缓存不过期、不淘汰

✅ **已于 2026-09-20 收口** —— 判定规则第 3 条：文档说了、代码没做，属 1.x 缺陷修复。

- **曾经是什么**：`CacheEntry.is_expired()` 有实现但没有任何调用点，`max_entries` 也只存不用 —— 于是单进程下配的 `ttl_seconds` 只反映到 `Cache-Control: max-age`（客户端行为），服务端那份条目一直留到 `invalidate_*` / `clear()`。Redis 后端不受影响（`set()` 走带 EX 的 SET），所以同一份配置在**两个后端上的含义不一样** —— 这才是判定它该修的根据：`CacheConfig` 里那两个字段是写给两个后端共用的，实际却只有一个认账。
- **为什么不是 2.0**：[docs/cache.md](../cache.md) 早按「TTL 会过期」写下承诺，服务侧不成立是缺陷，不是冻结面。
- **落地**：三个 Python lambda 收这次的全部改动 —— `get` 判过期并顺手删、读也算「用过」（→ LRU 而不是 FIFO）、`set` 之后淘汰到 `max_entries`；`size()` / `keys()` 先 `purge_expired()` 再报数。新增 `ResponseCache.purge_expired()`，构造器多了带默认值的 `max_entries`（默认与 `CacheConfig` 一致，都是 1000；`0` = 不限制），旧调用点一句不改。
- **遗留的粒度实话（不是这次引入的）**：store 挂在 `sys` 上是进程级共享的，而上限跟着请求走 ⇒ 两个挂载配不同 `max_entries` 时生效的是最后一个写者的上限。另外 `CacheEntry` 至今没有调用点 —— 真正的条目是 store 里的 Python dict，这条类型名字容易误导，已在 `docs/cache.md` 的「边界」写明。
- **钉子**：`tests/test_response_cache.mojo` 新增 7 条（5 条直接打 `ResponseCache`，2 条走中间件端到端 —— 后者把 body 写成「handler 被调用了几次」的计数，所以「有没有真的重算」肉眼可见）。**7 组变异全部转红**，含把 LRU 退化成 FIFO（专门区分「最久未用」与「最先写入」）。

### V2-08 WSGI / ASGI 网关挂不上路由

✅ **已于 2026-09-20 收口** —— 缺的是加法，不是许可。

- **曾经是什么**：`nova.gateway.WSGIApp` / `ASGIApp` 已实现并有适配器级单测，但 `Nova` 只有七个按方法的注册入口，没有任意方法的 ⇒ 网关注册成 `app.get` 之后，POST / DELETE / 任何没名字的动词一律 404，而「只答 GET 的网关」不算网关。
- **一处误记也一并更正**：旧文档（含模块 docstring）还写着「`handle()` 要 request 的所有权，路由 handler 只有借用引用，所以编译失败」。实测不成立：编译不过的是 `gw.handle(req^)` 这种转移写法，`gw.handle(req)` 能编译能跑，`def(NovaRequest) raises -> Response` 也能注册。也就是说这一条从来不是缺口 —— 它是把「`^` 不能用于借用参数」误记成了签名问题。
- **落地**：`Router` 的 trie 里方法槽多了一个通配值 `ANY_METHOD`（`"*"`）：先按请求自己的方法走一遍，miss 了再退回通配，所以具体方法永远压住通配。`Nova.any()` / `RouterGroup.any()` 是入口（后者经 `include_router` 照常带前缀）。通配路由不进 `walk_routes()` ⇒ 不出现在生成的 OpenAPI 里。
- **钉子**：`tests/test_gateway_wsgi_asgi.mojo` 新增 6 条 —— WSGI 挂 `app.any` 后 GET/POST/DELETE/FROBNICATE 全部进应用（此前除 GET 全是 404）、ASGI 侧连请求体一起、具体方法盖住通配、通配下路径参数照常、`RouterGroup.any` 带前缀、通配不进 introspection。其中「回退前清空参数 dict」这条专门盯住半途写入的参数漏过来。**10 组变异全部转红**。

### V2-09 chunked 上行 / `Upgrade: h2c`

🟩 **不必等 2.0 —— 都是加法**。但 2026-09-20 实测之后，两条落在不同地方：一条已经不在缺口里，另一条不在本仓库。

- **`Upgrade: h2c`：已经通了（此前记错）**。起一个真实服务、裸 socket 发 `Connection: Upgrade, HTTP2-Settings` + `Upgrade: h2c` + `HTTP2-Settings`（空 SETTINGS 的 base64url），回的是 **`101 Switching Protocols`**，紧跟一个 HTTP/2 SETTINGS 帧；curl 不加 `--http2-prior-knowledge` 也在明文端口上说满了 HTTP/2（`HTTP/2 200`）。「两条入口只通一条半」这句因此不成立 —— README 那条已删。
    - **旧结论是怎么来的**（值得记一笔，免得有人照着它再判一次）：它出自 `tests/test_h2c.py` 里一个**格式错的探针**。`HTTP2-Settings` 按 RFC 7540 §3.2.1 必须是 SETTINGS 帧**去掉 9 字节帧头之后**的 payload 再 base64url；那条用例发的是**整个帧**，而「无法履行的升级必须忽略」是对端的义务，于是服务端回 `200`，用例就把 `200` 读成了「不支持」。同一台服务器上把 payload 换成合法的那条，立刻回 `101`。改后的用例两条都钉：合法 → `101` + 紧跟 SETTINGS 帧 + 原请求在 h2 stream 1 上回 `200`；畸形 → 仍是 `HTTP/1.1 200`（忽略而不是半做）。
    - **能力不在本仓库**：明文服务器是 `src/nova/http/server.mojo` 里对 `flare.http.HttpServer` 的一行转发，升级握手在上游（`flare/http/_unified_reactor_impl.mojo` 里 `101` 刷出之后迁到 h2 连接的那条路径）。钉子：`tests/test_wire_protocol.mojo` 的 `case_an_h2c_upgrade_is_answered_101` 与 `tests/test_h2c.py` 的上面两条 —— 上游哪天把它丢掉，这里会红。
- **chunked 上行：09-20 已在上游修掉（真缺口 → 已实现）**。此前的实测：chunked 上传 handler 拿到**空体**（`len=0`），剩下的分帧字节被当成下一个请求解析，紧跟一个 `400` 并关闭连接 —— 上游解析器把这一点明写在注释里（`flare/http/_server/parse.mojo`：「The server today does not decode chunked request bodies」，只把 chunked 当成「请求体为零」处理）。
    - **改在哪（不在本仓库）**：nova 的明文服务器是 `src/nova/http/server.mojo` 里对 `flare.http.HttpServer` 的一行转发，所以这一条只能修在上游 —— `flare/http/_server/parse_util.mojo` 新增 `_walk_chunked`：一个按帧走的分块 walker，**reactor 用它判「请求到齐了吗」、parser 用它取 body，两处共用同一份实现**（分成两份、彼此对「一帧在哪结束」看法不一致，正好是请求走私的原料）；`flare/http/_scan.mojo` 新增 `scan_transfer_encoding_chunked`（SIMD 找 `Transfer-Encoding:`，值侧按 token 匹配，`gzip, chunked` 也算）；`flare/http/_reactor/conn_handle.mojo` 里「请求是否到齐」的判定，对 chunked 请求从「数 `Content-Length` 个字节」改成「问这个 walker」；`_server/parse.mojo` 的两条解析路径（含 `skip_header_decode_for_short_requests` 那条不建 `HeaderMap` 的快路径）都按帧解码。**nova 随 flare 升级获得**（与之前 WS 丢帧那条同一条路：在 `../flare` 里 `mojo precompile src/flare/ -o flare.mojoc`，再把产物换进 nova 的 `.pixi/envs/default/lib/mojo/`）。
    - **行为边界**（写下来，免得有人照着旧印象再试一次）：`Content-Length` 与 chunked 同时出现仍按 RFC 9112 §6.3 **拒绝**（默认严格；放宽容错开关时以分块帧为准并删掉 CL）；分块帧没收齐 → **等**（收齐才分派，不再把短掉的 body 当好请求体服务）；帧畸形 → `400`；声明的尺寸超 `max_body_size` → `413`；trailer 字段只用来收尾、不暴露给 handler；每块数据之后必须是 CRLF（LF-only 不收，以免两个解析器对「下一个 size 行从哪开始」看法不一）。
    - **剩下的半条 —— 2026-09-28 结算（V2-09 到此两半全清）**：同一份实测里的第 ② 条，`Content-Length` 承诺的上行没发完时「既不报错也不回 `4xx`，一直等到空闲计时器把连接收掉 —— 连接是被占住，不是被拒绝」，此前仍写在 README 第 8 条。它和 chunked 是两件事：chunked 已有明确的帧约定，这条当时没有。
        - **修在 flare 0.3.1**（nova 依赖收紧到 `>=0.3.1,<0.4`），两处根因：一是 body 等待阶段挂的是**空闲**计时器而不是 `read_body_timeout_ms` —— 五个 reader 里只有 cancellable / view 传了参数，`on_readable` 与 `on_readable_static` 漏传，而 nova 命中的正是漏的那个，于是实际窗口 = `idle_timeout_ms` = **120 秒**；二是计时器到期一律硬拆连接，一个字节都不写。
        - **新行为**：等过期（nova 显式写 30 s）⇒ 回 `408 Request Timeout` + `Connection: close`。判定比想象的窄：`body_total` 每请求末重置为 `-1`，所以「等请求头」与「keep-alive 停放」都读作「没有在等体」，依旧静默关闭 —— 还没被提出的请求，谈不上超时。
        - **一段值得留下的过程**：第一版实现多写了一条 `headers_end >= 0` 的相位锁。它其实不可观测 —— 删掉之后 7 个用例一条都没察觉，故意去掉 `body_total` 的那次重置也纹丝不动。于是删了它，把**真正起作用**的不变式（`body_total == -1`）写进注释。两个条件描述同一个状态，就是它们往后各走各路的开始；而这里的教训是另一条：**写不出能让它转红的变异，就该怀疑它根本没在起作用**。
        - **钉子**：nova 侧 `tests/test_wire_protocol.mojo` 的 `case_a_stalled_body_is_answered_408` 连同反面对照 `case_a_kept_promise_is_served_not_refused`（此前钉的是「答复为空」，本次翻向），以及上游 `../flare/tests/test_body_timeout_408.mojo`（7 例：CL 未兑现 / chunked 未收尾 ⇒ 408；body 齐、慢但齐 ⇒ 200；等头部、keep-alive 停放、上一请求是大 body 之后停住 ⇒ 必须无声）。
        - ⚠️ **「最后两条反向用例至今没有敏感变异」—— 这句话是错的，记下它的当天就被推翻**：当时三处变异都没逼红它们，我给的解释是「它们守的是不变量」。真相是探针在空转：那两条先用 `_read_until_eof`，也就是一直读到服务端挂断，再往一条已经没人听的连接上写字，答复当然是空的、且无论如何都是空的。
        - **修好之后，三条反向用例各有一条能杀死它的变异**：等头部、以及大 body 之后等头部，都在「任何 deadline 到期都回答」的变异下转红；后者还**单独**转红于「忘了把 `body_total` 归位」（`conn_handle.mojo:593`）—— 上次改的是 714/1059，都不在这条 path 上，所以当时的结论是假的。停放那条改成**停到 idle 过期为止**（原来要求「事后仍能复用」，可诚实的行为本来就是关掉连接），现在同样转红。
        - **换来的一条教训**：变异逼不红，先怀疑探针根本没走到它以为的那个场景 —— 尤其当 helper 的名字里有 `read_until_eof`。「没有等到答复」和「没有人可以答复」在客户端看起来一模一样。
        - nova 侧同日补 `case_a_parked_keepalive_is_not_answered`（等到 `_impatient_server` 的 idle 过期，答复必须只有 FIN）。它在 nova 侧**没有便宜的敏感变异** —— 判定住在 flare 里，nova 能改的只有传下去的数值；这是配置组合下的回归哨兵，不是活钉子，同构场景的敏感性由上游那条用例证明。这条也如实写明。
    - **钉子**：`tests/test_wire_protocol.mojo` 的 `case_a_chunked_request_body_is_decoded`（此前钉的是「不解码」，09-20 翻转）与上游 `../flare/tests/test_chunked_request.mojo`（25 条：解码正确性、内含 CRLF 的二进制 body、trailer、chunk-ext、严格/宽容两组组合、walker 的返回码契约，以及 4 条对着真 fork 服务的端到端 —— 分块分两次发、分块之后 keep-alive 上的下一个请求、畸形帧回 400、超限回 413）。**变异验证**：关掉解析层的判定 ⇒ 单测红；关掉连接层的帧判定 ⇒ 端到端那条红（分两次发的请求被当成零体 + 紧随 400）；nova 侧把期望改回空体 ⇒ 失败信息当场给出真实字节 `[hello]`。
### V2-10 默认路径零 Python

✅ **2026-09-23 落地**（判据从「推断」改成「声明」—— 这是本条真正的设计决定）。

- **先说清楚为什么它是个设计题而不是体力活**：剩下的两处（`http/streaming`、`build_scope_dict`）都不是「默认路径」上的 —— `build_scope_dict` 只有**装了 DI 的请求**才跑，`http/streaming` 的 Python `queue` / `threading` 只有**用了 SSE** 才碰。所以「默认路径零 Python」真正卡住的不是这两处，而是 `serves_python()` 这条**判据本身**：它只要看见一个普通 handler 就回答 True，于是一个只有一条 `GET /ping` 的应用也被判成「可能碰 Python」，H3 反应器为它白取一次 GIL。而这个判据没法靠"更聪明地推断"变准 —— handler 是随手写的闭包，编译器看不进去，**唯一知道它碰不碰 Python 的人是写它的人**。
- **落地的设计**：**纯度靠声明，不靠推断**。`app.get/post/put/delete/patch/options/head/any(..., python_free=True)` 是作者的一句承诺 —— 这条路由（以及请求到它之前经过的那条路）不碰 CPython。判据随之改成两条：
  - `serves_python()`（应用级）= **装了中间件 / before-after hook / 静态挂载 / 自定义异常处理器**，或**存在没做承诺的普通路由**。所以一个「普通路由全部声明纯」的应用现在是 `False` —— 改之前这不可能（除非整个应用只有 raw 路由）。
  - `python_free(method, url)`（每请求）= raw 命中；或**该路由声明了纯、且应用没装上面那四类部件**（它们不管命中哪条路由都会跑，承诺管不到它们）。
- **为什么那四类要让承诺作废**：中间件与 hook 是每请求都跑的任意闭包，承诺只覆盖了 handler，覆盖不到它们；静态挂载与异常处理器同理（后者只在出错时跑，但反应器是**处理之前**问的，答不出来就得保守）。
- **没有做的两处（诚实边界）**：`build_scope_dict` 与 `http/streaming` 照旧 —— 前者是 DI 的代价（不装 DI 的应用一次都不跑），后者是 SSE 的代价（不用 SSE 就碰不到）。要清掉它们得先把 Python `queue` / `threading` 换成 Mojo 的等价物，而 Mojo 1.0 没有 `std.threading` / `std.sync`，那是要自己写锁的活，不是这条的收益所在。
- **测试**：`tests/test_python_free_lane.mojo` 7 → 10 例（声明即纯 / 掺一条未声明的就把应用拉回 Python-bound 而声明过的那条仍然纯 / 挂一个 hook 则承诺作废）。**变异**（`add_route` 无视 `python_free`）精准转红。

### V2-11 删除 1.x 累积的 deprecated 面

✅ **已于 2026-09-22 结算** —— 盘点结果是「零」。这一条的产出不是「删了什么」，而是**账本与门禁**：在此之前，「记账」只是一条靠人记得执行的约定。

- **约定（不变）**：凡在某个版本里被标记 deprecated 的导出、形参、默认值、行为警钟，**下一个 MAJOR 一律删除**，不留双跑实现。
- **记账方式（09-22 补硬）**：过去要求「同时满足 CHANGELOG 的 Deprecated 区可见 + 本清单一行」，这两点都对，但**机器一眼都看不出来** —— 源码侧没有可 grep 的形态，于是漏写任一边时没有任何东西会红，「漏电」只能靠下一个读到这里的人发现。现在三者合成一条链，每处 deprecation 必须同时满足：
  1. 源码 docstring 一行 `@deprecated <符号>: <理由>`（① 的可 grep 形态）；
  2. CHANGELOG 的 `### Deprecated` 区有一条（让按 1.x 版本号搜索的人搜得到）；
  3. 本节末尾的账本表有一行，写明**哪个 MAJOR 删除**。

  三者缺一 ⇒ `pixi run gate-deprecation`（`scripts/deprecation_ledger_gate.sh`）红。反向也查：账本里记着的符号若源码里已无标记（删掉了、或标记被摘了）同样红 —— 账本只装**还活着**的待删清单，不是历史摘要。
- **盘点结果（09-22）**：`src/` 全目录（含非 `.mojo` 文件）大小写不敏感搜 `deprecat` **0 处**；CHANGELOG 至今没有 Deprecated 区。于是本节从今天起带着一张**空账本**运行 —— 空是可以接受的，糊涂不是。
- **一处被怀疑的对象已排除**：`TemplateResponse.jinja2()` / `jinja2_string()` 曾被当作「jinja2 legacy 通道」留待 2.0 评估删除（见 `docs/plans/v2-release-scope.md` 的 V2-11 行）。实测不是：它们是模块 docstring 里明写的**第二门可选模板引擎**（要就装 `jinja2`，没装时给带安装指令的具名错误），与 flare 原生 `Template` 是**并存**关系而不是取代 —— 它不替任何人兜底，删它等于删掉一门用户可能正在用的方言。**判定：不属于 deprecated 面**，手上也没有第二条待评估对象。
- **第一条入账**：预计由 [V2-04](#v2-04-docs-与-openapijson-改为显式挂载) 产生 —— 默认值翻转后 `Nova.disable_openapi_docs()` 失去含义，届时按上面的三处一起记（`3.0` 删除，因为它是在 2.0 这一轮被标记的，用户应当先拿到一整个周期的标记）。

<!-- deprecation-ledger:start -->
| 符号 | 标注日期 | 删除版本 | 理由 | 源码标记 |
| --- | --- | --- | --- | --- |
<!-- deprecation-ledger:end -->

### V2-12 传递 Python 依赖可选化

✅ **已收口（2026-09-20）** —— 两半（`src/` 侧的缺失提示闸门 + packaging 侧降为可选约束）都已落地，判完之后它确实从「待办」出去了，下面留的是做过了什么、以及历史为什么是反的。

- **2026-09-20 核实：原来那句现状有一半是过期的**。真正被打包配置硬声明的只有两个 —— `jinja2` 与 `bcrypt`（见 `src/recipe.yaml` 的 `run`）；psycopg2 / mysql.connector **从来没有出现在任何依赖声明里**，它们一直是「用到才 import + 文档让你自己 `pip install`」，即早就已是 extras，只是没人把它写出来过 —— PG / MySQL 两个后端的模块 docstring 里各自写着安装命令，却没有一处清单承认它们是可选的。所以本条剩下的 packaging 活儿收敛成一句：**把 `jinja2` / `bcrypt` 从 recipe 的硬依赖里摘出来。**
- **同一天先落地的一半（`src/` 侧，非 2.0 的加法）**：新增 `src/nova/core/optional_deps.mojo` 的 `require_python_module()` —— 所有延迟 import 的点统一走它，缺失时抛的是「缺什么 / 它负责什么 / 怎么装」三段式，而不是 Python 原生 `ModuleNotFoundError`（后者在 HTTP 上就是一个认不出原因的 500）。已接入五个入口：`template.mojo` 的 jinja2 两条、`hash.mojo` 的 legacy `bcrypt`、`orm/postgres.mojo` 与 `orm/pool.mojo` 的 `psycopg2(.pool)`、`orm/mysql.mojo` 的 `mysql.connector`。**只换错误信息，不换判定** —— 装了的照旧工作，没装的仍旧在调用它的那一行失败。有了它，下面那个打包决策才敢做：**下游少拿两个包时，得到的是一句指令而不是一个 500**。钉子：`tests/test_optional_deps.mojo`（`run_tests.sh` 第 105 段，3 例；三轮变异分别把「少了安装提示」「命中时返回错模块」「不捕获异常」三种改坏各自致死）。
- **packaging 那一半同批也做完了**（2026-09-20）：`src/recipe.yaml` 里的 `jinja2` / `bcrypt` 从 `run` 依赖**降为 `run_constraints`** —— conda 的 extras 语义：**不自动安装**，但消费者自己装了之后，解算器按区间约束（两界都留着：`bcrypt >=5.0.0,<6` / `jinja2 >=3.1.6,<4`）。注意历史是反的：**0.13.1 正是为了避免「干净环境 import 失败 → 500」把它们补成 `run` 依赖**（见 `docs/release.md` 的 0.13.1 段）。现在敢反过来，唯一的理由是上面那道闸门让「缺包」等于一句安装指令，不再是一个认不出原因的 500。**回滚路径就地写在 recipe 的注释里**（把那两行搬回 `run:` 即可，不用动任何源码）—— 将来谁被这条咬到，那就是最省事的撤回办法。
- **那个没覆盖的角同批也补上了**：异步 ORM 原先是往 worker 线程里 `Python.evaluate` 一段含 `import asyncpg` 的源码串，缺失时的报错死在线程里、调用方看不到。现在在**起线程之前**、于调用线程先 `require_python_module("asyncpg", …)` 断定一次（`src/nova/orm/async_engine.mojo` 的 `postgresql://` 分支），代价只是一次命中缓存的 import。「用到才 import」的点至此全部走同一道闸。**这一处没有新断言**：dev env 自带 asyncpg 0.31.0，缺失情形在本环境里复现不了；它的正确性靠「同一个 helper 已被 `tests/test_optional_deps.mojo` 钉住」加上 sqlite 侧的回归（`test_async_orm_sqlite.mojo` 全绿）兜着。
- **判定**：取 packaging 那一侧。把 psycopg2 / mysql.connector / jinja2 / bcrypt 变成 extras（optional dependency）**不改变任何一个 API 的形状** —— 装全量的人什么都不用改，只装核心的人得到「装完能跑」。按本清单自己的判定规则，这属于加法，压根不该占 2.0 的位置，所以本条**不进 2.0**，也不作为待办留在这里。
- **什么时候它会回来**：只有等 PG / MySQL 真有原生 Mojo 驱动、需要换掉后端实现并弃用旧参数名的那天，它才重新是 2.0 的形状变更 —— 届时按 [V2-11](#v2-11-删除-1x-累积的-deprecated-面) 的记账方式新登一条（CHANGELOG Deprecated 区 + 本清单一行「2.0 删除」），而不是复活本条。
- **做完之后什么变了**（给下次翻这条的人）：① 缺失的 Python 包有了可读的错误（`nova.core.optional_deps`）；② `src/recipe.yaml` 里那两行现在在 `run_constraints:` 下（**字段名是复数** —— rattler-build 0.21 报 `invalid field run_constraints`，别凭记忆写）；③ 想回到「替用户装好」只需把那两行搬回 `run:`。`src/` 的形状自始至终没动过 —— 它本来就不在这个本该属于 packaging 的活儿里。

### V2-13 A2A 的 task 存储不再是 Python dict

✅ **2026-09-22 落地**（🟥 2.0 必做，随 MAJOR 出）。

- **现状**：`A2AAgent.tasks` 是一个 Python dict，`mount()` 把它**按引用**交给 HTTP 层；`_a2a_complete()` 就地往 task 的 `history` / `artifacts` 里 append，`A2AAgent.get_task()` 又把它当作 dict 往外发。存储与序列化是同一个对象：既是编译时看不出的共享可变状态，也决定了 `get_task()` 的返回形状。
- **为什么必须等 2.0**：把 task 换成 Mojo 结构只有两条路 —— ① 保留共享引用，那就得先有一个进程级的「盒装表」（正是今天 sys 槽里那个 Python dict 替我们做的事）；② 快照式传递，于是 HTTP 层新建的 task 对 `A2AAgent` 不可见，反过来也一样。**两条路径都改变了调用方看到的东西**，而 `get_task()` 的返回值本身就是公有面的一部分。这是行为变更。
- **不属于这一条的部分（可以且已经在 1.x 做）**：纯 wire 构造 —— 请求作用域的响应与 SSE frame（`{"type":"task:status",...}` 之类）本来就是从零拼出来的，与存储无关。这部分按 [V2-10](#v2-10-默认路径零-python) 的同款判定处理：换掉容器本身不影响「谁看得到这份数据」。已照此换掉两处：`nova/mcp/oauth.mojo` 的三条响应，以及 `nova/a2a/http.mojo` 的 `POST /tasks` 回复与四个 SSE frame —— 均从 Python dict 换成 `json.Value`。
- **换容器的实测代价（本次量过，2.0 迁移要带着）**：`dumps(Value)` 与 Python `json.dumps` **并非逐字节相同**，但差异只有两处且都属于 JSON 语义等价 —— ① 分隔符去空白；② 非 ASCII 按 UTF-8 直出（Python 默认 `ensure_ascii=True`）。**转义策略本身逐字符一致**（引号、反斜杠、换行、制表、U+0000–U+001F 的 `\u00XX` 均 round-trip 验证通过），因此 JSON 解析器读到的文档不变。真正能观察到差别的是**把响应体当字符串用**的做法 —— 仓库里 `tests/test_a2a_http.mojo` 就有一条这样的断言，已改为解析后比较。⇒ 本次判定：**计为破坏性变更**（HTTP 响应体的字节是客户端可直接观测的面，1.0 起只允许在 MAJOR 上改），已登记进 CHANGELOG 与[迁移指南](../../migration-guide.md)。**若 2.0 想让 wire 字节原地不动，就必须自行复现 Python 的分隔符与 `ensure_ascii`**；本轮的判断是不必 —— 两者是同一份 JSON 文档，而紧凑输出顺带让响应体更小。
- **已落地（2026-09-22）**：task 收成了 Mojo struct —— `history` / `messages` / `artifacts` 是它的 `List[Value]` 字段；存储从 sys 槽里的 Python dict 换成 `TaskTable`（`unsafe_alloc` 的堆单元，拷贝共享同一个单元，进程期内不释放 —— 照 `nova.agent.state_cell` / metrics 注册表 的先例）；`get_task()` 返回 `Task`，`list_tasks()` 返回 `List[Task]`。
  - **返回的是副本，而不是当初设想的只读视图**：一个任务带着三个 `List[Value]`，做成视图等于又造一份「看起来像值、其实是共享状态」的东西 —— 正是本条要拆掉的那件事。所以 `Task` 是 `Copyable` 而**不是** `ImplicitlyCopyable`：要第二份就得写 `.copy()`，`get_task()` 交出来的这份改了不影响存着的那份。
  - **共享引用语义保住了**：当初判定的两条路（共享 / 快照）走的是共享那条 —— `mount()` 交给 HTTP 层的是单元的地址（一个 Python int），HTTP 层按地址重建表，于是请求建的 task 对 `list_tasks()` 依然可见。代价就是这一个句柄：`nova.a2a.http` 现在 import `nova.a2a.types`（函数级 import 仍在 types 一侧，无模块级环）。
  - **技能 handler 那一处**：它拿到的 task dict 现在也是渲染出来的副本，而契约允许它挑的那个 `status` 由 `execute_skill` 读回（`input-required` 之类自设状态照旧不被 `completed` 覆盖）。此前它是「就地改存储里那个 dict」，行为一致，来源不同。
- **wire 侧跟着一起换了**：task 详情（`GET /tasks/{id}`）与 SSE 帧改由同一个渲染器 `Task.to_value()` 产出 —— 新增的 `messages` 成员（对话轮次）现在**一律带上**，此前只有 HTTP 层建的 task 有它。上面「换容器的实测代价」那节的两处字节差异，因此从 `POST /tasks` 的回复扩展到 task 详情与 SSE 帧；判定不变（语义等价，计为破坏性）。`to_py()` / `to_status_py()` 也改走 JSON 渲染，监听器看到的 dict 与服务的文档不可能漂移。
- **完成判据核对**：这条流程上不再有「为了兼容旧 getter 而保留」的 Python 容器 —— `A2AAgent.tasks` 是 Mojo 表，`get_task()` 返回 `Task`；迁移对照在[迁移指南](../../migration-guide.md) 里有一整条（字段对照表 + 三处边界）。Python `json.dumps` 在这条路上只剩 card 一处。
- **测试**：`tests/test_a2a.mojo` 21/21（新增 `test_task_store_is_mojo`：agent 的拷贝共享一张表 / `get_task()` 是副本 / 监听器看到的 dict 与服务的文档同源），`tests/test_a2a_http.mojo` 补「请求建的 task 出现在 agent 的存储里」。变异两处（mount 发一张新表 / 不读回 handler 写的 status）各自精准转红。

### V2-14 graphql resolver 的返回值契约

✅ **2026-09-22 落地**（🟥 2.0 必做 —— 整份清单里唯一一条「先得改用户的代码」才能动的）。

- **已落地（2026-09-22）**：resolver 的返回契约写进了签名与文档 —— **返回该字段的数据，形式是 JSON 文档的字符串**（`'{"name": "ada"}'` / `'[1, 2]'` / `'42'` / `None` 表示 null）。执行器 `loads` 一次把它变成值，于是 `data` 从一开始就是 `json.Value`，过滤（`_filter_value` / `_filter_item` / `_resolve_layer_batch` 都改成 Value 版）与组包（`execute_document()` 返回信封的 Value）全程不碰 Python 序列化器 —— 当初实测「成功信封慢 23%」的那次跨界往返没有了，因为**跨界的那一半（resolver data）已经不在 Python 侧**。
  - **旧写法仍然支持**：返回 dict / list / 标量会经 Python `json.dumps` 转换，结果一致但慢；一个不是 JSON 文档的字符串就是它自身的字符串值（`return "Ada Lovelace"` —— 1.x 里 scalar resolver 就是这个写法）。所以「先得改用户的代码」是**可选**的：想走快路径才改。
  - **唯一必然的跨界往返**：嵌套的类型级 resolver 与批量装载器是 Python callable，`source_value` 与 loader 的 key 仍以 Python 对象的形式交给它们。这一处改不掉（除非 resolver 本身换成 Mojo），文档里写明了。
- **errors 元素的形状一并统一了**：现在每个元素都是 `{"message": ...}` 对象，字段级失败另带 `path`（`{"message": "Resolver error for field: boom", "path": ["boom"]}`）；此前 schema 路径给裸字符串、http 级 400 给对象、SSE error 帧又是对象，而 `docs/graphql_http.md` 把字符串那一种写成了示例 —— 三种形状各自有人读，所以这条是 wire 变更，随 MAJOR 出。文档示例已改成对象。
- **顺带**：响应体现由 `dumps(Value)` 渲染（紧凑分隔符）；`execute()` / `execute_operation()` 变成 `execute_document()` 上面的 Python dict 适配器。
- **完成判据核对**：resolver 的返回类型写在 `query()` / `mutation()` / `resolver()` 的签名文档与 `docs/graphql_http.md` 上；默认路径不再需要 resolver 返回一个 dict —— 返回 JSON 字符串就能出正确结果（`tests/test_graphql.mojo` 的 `test_resolver_returns_json_string` 钉的就是它）。
- **测试**：`tests/test_graphql.mojo` 40 → 43（String 契约 / 错误对象 / `execute_document`），`tests/test_graphql_http.mojo` 的字节级断言改成解析后比较。变异两处（不接受 String 返回值 / 错误回到裸字符串）各自精准转红。

- **现状**：resolver 是用户注册的 Python callable（`register_query(...)` 接 `PythonObject`），返回值可以是任意 Python 对象；`_filter_data()` 按 dict 语义从里面挑字段，`QueryResult.data` 与 `errors[*]` 也随之都是 dict。也就是说，**graphql 里 dict 当 JSON 容器这件事，源头不在 nova 这一侧**。
- **为什么必须等 2.0**：要让 `data` 变成 `json.Value` 或 struct，得先规定 resolver 能返回什么。任何「现在开始只允许 String / Value / 实现 `Serializable` 的 struct」的说法，都会一次打破现有用户的 resolver —— 而且是编译期不一定报错、运行期才开始不认的那种破法。
- **这一条里可以提前的部分（实测后重划的界，本次已做了一半）**：原话是「envelope 与 errors 元素能在 1.x 脱离 Python dict」。这个判断只对一半：
  - **`errors` 元素的形状并不固定**，这是原描述里的一处错：schema 路径（未知字段、字段 resolver 抛错、订阅校验）append 进去的是**裸字符串**，只有 http 级的三个 400（`_gql_error`）才是 `{"message": ...}` 对象，SSE 的 error 帧又是对象，三者互不一致。而 `docs/graphql_http.md` 恰恰把**字符串**那一种写进了示例并标注「与 GraphQL 规范一致」，所以这不是「文档承诺而实现没做到」，反过来 —— 想改成规范要求的 `{message}` 对象是 wire 变更（见下面 2.0 要做什么）。
  - **换成 Value 划算的只有不带 resolver data 的信封**。实测（n=3000）：错误信封 Python dict+dumps 35µs → Value+dumps **4µs（快 8.8×）**；但成功信封若保留 Python 侧的 resolver data，就得走「Python dumps → Mojo loads → set → dumps」，48µs → **59µs（慢 23%）**。所以本次只换了 `_gql_error`（三个 http 级 400：`Empty request body` / `Invalid JSON body` / `Missing 'query' field`）；带 `data` 的 `result` 与订阅失败信封留在 Python，等 2.0 —— 届时 data 从一开始就是 Value，没有跨界往返。
  - **1.x 这一侧已清零**：全仓「纯 wire 却用 Python dict 拼出来」的构造点都改完了 —— 最后一处是
    `routing/versioning.mojo` 的 406 信封（该 helper 未从 `nova.routing` 导出、目前也无调用方）。
    凡是夹带 `data` 的都要跨 Python 边界，一律留到 2.0。
- **2.0 要做什么**：给 resolver 签名一个显式契约（返回 `String` / `Value` / struct 三者之一，不再接受「任意 Python 对象」），`_filter_data()` 按 JSON 语义取字段，`data` 直接进 Value。**顺带一并收拾 errors 元素的形状**：把「schema 路径给裸字符串、http 级给 `{message}` 对象、SSE 的 error 帧又是对象」统一到规范要求的 `{message, path, extensions}`（连同 `docs/graphql_http.md` 那份写了字符串的示例）—— 顺手解释为什么 1.x 先动不了：三种形状各自有人读。
- **完成判据**：resolver 的返回类型写在签名与文档上；默认路径不再需要 resolver 返回一个 dict 才能出正确结果。

### V2-15 安全默认值的翻转

✅ **2026-09-23 落地**（四个开关都已就位；翻的是默认值，属行为 —— 随 MAJOR 出）。

- **已落地**：四条默认值同时翻转，退出开关留在原地（角色从「开启」变「关闭」）：

  | 默认值 | 翻转后 | 退出开关 | 翻转的代价 |
  | --- | --- | --- | --- |
  | `SessionMiddleware.secure` | `True` | `secure=False` | 纯 HTTP 的开发环境收不到会话 cookie（`localhost` 上表现为登录不上） |
  | `SecurityHeadersConfig.production()` 的 CSP | `DEFAULT_CSP` | `csp=""`（或传自己的策略） | 内联脚本与 CDN 资源被挡掉 |
  | `CsrfConfig.constant_time` | `True` | `constant_time = False` | 无（两种比较对每个输入给出同样答案，改的只是耗时） |
  | `jwt_verify` / `jwt_verify_json` 的 `verify_nbf` | `True` | `verify_nbf=False` | 「明天才生效」的 token 今天不再被接受 |

  `DEFAULT_CSP` = `default-src \'self\'; object-src \'none\'; base-uri \'self\'; frame-ancestors \'self\'` —— 能不加应用知识就下发的最严策略：`default-src \'self\'` 覆盖 `script-src`（所以内联脚本与 CDN 资源会停），另外三条堵的是没有应用会依赖的洞（插件、`<base>` 劫持、被嵌套）。**只有 `production()` 预设带默认 CSP**：`SecurityHeadersConfig()` 与 `permissive()` 仍然空着。
- **钉子搬家**：`tests/test_known_gaps.mojo` 里 CSP / `secure` / `nbf` 三条钉子按本文件的规矩删掉（BRPOP 那条是 [V2-17](#v2-17-任务队列没有-ack)，留着），事实搬进 `tests/test_security.mojo`（`test_sh_production_ships_a_csp_by_default`、`test_csrf_compares_in_constant_time_by_default`）、`tests/test_session.mojo`（第 10 组：cookie 带 `Secure`，`secure=False` 摘掉）与 `tests/test_jwt.mojo`（`test_nbf_is_enforced_by_default`）；四个开关本身留在 `_flipped_defaults_have_opt_outs` 里，现在钉的是「退得回去」。**三组变异各自精准转红**（CSP 与常量时间翻回旧值 → 安全测试 2 红；`secure` 翻回 False → 会话测试红；`verify_nbf` 翻回 False → jwt 测试红）。

这一组是同一件事的四份：会话 cookie 的 `Secure`、`Content-Security-Policy`、CSRF token 的常量时间比较、JWT 的 `nbf` 校验。四条今天**都能开**，只是默认不开；默认打开会改掉「什么都不配的应用」的行为，所以攒到一起等 MAJOR。

- **`SessionMiddleware` 的 `secure` 默认 False**：`HttpOnly` 与 `SameSite=Lax` 都默认开，只有 `secure` 是例外（`src/nova/session/middleware.mojo`）。翻转后纯 HTTP 的开发环境不再下发会话 cookie —— 浏览器不回传，`localhost` 上表现为「登录不上」。
- **安全头的 CSP 默认空**：`SecurityHeadersConfig.production()` 设 HSTS 但不碰 `content_security_policy`（默认 `""`，`src/nova/middlewares/configs.mojo`）。HSTS 能默认开是因为它不会弄坏已经能跑的页面，CSP 会 —— 一条稍微不对的策略就能让内联脚本与 CDN 资源整体失效。
- **CSRF token 比较非常量时间**：`src/nova/security/csrf.mojo` 用 `cookie_token == header_token`，耗时取决于第一个不同字节的位置，能测响应时间的一方可以逐字节把 token 试出来。JWT 的**签名**比较已经是常量时间（逐字节 XOR 累加），只有这里不是。
- **`jwt_verify` 不校验 `nbf`**：只校验 `exp`，所以一个「明天才生效」的 token 今天就被接受（`src/nova/security/jwt.mojo`）。

- **为什么不是 1.x 的缺陷修复**：判定规则第 3 条（文档承诺了而实现没做到）不适用 —— 四条都没有承诺过。剩下的类别是「默认开关」，而本清单开头那张表把默认开关明确列为冻在 MAJOR 的行为。分开看每条都像可以直接改对的，合起来是「默认值翻转」这一类，因此一次 MAJOR 说清四条怎么迁，比四条 MINOR 各震一次便宜。
- **已经做好的部分**：四个开关都是纯加法，旧调用点一句不改，默认值与改动前完全一致 —— `SessionMiddleware(secure=True)`、`SecurityHeadersConfig.production(csp=...)`、`CsrfConfig.constant_time`、`jwt_verify(..., verify_nbf=True)`（同 `jwt_verify_json`）。
- **2.0 要做什么**：四条默认翻转，并给每条留退出开关 —— 今天这些开关的角色从「开启」变成「关闭」。
- **完成判据**：默认应用下会话 cookie 带 `Secure`、`production()` 下发 CSP、CSRF 走常量时间比较、`jwt_verify` 拒绝未来的 `nbf`；`tests/test_known_gaps.mojo` 里对应的四条钉子变红（它们写着「修好了就删掉这条」）。
- **现在怎么规避**：四个开关，见上。


### V2-16 挂载的静态目录拿不到 `If-Modified-Since`

✅ **已于 2026-09-20 收口** —— 判定规则第 3 条：文档承诺了而实现没做到，属 1.x 缺陷修复。

- **曾经是什么**：`StaticFiles.serve` 的形参里就有日期轴，直接调用它、传一个未来的 `If-Modified-Since`，回 `304`；但同一个请求走 `app.mount_static` 时回 `200`。原因不在路由：洋葱核心（`src/nova/core/middleware.mojo`）确实把 `req.header("If-Modified-Since")` 传了下去，只是这个头不在 `src/nova/core/request.mojo` 的抓取清单里 —— 清单里有 `If-None-Match` 与 `Range`，两处注释写的正是「静态挂载处在洋葱核心时读回」，唯独漏了这一个，于是 `req.header()` 拿到空串。
- **这一半一直没动**：日期轴本身是完整的（`nova.http.negotiation.unmodified_since`，连同三种 ETag 校验器的优先级）；挂载路径上 `If-None-Match` 那条轴始终是通的。
- **后果（已消除）**：挂载目录下的条件请求只有 ETag 生效，日期轴形同虚设 —— 每次都回全量正文。而 `docs/static-files.md` 的「条件请求」一节早把挂载之后的 `GET /static/app.js` 带 `If-Modified-Since` 回 `304` 写成了示例：承诺在那儿，实现没跟上 —— 这正是本条适用第 3 条而不是冻结面的原因。
- **为什么静默了这么久**：两条路径各有一份覆盖。直接调用那条一直是绿的（`_test_if_modified_since_answers_304`）；走洋葱这条则被钉在 `tests/test_known_gaps.mojo` 里当「KNOWN GAP」（含一条 `X-Gap-Mw: yes` 证明中间件确实跑了，所以不是路由没命中）。「一条绿」与「一条承认自己是红的」描述的是同一个挂载、同一份请求，并存到今天才对上。
- **落地**：`src/nova/core/request.mojo` 的抓取清单加一行 `self._grab_header(req, "If-Modified-Since")`。旧调用点一句不改，不碰任何导出面。**为什么不是 Breaking**：多抓一个头只是让原本恒为空的 `req.header("If-Modified-Since")` 取到请求里的真实值 —— `NovaRequest.header()` 的契约本就是回显请求头，漏掉一个是违背契约而不是遵守它。唯一的观测量是挂载目录下的条件请求从此可能回 `304`，而那正是文档承诺的行为。
- **钉子搬了家**：`test_known_gaps.mojo` 里那条红转绿的钉子按本文件的规矩删掉，事实搬进 `tests/test_static.mojo` 的 `_test_date_axis_survives_the_onion` —— 装了中间件也回 `304`，且响应真的穿回中间件链；两个方向都钉，因为一个无条件回 `304` 的挂载只能满足其中一条。**5 组变异全部转红**（含撤回那一行 `_grab_header`）。

---

### V2-17 任务队列没有 ack

✅ **4.0.0（2026-09-24）两半都结算完了**，本条关闭。3.2.0（2026-09-24）先补上「按 broker 选择」那一半 —— `TaskBroker(reliable=True)` 让 `enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` 全部委派到可靠路径，调用方一行不改；4.0.0 把默认翻成可靠。翻默认要改 `consume` 的默认语义，属 MAJOR，所以它等到现在；`reliable=False` 仍是旧的弹出即删。

- **曾经的状态（4.0.0 之前）**：`TaskBroker.consume` 是 `BRPOP`（`src/nova/tasks/broker.mojo`）—— 消息弹出即离开队列，没有处理列表、没有可见性超时、也没有回收路径，handler 还没跑完 `pending()` 已经是 0。于是 worker 崩溃 / 被 SIGKILL / handler 抛错时，这条任务**永久消失**：队列、DLQ 和之后的每次 `consume` 都坚持它从不存在。`max_attempts` 也就无从谈起 —— 重试的前提是消息还在。
- **已经做好的部分**：入队、DLQ、`pending()` 计数都在（DLQ 只接「重试次数用尽」这类**主动**判定，接不住「进程没了」）。
- **加法半边已落地（2026-09-23，纯加法）**：`TaskBroker` 上多了一条**并行**的可靠路径 —— `enqueue_reliable` / `reserve` / `ack` / `reclaim_expired` / `fail_reliable` / `pending_reliable` / `inflight` / `flush_reliable`，以及驱动它的 `ReliableQueueWorker`。`consume` 与其调用点一字未改；新键全在 `<queue>:r*`，只有 `<queue>:dlq` 是两条路径共用的（既有 DLQ 工具因此无需改动）。
  - **原子支点**：取任务用 `BRPOPLPUSH`（`RedisClient` 新增的命令）—— 弹出与进入 processing 是原子的，「消息已消失但没人处理」这个中间态不存在，这正是 `BRPOP` 补不上的那一半。
  - **三种失败都接住了**：① handler 抛错 / 返回 False → `fail_reliable` 按既有记账规则重试或进 DLQ；② worker 被 SIGKILL（没来得及 ack）→ 可见性超时到期后 `reclaim_expired` 把它放回就绪列表；③ worker 死在 `BRPOPLPUSH` 与写 lease 之间（id 进了 flight 但没有截止时间）→ 这种 id **也按可回收处理**，否则它会永久卡住。
  - **两条诚实限制，已写进文档**：① `reclaim_expired` 非原子 —— 多个 worker 同时扫，`LREM` 是抢占守卫不会重复移动同一个 id，但跑得特别慢的 handler 可能看到任务被重新投递，即 **at-least-once 而非 exactly-once**，handler 要保持幂等；② `ack` 是三步（删 lease → 出 flight → 删正文），最坏情况在 flight 里留下一个没有正文的 id —— 宁可残留不可重复投递，这是刻意的选择，且残留可被 `inflight()` 观测到。
  - **`max_attempts` 的记账沿用旧语义**：`attempts` 从 1 起算、每次投递都计，所以 `max_attempts=2` 的任务第一次失败即耗尽（进 DLQ），要「失败后重试一次」得写 3。这与 `retry_or_dlq` 完全一致 —— 是既有行为，本次没有改动它，也不在这里偷偷改。
  - 判据落在测试里：`tests/test_reliable_queue.mojo`（41 条断言，`tests/run_tests.sh` §66c，`pixi run test-reliable-queue`），其中「reserved 后不 ack → 超时后被同一个 id 重新投递」就是本条原来的完成判据。
- **为什么不是 1.x 的缺陷修复**：修它有两条路 —— 换掉 `consume` 的语义（弹出后不再删除，改由 ack 删除），或新增一条并行的可靠 API。前者是行为变更（今天依赖「弹出即删」的代码会看到任务残留或重复），属冻结面；后者是加法、🟩 可以先做，但那样**默认那条路仍然是会丢的**，所以本条留着，直到默认路径换掉为止。
- **完成判据**（现在拆成两半写，因为只做了一半）：
  - **可靠路径那一半已达**（2026-09-23）：reserved 的任务进入处理列表，未在可见性超时内 ack 的被回收后重投递同一个 id，worker 中途死掉时任务回到队列或 DLQ —— 不再消失。
  - **默认路径那一半（2026-09-24，已达成）**：不传参建的 broker 就是可靠的 —— `consume` 取走的任务进入处理列表，未 ack 的会被回收重投同一个 id。判据落在 `tests/test_broker_reliable_switch.mojo`（`run_tests.sh` §112）：「a broker built with no argument is reliable」是正向钉子，「`reliable=False` 消费后 inflight 仍为 0」守住旧路径，「`QueueWorker` 处理后 inflight 归 0」钉住同批补上的 ack —— 去掉 ack 那一行，最后这条立刻转红。
- **升级须知（默认已经是可靠的）**：剩下两件事 —— handler 保持幂等（at-least-once），以及升级前排空旧队列（两条路径的键空间不共用）。要旧的弹出即删就传 `reliable=False`；精细控制 ack 时机用 `enqueue_reliable` / `reserve` / `ack`。

---

### V2-18 TLS 服务器是单线程串行 accept

🟩 **3.3.0（2026-09-24）已在 raw lane 上解决；2026-09-24 补上 python lane（4.1.0）；进程模型那一半 4.1.2（2026-09-25）接上** —— `serve_tls(..., concurrent=True)`：accept 与握手留在循环里，已建立的连接交给线程。普通路由过去不能用（见下），现在要显式再加 `ssl_concurrent_python=True`：accept 循环在派发前 `PyEval_SaveThread()` 放手 GIL，每个连接线程 `PyGILState_Ensure` 取用。

- **现状**：`serve_tls`（`src/nova/http/tls_server.mojo`）是一个 `while True`：accept → 等首字节 → 握手 → 处理 → 下一个。**一个连接在被处理的期间，其他连接不会被 accept。** 已经装了握手前的 `poll` 等待，所以「完成 TCP 握手后一个字节都不发」的客户端不再拖住整条循环（实测 9.8s → 4.7s），但并发 accept 没做。
- **为什么并发 accept 没做**：Python interop 从 Mojo pthread 调用在 Python 3.14 下会崩，而 handler 仍可能碰 Python。所以不能靠「开几个线程一起 accept」解决，得走进程模型 —— 那和「`--workers` 的 TLS 形态」是同一件事。
- **进程模型那一半（2026-09-25，4.1.2）**：上面那句「得走进程模型」到这时才真的通。`nova serve --workers N` 拉 N 个**普通** `./app` 子进程，共享端口需要 `SO_REUSEPORT`，而这个开关过去只能由 app 自己传给 `Nova.run` —— `src/main.mojo` 一直是自己传的，于是**只有这个 demo 能扩**：任何第三方 app 的第二个 worker 直接 `AddressInUse`（这个缺口存在了很久而没人发现，正是因为 demo 替所有人把这个参数传了）。4.1.2 起由 `Nova.run` 问 `is_worker_mode()` 替每个 app 决定（`--worker` 走 argv，`NOVA_WORKER=1` 走 env —— `nova serve` 给子进程留的是后者），HTTPS 路径同样生效。实测见 [docs/benchmarks.md](../benchmarks.md)「4.1.2：多进程 × 并发派发」：4 workers 下串行 2.11×、python lane 1.41×（**绝对值被当时 17 的机器负载污染，只能看形状**）。钉子落在 `run_tests.sh` §114：带标记的两个进程都会回答同一个端口（按应答 PID 计数），不带标记的第二个进程连 bind 都做不到 —— 那条对照是必须的，否则一个自己开了 reuse port 的 app 就能让前一条通过，而这正是这个洞藏了这么久的方式。
- **后果**：31k / 117k 那两个吞吐数字**只覆盖明文**。TLS 下的并发上限**已于 2026-09-23 测出**（`bash deploy/bench-repro/run_repro_tls.sh`，同一台机器、同一份 harness app 明文/TLS 对照）：单连接时 TLS 20,516 QPS vs 明文 20,855（几乎无差），但随并发**单调下跌**——10 → 12,492、50 → 4,707、100 → 3,011、400 → **1,018**（明文的 1/32）。4 workers 抬到 2,893，扩展比（2.7×）与明文（2.65×）相同，说明 SO_REUSEPORT 照常分发，救不回来的是每进程内部那条串行循环。曲线与方法学限制见 [docs/benchmarks.md](../benchmarks.md)「TLS（HTTPS）并发上限 —— V2-18 实测」。
- **完成判据**：TLS 下并发客户端不互相阻塞；或者明确写出 TLS 的并发上限，并测出对应的数字。**两半都已达**，但前一半只在 raw lane 上：
  - 后一半：2026-09-23，上限 400 并发 1,018 QPS（反向缩放）。
  - 前一半：2026-09-24，`ssl_concurrent=True` 后一个卡住的 peer 不再拖住后面的客户端 —— `tests/run_tests.sh` **section 113** 用同一探针跑两个子进程钉住它：并发服务器 212 ms，串行对照 **11,659 ms**（对照组是必须的，否则「第二个客户端很快」在慢路由其实不慢时也会通过）。raw lane app 的吞吐 2,938 → 127,426 QPS。
  - **边界（实测得出，不是推测）**：把并发开在普通路由上，服务不是变慢而是**永远不应答** —— 普通路由要构造 `NovaRequest` 与 DI scope，都会进 Python，而连接线程里的 `PyGILState_Ensure` 会等一个 accept 循环从未放手的 GIL。所以 `Nova.run` 默认只放行「全部 raw 路由 + 无中间件 / hook / 静态挂载 / 异常处理器」的 app，否则抛错；去掉这道闸门的变异会让 section 113 挂死到被 runner 超时杀掉。
  - **python lane 的开关（2026-09-24）**：`ssl_concurrent_python=True` 让 accept 循环放手 GIL、连接线程取用，于是普通路由也能离开串行循环。段 113 钉住它：**8 个并发客户端 8/8 拿到 200**（变异 —— 把主线程的 `PyEval_SaveThread` 短路 —— 立刻转红，即回到「永远不应答」）。代价两条，都由调用方承担且 Nova 无法代查：处理在真正进入 Python 的地方串行在 GIL 上；handler 是所有连接线程共用的同一个对象，按请求改写的状态需自己加锁。
  - 数字不是「1k 修到 127k」：表 1/2 用的是普通路由 harness app，本节用的是 raw lane app（lane 本身就快：同样串行，raw 2,938 vs 普通 1,073）。见 [docs/benchmarks.md](../benchmarks.md)「3.3.0 之后：并发派发」的读法说明。
- **现在怎么用**：raw lane 的 app 直接开 `ssl_concurrent=True`；普通路由的 app 再加 `ssl_concurrent_python=True` 同样可以开（代价见上：GIL 上串行 + handler 共享状态需自加锁）。不想承担这两条的，仍应把 TLS 终止放在前面（nginx / Envoy / CDN），Nova 跑明文。
- **测量留下的两个待办**：① 本次采集时同机有其它负载（浏览器 / LaTeX 约占 4 核），只结算了相对形状，**干净的绝对 TLS 基线待空闲机器重采**；② 反过来的问题还没测 —— 客户端在 TLS 侧的花销占比（把 wrk 挪到另一台机器后 TLS 曲线会不会整体抬起来）。

---

### V2-19 多区间 Range 不实现

⬜ **设计如此** —— 写在这里是为了让它**不再被当成待办**。

- **现状**：`Range: bytes=0-9,20-29`（多区间）与非字节单位（`items=`）都被忽略，客户端拿到 `200` + 全文，而不是 `206` + `multipart/byteranges`。单区间的三种写法与越界时的 `416` 都是完整的。
- **为什么是设计**：只返回第一段，等于告诉客户端「我支持多区间」—— 那是骗。`multipart/byteranges` 是一个真特性，要么全做，要么明确不做（见 `docs/static-files.md` 的「字节范围」）。
- **如果 2.0 想做**：纯加法 —— 补一段 multipart 编码即可，单区间路径不变（🟩）。但客户端拿到 `200` + 全文这件事本身不违反 RFC，所以它不占「必须做」的位置。

---

### V2-20 事务期间的 CRUD 各借各的连接

✅ **已于 2026-09-20 收口** —— 让事务期内的 CRUD 复用事务连接是纯加法：没有事务时行为与今天一字不差。

- **曾经是什么**：`PooledSession.begin()` 早在 09-18 就持有它借到的连接（那一组修的是归还脏连接、`max_size`、事务共用连接），但事务期间的 CRUD 仍然各自 `acquire()` 一个连接。池里的连接是 autocommit 的（`isolation_level=None`，见 `src/nova/orm/pool.mojo`），所以那些语句**当场就提交了** —— `begin()` 之后写进去的东西根本不在 `begin()` 那条连接上，`rollback()` 一条都退不回来。跨多条语句的原子性只覆盖 `begin()` 自己那条（空）连接。
- **为什么不是 2.0**：没有事务时，每条语句照样借一条、还一条，与改动前完全相同；有事务时行为从「各写各的、立刻提交」变成「真的在一个事务里」，而前者的前提是先显式调 `begin()` —— 今天依赖旧行为的代码不写 `begin()` 就看不到任何差别。
- **落地**：`PooledSession` 多了一对私有方法 —— `_borrow()`（事务开着就交出 `begin()` 持有的那条，否则从池里借一条）、`_hand_back()`（只在拿的不是事务连接时才归还）。七个 CRUD / DDL 方法把 `self._pool.acquire()` / `self._pool.release()` 换成这两个调用，其余一字未改；对外导出面没有变化。
- **钉子**：`tests/test_pool.mojo` 新增 2 条 —— ① 事务内的写入对事务内的读可见，且 **`rollback()` 能把那条写入退回来**（修复前咬人的是这一条：连接是 autocommit 的，所以「看得见」修复前后都成立，真正退不回来的是回滚）；② `max_size=1` 的池能跑完整事务（`begin` → `save` → `count` → `commit`），并带一条对照 —— 事务之外的一次 `save` 之后池里仍然借得出连接（证明「借了要还」没被改坏）。**变异验证**：把 `_borrow()` 退回「每条语句都自己借」，两条一起转红。
- **遗留**：`in_transaction()` 只反映 `begin()` 是否开着，不反映有多少语句跑在上面；DDL（`create_table` / `drop_table`）在事务里也走同一条连接 —— SQLite 与 PG 的 DDL 是事务性的，MySQL 的 DDL 会隐式提交，那是后端差异，不是本条引入的。
---

### V2-21 出站调用未统一到 `Timeout` / `RetryPolicy` / `ClientConfig`

✅ **已收口（2026-09-20）** —— 先是 README 里有这条缺口而清单里没编号，于是登记；然后 ① transport 可注入、② 那条前提被证伪作废；最后 MCP 那个调用点接上。剩下的两处（OTLP 导出、MCP OAuth 的 token 请求）是**刻意不接**，结论写在本条末尾。

- **现状**：`nova.http` 那套统一抽象（`Timeout` / `RetryPolicy` / `ClientConfig` / `request()` / `ApiKeyAuth`）只被 LLM 与 A2A 两侧接管。其余出站调用点各走各的 —— MCP 客户端自己 `HttpClient(timeout_ms=…)`（`src/nova/mcp/client.mojo`，另有 `use_pool=True` 的 keep-alive 池），OTLP 导出走标准库 `urllib.request`（`src/nova/observability/otlp.mojo`）。
- **为什么不是 2.0**：接上去是加法。`RetryPolicy` 默认 `max_retries=0`，`Timeout.of(ms)` 就是今天的 `timeout_ms` 原值 —— 采用的那一刻行为必须一字不变，改变的只是「能不能配」。
- **① 已落地（2026-09-20）**：`request()` 的循环抽成 `request_on[T: OutboundTransport]`，transport 可注入 —— `PerCallTransport`（默认，每次新建，行为不变）与 `PooledTransport` / `request_pooled`（复用调用方持有的池）。钉子两条在 `tests/test_http_client_policy.mojo`：复用（服务端报 `X-Req-On-Conn` ≥ 2，per-call 对照恒为 1）与策略（池化路径照样重试两次），**两条都做了变异验证**。
- **② 作废 —— 上一轮写的前提是错的，留着比删掉有用**：当时写「OTLP 的 body 是 protobuf 二进制，`request()` 的 body 是 `String`，所以要先补 bytes 形参」。**实测它全错**：OTLP 走的是 OTLP/HTTP **JSON**（protobuf 的 JSON mapping，body 是文本），用标准库 `urllib.request` POST —— 不是 `requests`，更不是二进制。于是这个「前置」**不成立**：没有任何一处需要 bytes 形参，不为一个想象出来的需求造 API。
- **真正挡住 OTLP 的是另外两件事**（都不是加个 API 能解决的）：① `export_async()` 的 POST 跑在 **Python daemon 线程**里（`threading.Thread`），Mojo 侧的 HTTP 进不去那个线程；② `export()` 吞掉传输错误、返回 `"<status>: <body>"`（连失败也是返回值），换成 `request()` 就得开始抛 —— 那是合同变更，不是收口。加上它自己的设计前提就是「只用标准库、零 SDK」，所以**这一路按「不该接」处理**，本条的范围因此收缩到 MCP 一个调用点。
- **② 之后，MCP 那个调用点也接上了（同一天）**：`_post()` 先组装 `ClientConfig`（`Timeout.of(timeout_ms)` + `retry` + 三个固定头 + 会话头），再交给 `request()` / `request_pooled()`；`McpClient(..., retry=...)` 新增可配，默认仍是「不重试」。**一个刻意不改的默认**：RPC 是 POST，而 `RetryPolicy` 默认只重试幂等方法 —— `tools/call` 可能有副作用，重不重试是调用方的事，客户端不替他翻 `retry_non_idempotent`。
- **完成判据（已达）**：MCP 的 `use_pool=True` 与 `use_pool=False` 两条路径都能被同一份 `ClientConfig` 配到超时与重试；配默认值时行为与今天一字不变。钉子两条在 `tests/test_mcp_client.mojo`（mock 新增 `--flaky N`：服务端先回两个 503），**都做了变异验证**（去掉策略注入 → 两条都死；只让池化分支绕过 → 只有池化那条死）。
- **剩下两处，按「不接」结案**：OTLP 导出（后台线程 + 吞错的返回合同，见 ②）与 MCP OAuth 的 token 请求（`src/nova/mcp/oauth.mojo` 走 Python `urllib`）—— 它们本来就在 Python 侧，接进来要先把它们搬出 Python 线程，那是另一件事。README 第 7 条已改成这句话，不再说「未统一」这么大。
- **顺序复盘**：① transport → MCP 调用点；② 在动手前被判定为「不存在的需求」。这个顺序真正省下的是一次补丁 —— 若当初直接让 MCP 改用 `request()`，它的 keep-alive 池就没了（而池是真的在复用：裸 socket 实测一条连接跑过 3 个请求）。


## README 里有、本清单没登记的（2026-09-20 反向对账）

维护约定只写了单向同步（进了本清单 ⇒ README 那侧要同步）。反向查一遍（对账时 README 是 15 条：V2-20 收口删掉一条，本次又把过期的 HTTP/2 那条删掉，现 13 条），其中有 3 条不在这份清单里，判定如下：

| README 条 | 判定 | 归处 |
| --- | --- | --- |
| 第 2 条 多 worker 不共享内存状态 | ⬜ 设计如此 —— 进程模型的直接后果，出路（Redis 后端 / 固定跑单进程）已在 [docs/worker.md](../worker.md) 写清，不是待办 | 不进本清单；其中「限流每进程一桶」那一半归 [V2-06](#v2-06-限流的-rate-与-per-client-桶) |
| 第 7 条 LLM Provider 之外的出站调用未统一到重试策略 | 🟩 不必等 2.0 —— 把剩余调用点接到 `Timeout` / `RetryPolicy` / `ClientConfig` 是加法，改完行为只会更一致 | 已登记为 [V2-21](#v2-21-出站调用未统一到-timeout--retrypolicy--clientconfig) 并于同日收口（MCP 已接）；仍走 Python `urllib` 的两处按「不接」结案，理由写在条目里 |
| 第 8 条（对账时的编号）HTTP/2 两条入口只通一条半 | 09-20 实测：**这句已经错了** —— 裸 socket 发合法的 `Upgrade: h2c` 回的是 `101`（紧跟 SETTINGS 帧），curl 不加 `--http2-prior-knowledge` 也在明文端口说满 HTTP/2；能力在上游 flare。旧结论出自 `tests/test_h2c.py` 里一个把 `HTTP2-Settings` 写成整个帧的探针 | 已从 README 删除（不是「待办」，是过期描述）；用例已改成钉住「合法 → 101 / 畸形 → 200」两侧 |

（第 10 条「Mojo 1.0.0 把 `assert` 编译成空操作」是工具链事实，不是框架缺口 —— 两侧都不该把它当待办，写在这里是为了让下次对账的人不必再判一次。）

## 什么时候真的开 2.0

清单不自动触发 MAJOR。倾向在下面两条满足任一条时才启动：

1. **🟥 条目攒够可以说一次「你该怎么迁移」**（2026-09-20 更正：🟥 已经从 V2-01 一条攒到**三条** —— V2-01 错误形状、V2-13 A2A task 存储、V2-14 graphql resolver 契约。三条讲的是同一件事——「默认形状与返回值契约」，所以迁移说明第一次**写得完整**：三条能串成一篇「错误体默认换形状、A2A task 不再是 dict、graphql resolver 要声明返回类型」。但写得出不等于非写不可，**现在仍然没有外部压力**，所以 2.0 现在是「可以说也说得出」，不是「非说不可」—— 门槛摸到了，仍然没有启动理由，只是它注定要落到某次 MAJOR。发布侧的同步信号：`[Unreleased]` 里已经压着 8 条 Breaking（09-22 的 V2-02 / V2-04 / V2-06 各加一条），它们只能随 MAJOR 出门）；
2. **出现真实的互操作压力**：下游应用（nova_starter / nova_oauth / nova-demo 或第三方）因为默认错误形状、404/405 之类「形状」问题而无法对齐外部约定。

启动时的流程见 [docs/release.md](../release.md)；删的东西记进 [migration-guide.md](../migration-guide.md)。

## 维护约定

- 这份清单**只在两种时候改**：决定了某条所属（🟦 → 🟥/🟧/🟩/⬜），或新增一条半截状态。
- 每条都要写完成判据。没有判据的条目等于没有条目。
- README「已知缺口」与本清单是两个视图：前者讲「现在哪里不完美」，后者讲「其中哪些必须等 MAJOR」。任何一条进了这边，README 那侧的措辞要同步。
