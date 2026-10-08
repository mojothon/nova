# 迁移指南 (Migration Guide)

本指南汇总 Nova 0.x 阶段(0.1.x–1.0.0)的全部破坏性变更与机械性升级步骤,面向在 0.x 阶段跟随框架升级、需要同步更新应用代码的开发者。0.x 阶段按 SemVer 允许次版本间存在不兼容变更;自 1.0.0(2026-09-07)起不兼容变更只在 MAJOR 递增时引入,公共 API 冻结范围以 `nova` 包顶层导出面为准,0.x 阶段全部变更已在此封存。

完整变更明细见 [CHANGELOG.md](https://github.com/mojothon/nova/blob/main/CHANGELOG.md);版本策略与兼容性承诺见 [README 版本段](https://github.com/mojothon/nova/blob/main/README.md)。

## 一、版本与兼容性承诺

Nova 自 0.4.0 起正式启用语义化版本 2.0.0。在 0.x 阶段(PATCH 前的数字为 0),MINOR 版本升级可能包含不兼容变更,升级前请对照本指南检查。

| 版本 | 升级影响 | 应用代码改动量 |
|------|----------|----------------|
| 0.1.x → 0.2.x | 无已知破坏性变更(新增 AI 协议栈、可观测性) | 无 |
| 0.2.x → 0.3.x | 多 Worker 运行时模式新增,默认仍为单进程 | 无(可选接入 `--workers N`) |
| 0.3.x → 0.4.x | 治理基线:版本号、CI、Docker 资产 | 无(新增版本管理约定) |
| 0.4.x → 0.5.x | 分发模式变化(预编译 mojoc);新增 OTLP / AsyncEngine | 无破坏性变更,建议核对编译方式 |
| 0.5.x → 0.6.x | Agent 栈 P0/P1/P2 闭环 + 全链路 UTF-8 修复 | 0.5.5 起 SSE 帧格式为行为变更(见下方);其余无破坏性变更 |
| 0.6.x → 0.7.x | 生产缺口闭环(纯增量,六项新增能力) | 无破坏性变更;SSE 续传/网关/SQLite FFI 为可选接入 |
| 0.7.x → 0.8.x | Datastar / HTTP3 / Redis 分布式栈 + DevTools 自省(纯增量) | 无破坏性变更;HTTP/3 需 TLS 证书、Redis 资源需显式 `close()` |
| 0.8.x → 0.9.x | GraphQL over HTTP + OTLP 版本修复(纯增量) | 无破坏性变更 |
| 0.9.x → 0.10.x | 生产加固四件套 + 架构债务清理 + 导出面收敛 | **有破坏性变更**(见下方):`max_body_size` 默认 10 MiB、`json()` 默认加 `nosniff`、`Nova.mcp()` → `mcp_mount()`、`from flare.http` → `from nova.http`、observability 导出面收敛 |
| 0.10.x → 0.11.x | AI Agent 栈补齐 + 服务端会话(纯增量) | 无破坏性变更;会话为可选挂载(`nova.session`),MCP/A2A 增强为协议面扩展 |
| 0.11.0 → 0.11.1 | HTTP/3 GIL 修复(bugfix) | **构建变更**(运行 API 不变):启用 HTTP/3 的应用须链接 libpython——`mojo build -Xlinker -L<env>/lib -Xlinker -lpython3.14`(与 SQLite FFI 的 `-lsqlite3` 同模式);`mojo run`/JIT 不可用 |
| 0.11.x → 0.12.x | 内核轨四项收官(任务执行历史 / i18n 管线 / trace 采样 / 迁移工具增强,纯新增) | 无破坏性变更;`TaskMessage` 下沉至 `nova.tasks.types` 但 `nova.tasks.broker` 原导入路径保持向后兼容;i18n / 迁移工具均为 opt-in 按需接入 |
| 0.13.x → 1.0.0 | **首个稳定版**(0.x 阶段收口,API 冻结,自此仅 MAJOR 破坏) | **两处破坏性变更**(见下方):`background_sse_stream` → `sync_sse_stream`、WebSocket 房间事件驱动 hub 模型(旧协作 API + `broadcast_to_room` 移除);GraphQL 语义补齐 / OpenAPI / DevTools / gRPC / async ORM / flare 0.2 WS 部分纯增量 |

## 二、升级步骤

1. 同步依赖:在 `pixi.toml` 中确认 `mojo>=1.0.0`(0.5.0 起要求 Mojo 1.0.0 final,不支持 1.0b2),`pixi install` 更新环境。
2. 若使用独立应用分发(方式 B,见 `getting-started.md`):重新 `pixi add nova` 拉取新版 conda 包,删除旧的 `.mojoc` 缓存后重新编译,秒级完成。
3. 对照下方「已知变更」清单逐项检查应用代码。
4. 跑全量测试:`pixi run test`(或 `tests/run_tests.sh`)。
5. 确认版本号单一来源:根目录 `VERSION` 文件与 `pixi.toml` 的 `version` 字段保持一致。

## 三、已知变更(按版本)

### 5.0.0（2026-10-08）

- **`ResponseCache.get()` 删除，读缓存改用 `lookup()`**：内存后端的条目已经不住在 Python dict 里了
  （2026-09-29 搬进 `nova.cache.store`，换来每请求命中 99 µs → 1.0 µs 与 `python_free`），
  那个 dict 就成了这个类型还要碰 CPython 的**唯一**理由。读接口换成纯 Mojo 的 `lookup()`，
  返回 `Optional[CacheEntryData]`（`CacheEntryData` 随之成为导出类型）。

  | 你想要 | 改前 | 改后 |
  | --- | --- | --- |
  | 判断命中 | `store.get(k)` 是否为 None | `store.lookup(k)` 的真假 |
  | 取某个字段 | `store.get(k)["etag"]` | `store.lookup(k).value().etag`（另有 `body` / `status` / `content_type` / `ttl_s`） |
  | 只要「有没有 / 有几条」 | 同上 | `store.keys()` / `store.size()`（两者都先清过期） |

  ① `lookup()` 与 `set()` 一样是 **`mut`** 方法（命中会刷新「最近用过」的顺序），所以需要一个
  **具名变量**：`var c = ResponseCache()` 再 `c.lookup(k)`；对临时值调用（`ResponseCache().lookup(k)`）不合法。
  ② 导出类型 **`CacheEntry` 删除**：它零调用点，又和真正的条目类型 `CacheEntryData` 只差一个后缀
  —— 两个名字并排摆着，正是 `docs/cache.md` 多年警告的「别照着类型名字推断后端在做什么」。**无代码可迁**
  （零调用点）；若你确实持有它，改用 `CacheEntryData`。它那个 `cached_at` 也随条目换载体由 `Float64`（秒）
  变成了 `Int`（纳秒）—— 类型既已删，这条只作背景。
  ③ **Redis 后端不受影响**：`RedisResponseCache.get()` 仍是返回 Python dict 的那个形状，
  因为跨进程取条目本来就要碰 Python。

### 4.0.0（2026-09-24）

- **任务队列默认可靠（V2-17 剩下的那一半）**：`TaskBroker` 的 `reliable` 默认由 `False` 翻成 `True`，
  `enqueue` / `consume` / `retry_or_dlq` / `pending` / `flush` 这几个**同名方法**在默认 broker 上整条
  改走 reserve → ack。

  | 你想要 | 改前（默认） | 改后（默认） | 退回旧行为 |
  | --- | --- | --- | --- |
  | 「弹出即删」的旧语义 | 默认 | 需显式声明 | `TaskBroker.connect(host, port, reliable=False)` |
  | 任务不因 worker 中途被杀而消失 | 需 `reliable=True` | 默认 | —（已经是默认） |

  升级要过三道：

  ① **幂等** —— 未 ack 的任务会在可见性超时后重新投递**同一个 id**，handler 要能重复执行。可靠路径自
  3.1.0 起就是 at-least-once，这次只是让它成为默认；handler 已经幂等的旧代码升级后无感。

  ② **计数** —— `pending()` 不再因为「被取走」降到 0，在飞的任务用 `inflight()` 看。用 `pending()` 判断
  「队列是否消费完」的运维脚本请改成 `pending() + inflight()`。

  ③ **排空** —— 两条路径的键空间不共用（可靠路径用 `<queue>:r*`），升级那一刻旧队列里还没消费的任务
  **不会被新默认看到**。先排空再升级，或临时 `reliable=False` 把存量消费完。

- **`QueueWorker` 现在会 ack**（配合上一条）：handler 返回 True 过去意味着「什么都不做」——普通路径下
  BRPOP 已经把消息删掉了。在可靠 broker 上任务只是被 reserve，所以沉默会让它在 lease 到期后被重新投递，
  或在没人扫 `reclaim_expired` 时永久卡在 in-flight。4.0.0 起处理成功会调 `ack`，可观察语义不变
  （处理完即离开队列），同时拿到「worker 中途被杀不丢任务」。用 `ReliableQueueWorker` 的代码不受影响。

### 3.0.0（2026-09-23）

- **四条安全默认值翻转（V2-15）**：会话 cookie 的 `Secure`、`production()` 的 CSP、CSRF token 的常量时间比较、JWT 的
  `nbf` —— 四条过去「能开但默认不开」，现在默认都开。四条退出开关都在原地，角色从「开启」变成「关闭」：

  | 你想要 | 改前（默认） | 改后（默认） | 退回旧行为 |
  | --- | --- | --- | --- |
  | 会话 cookie 不带 `Secure`（纯 HTTP 的本地开发） | 默认不带 | 带 | `mount_session(..., secure=False)` |
  | 不下发 CSP | 默认不下发 | `production()` 下发 `DEFAULT_CSP` | `SecurityHeadersConfig.production(csp="")` |
  | 跳过常量时间比较 | `==` | 常量时间 | `CsrfConfig` 的 `constant_time = False` |
  | 接受「还没生效」的 token | 接受 | 拒绝（`nbf` 生效） | `jwt_verify(secret, token, verify_nbf=False)` |

  三处要知道的边界：① **只有 `production()` 预设带默认 CSP** —— `SecurityHeadersConfig()` 与 `permissive()`
  仍然空着，所以没用这个预设的应用看不到变化；② 默认 CSP 是
  `default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'self'`，**内联脚本与 CDN 资源会被挡掉**，
  要放松就传自己的 `csp`（传什么都行，包括只保留 `object-src 'none'`）；③ CSRF 那一条改的只是比较的**耗时** ——
  两种写法对每个输入给出同样的答案，不是「某些 token 从有效变无效」。

### 2.0.0（2026-09-22）

- **ORM 的 SQLite 默认驱动改为 FFI，`Engine` 泛型化（非破坏性）**：`Engine` /
  `Session` / `Query[T]` / `MigrationManager` 现在都带驱动参数 `D: DatabaseDriver`，
  默认 `SQLiteFFIDriver`（libsqlite3 FFI，不经 Python `sqlite3`）。**应用代码不用改**：
  `Engine(SQLiteDriver(...))` / `Engine(PostgresDriver(...))` 照样编译并工作，驱动类型
  由实参推出。顺带修好一件旧事 —— 泛型化之前 `Engine` 的字段写死是 SQLite 驱动，
  PG / MySQL 驱动其实从来没编进过 `Engine`（`docs/orm.md` 里的 PG 示例此前编不过），
  现在可以了。代价：**默认驱动要求构建链接 libsqlite3**
  （`mojo build -Xlinker -lsqlite3 ...`，`pixi run test` 已全局带上，`mojo run`/JIT
  不可用）；连接池 / AsyncEngine 的 sqlite 后端 / Agent 持久层仍走 Python `sqlite3`
  （结构性依赖 Python 连接对象，见 `docs/orm.md`）。
- **DI 的 `db` 通道不再复用 Python 连接**:`di_get_engine()` 只用 `di["db"]` 元组里的
  `db_path` 自己开 FFI 连接(元组形状不变)。文件库仍读到同一份数据,但事务不再跨 scope
  共享;`:memory:` 变成「每个 engine 一份」,第二个 scope 是空库 —— 依赖共享内存库的
  代码请改用文件库(临时文件亦可)。

- **`req.di` / `req.di_overrides` 不再默认是空 dict（延迟物化）**：这两个字段过去在 `NovaRequest.__init__` 里无条件建成 Python dict —— **连没装任何 DI 的应用也每请求照付两次 Python 分配**（H3 的 raw 车道还得为这一行专门拿一次 GIL）。现在它们初始化为 `None`，由 `req.di_ensure()` / `req.di_ensure_overrides()`（DI 中间件改走 `req.di_install()`）在第一次真正需要时才建。把 `req.di` 当暂存字典用的 handler 会撞在 `None` 上，迁移是一行：

  ```mojo
  # 前
  req.di["k"] = v

  # 后
  var di = req.di_ensure()
  di["k"] = v
  ```

  只读不写的先用 `req.di_ready()` / `req.di_overrides_ready()` 问一句。**装了 DI / session / i18n 的应用行为不变** —— 框架自带中间件已全部改走 `di_ensure()`，首次取值即建 dict，拿到的仍是同一个 dict。附带一处变好：没挂 `mount_session` 却调 `session_get()` 这类接线错误，现在给的是**具名错误**，而不是 `NoneType` 上的事后崩溃。换来的收益写在 CHANGELOG 的 Performance 段：不装 DI、不用 session/i18n 的应用，请求路径上的 Python 调用为零。

- **中间件「配置键」通道移除（`MiddlewareHandler` 的 `config_key` 形参 / `Pipeline.current_config_key()` / `nova.middlewares._config`）**：这三个名字曾在 `docs/middleware.md` 里写进「带配置的中间件」小节，所以按 1.0 的承诺计为破坏性变更。框架自带中间件的调用方式（`CompressionMiddleware()` 之类）一字未改，只有自己写过的第三方中间件要动，两行：

  ```mojo
  # 前
  var key = "mymw_" + String(_next_id())
  _mw_config_store(key, config)
  MiddlewareHandler(_my_mw_fn, key)          # 请求侧 _mw_config_get(pipeline.current_config_key())

  # 后
  var cfg = middleware_config_none()
  cfg.my_field = MyConfig(...)               # 字段加在 nova/middlewares/configs.mojo
  MiddlewareHandler(_my_mw_fn, cfg^)        # 请求侧 pipeline.cfg().value()[].my_field.copy()
  ```

  删掉的不只是三个符号，而是**每请求 `import_module("sys")` + 逐项 dict 读取**这条路径：留在那里等于同时维护两套配置传递，并且新的维护者分不清该抄哪一段。读法与旧 `current_config_key()` 一样必须在 `pipeline.next()` **之前**（pipeline 记游标不记调用栈）。完整说明见 `docs/middleware.md`「带配置的中间件」。
- **A2A 的 `POST /tasks` 回复与 SSE 帧不再由 Python dict 序列化（印刷形态变紧凑）**：这两个纯 wire 产物改用 `json.Value` 构造后，**打印出的字节**从 Python `json.dumps` 的风格变为紧凑风格：分隔符不再带空白，非 ASCII 直出 UTF-8 而非 `\uXXXX`。解析后的**数据一字未变**（转义策略逐字符兼容），所以只有把响应体当字符串处理的代码要动：

  ```mojo
  # 前：依赖 Python 的分隔符
  assert_true(body.find('"status": "completed"') >= 0, "...")

  # 后：解析后比较
  var v = loads(body)
  assert_true(String(v["status"].string_value()) == "completed", "...")
  ```

  task 详情与 agent card 本次未动，仍由存储侧的 Python dict 序列化 —— 所以上面的旧写法**对它们依然可用**。这处不一致会随 V2-13 的本体（task 存储离开 Python dict）一并消失。
- **A2A 的 task 存储离开 Python dict（V2-13）**：`A2AAgent.tasks` 过去是挂在 `sys` 上的一个 Python dict，
  `mount()` 把它**按引用**交给 HTTP 层，`get_task()` 又把它原样往外发 —— 于是「存储」与「序列化」是同一个
  对象，调用方拿到的 dict 就是存着的那份。现在存储是 Mojo 的 `TaskTable`，`get_task()` 返回 `Task`：

  | 你想要 | 改前 | 改后 |
  | --- | --- | --- |
  | 读一个字段 | `task_py["history"]` | `task.history`（`List[Value]`） |
  | 取字符串 | `String(h["status"])` | `String(h["status"].string_value())` |
  | 枚举任务 | `list_tasks()` → Python 的 dict 列表 | `List[Task]` |
  | 改状态 / 加产物 | 就地改 dict（共享，改的是存着的那份） | `update_task_status()` / `add_artifact()` / `record_message()` |
  | 任务条数 | `len(agent.tasks)` | `agent.tasks.len()` |

  ```mojo
  # 前
  var task_py = agent.get_task(tid)
  var artifacts = task_py["artifacts"]
  var name = String(artifacts[0]["name"])

  # 后
  var task = agent.get_task(tid)
  var artifacts = task.artifacts.copy()
  var name = String(artifacts[0]["name"].string_value())
  ```

  三处要知道的边界：① **共享语义仍在** —— `mount()` 交出去的是单元的地址，HTTP 层建的任务对
  `list_tasks()` 依然可见，与改前一致；② **`get_task()` 给的是副本**，改它不再动到存着的那份（改前给的是
  存储里那个 dict）。技能 handler 仍可以在自己拿到的那份 dict 上改 `status`，`execute_skill` 会把它读回，
  `input-required` 这类自设状态照旧不被 `completed` 覆盖；③ **task 文档多了一个 `messages` 成员**（对话
  轮次）。此前只有 HTTP 层建的 task 带它，现在一律带上；并且 task 详情也改由 `json.Value` 渲染，于是上面
  那条「紧凑印刷形态」现在同样适用于 `GET /tasks/{id}` 与 SSE 帧 —— 按字符串匹配响应体的代码要改成解析后比较。
- **GraphQL：resolver 有显性返回契约，错误元素统一成对象（V2-14）**：两件独立的事，一起发。

  | 你想要 | 改前 | 改后 |
  | --- | --- | --- |
  | resolver 返回数据 | 任意 Python 对象（dict / list / 标量） | **JSON 文档的字符串**（旧写法仍然支持，慢一点） |
  | 读一条错误 | `String(errors[0])` | `errors[0]["message"]`（字段级失败另有 `path`） |
  | 匹配响应体 | `body.find('"name": "World"')` | 解析后比较（分隔符现在是紧凑的） |

  ```mojo
  # resolver：前
  schema.query("users", "[User]", Python.evaluate("lambda a, c: [{'name': 'Ada'}]"))
  # 后（快路径：执行器 loads 一次，无 Python 序列化器）
  schema.query("users", "[User]", Python.evaluate('lambda a, c: \'[{"name": "Ada"}]\''))
  ```

  三处要知道的边界：① **旧写法仍然可用** —— 返回 dict / list 会经 Python `json.dumps` 转换，结果一致；不是 JSON
  文档的字符串（如 `return "Ada Lovelace"`）就是它自身的字符串值；② **嵌套的类型级 resolver 拿到的
  `source_value` 仍是 Python 对象**（resolver 是 Python 写的，这一处必然跨界，与改前一致）；③ **错误元素从裸
  字符串变成对象**，而校验失败这类文档级错误不带 `path`。想走快路径就改 resolver，不改也能跑。
- **graphql 的三个 http 级错误响应不再由 Python dict 序列化（印刷形态变紧凑）**：空 body、`Invalid JSON body`、
  缺 `query` 字段这三条 400 的响应体改用 `json.Value` 构造，分隔符不再带空白。解析后的**数据一字未变**
  （这条路本就 `ensure_ascii=False`，转义策略与之前一致），所以只有把响应体当字符串处理的代码要动:

  ```mojo
  # 前:依赖 Python 的分隔符
  assert_true(body.find('"errors": [{"message"') >= 0, "...")

  # 后:解析后取值
  var doc = loads(body)
  var msg = String(doc["errors"][0]["message"].string_value())
  ```

  带 `data` 的执行结果信封本次**没有**动 —— 它仍由 Python dict 序列化，上面的旧写法对口它依然有效。这一处
  不一致会随 V2-14 的本体（给 resolver 一个显式返回契约）一并消失。

- **`/docs` 与 `/openapi.json` 要显式开启**（V2-04）：改之前，`Nova.run()` 会在启动前悄悄把这两条路由
  挂上去 —— 应用里凭空多出两条没人注册过的路径。现在默认不挂：

  | 你想要 | 改前 | 改后 |
  | --- | --- | --- |
  | 开（推荐，`run()` 内部才生成文档，快照覆盖全部路由） | 不用写 | `app.enable_openapi_docs()` |
  | 开（立即挂载，快照只覆盖此前注册的路由；`TestClient` 不跑 `run()`，测试用这条） | 不用写 | `app.mount_openapi_docs()` |
  | 关 | `app.disable_openapi_docs()` | 不用写（`disable_openapi_docs()` 仍可调用，只是默认已关） |

  ```mojo
  # 前
  var app = Nova()
  app.get("/tasks", list_tasks)
  app.run("127.0.0.1", 8080)      # /docs 已经在那里了

  # 后
  var app = Nova()
  app.get("/tasks", list_tasks)
  app.enable_openapi_docs()       # 想要 /docs 就得说一句
  app.run("127.0.0.1", 8080)
  ```

  两处值得知道的连带影响：① **测试里的写法没变** —— `TestClient.from_app(app)` 直接取 handler，从来不跑
  `run()`，所以以前它就看不到那两条路由，现在也看不到：测试要用 docs，就显式 `mount_openapi_docs()`；② **这两条是普通路由**，挂上它们
  `python_free()` 对整个应用转为假（HTTP/3 反应器据此决定是否取 GIL，见 [http3.md](http3.md)）——
  以前这条代价由所有应用默认承担，现在只有说了要的应用承担。把 `/docs` 或 `/openapi.json` 当健康探针
  /监控目标的部署，改成自己挂一个 handler（这样路径与状态码都是你定的），或者显式开启托管。

- **限流的 `rate` 开始参与判定**（V2-06）：改之前请求路径只读 `burst`（窗口固定 1 秒），`rate` 存进配置却没人
  读 —— 那时「每秒上限」实际是 `burst`。现在是令牌桶，两个参数各管一件事：

  | 参数 | 改前 | 改后 |
  | --- | --- | --- |
  | `rate` | 死配置（写了也不读） | **稳态放行速度**：每秒补回多少令牌 |
  | `burst` | 实际上的每秒上限 | 桶容量：可背靠背花掉多少 |

  ```mojo
  # 前：想放 100/s，只能把 burst 调到 100（突发也就变成 100）
  var rl = RateLimitMiddleware(rate=100, burst=100)

  # 后：稳态 100/s，突发 20 —— 两件事分开写
  var rl = RateLimitMiddleware(rate=100, burst=20)
  ```

  两个方向的行为都会变：`rate=100, burst=20` 的稳态从约 20/s 升到 100/s；原来靠「调 `rate` 不起作用」撑着的
  部署，现在调小它会更早被拒 —— **升级后重新量一遍**。按客户端分桶是这次新增的显式开关
  `RateLimitMiddleware(per_client=True)`（默认仍是全进程一个桶），key 取 `client_ip()`，反代后面要先
  `set_trusted_proxies(...)`。`Retry-After` 的值仍是 `1`，没变。

- **路径存在而方法没注册：404 → 405 + `Allow`**（V2-02）：改之前，写错动词和写错路径在客户端看来是
  同一个 404 —— `POST /orders`（这条路只注册了 GET）和 `GET /nope` 拿到一模一样的响应。现在两者分开：

  | 请求 | 改前 | 改后 |
  | --- | --- | --- |
  | `GET /nope`（没这条路） | `404` | `404`，**不带** `Allow` |
  | `POST /orders`（这条路只有 `GET`） | `404` | `405` + `Allow: GET` |

  **服务端通常不用改**：路由注册一行不动。要改的是**把 404 当成「动词写错了」来判断的那一侧**——客户端、
  集成测试、以及任何 `if status == 404: 换个动词重试` 的代码。反过来只想问「有没有这条路」时，现在有
  了直接答案：看 `Allow` 是不是空，而不是从状态码猜。

  ```mojo
  # 前:两种未命中长得一样,只能靠文案区分
  assert_eq(resp.status, 404, "wrong verb")            # 路径写错时也会绿 —— 这是一条假阳性的断言

  # 后:两种未命中各有各的答案
  assert_eq(resp.status, 405, "POST on a GET-only route")
  assert_eq(String(resp.headers.get("Allow")), "GET", "the header names what would work")
  ```

  三点口径写在实现里,迁移动作之外也值得知道:`Allow` 把 **raw 车道也算进去**(`app.raw_get` 注册的路径
  同样算「存在」);同一个动词只列一次;顺序是规范化的(`GET, POST, DELETE`)而不是注册顺序,所以
  同一份路由表给出的头部逐字节不变。`app.any` 注册的路径不受影响 —— 通配命中一切动词,轮不到 405。
  **HEAD 是唯一的例外**：Nova 没有隐式的 `HEAD → GET` 映射（`app.head` 是单独注册，与本次无关），因此
  GET-only 的路径挨 `HEAD` 拿到 `405` + `Allow: GET`；要让 HEAD 可用，显式注册 `app.head(path, handler)`。

- **框架自己的错误默认变成 RFC 9457 `application/problem+json`（默认形状变了）**：过去不挂任何
  中间件时，各处给的是各自手写的 JSON —— 异常处理器 `{"status":404,"detail":"..."}`、recovery
  `{"error":"Internal Server Error"}`、限流 `{"error":"Too Many Requests"}`、CSRF
  `{"error":"CSRF token missing or invalid"}`、校验 `{"detail":[...]}`、路由不匹配的 404 连 body 都没有。
  `ProblemDetailsMiddleware` 能把「流经它这一层」的这些 body 统一成 problem 文档，但**装错顺序就有
  改写不到的响应** —— 所以只要靠 opt-in 中间件，就永远管不到比它更外层的拒绝。

  现在统一的是**生产端**：四处都改为自己产出 problem 文档，不挂中间件也是。

  | 错误 | 改前 | 改后 |
  | --- | --- | --- |
  | 404 / 405 路由不匹配 | 空 body（或 `{"status":404,"detail":...}`） | `{"type":"about:blank","title":"Not Found","status":404,"detail":"No route matches GET /nope","instance":"/nope"}` |
  | 422 校验 | `{"detail":[{"loc":[...],"msg":"...","type":"..."}]}` | 同一份数组挪进 `errors` 扩展成员，单条时 msg 也进 `detail` |
  | 500 `Recovery` | `{"error":"Internal Server Error"}` | problem 文档，`include_detail=True` 时才带 `detail` |
  | 403 CSRF / 429 限流 | `{"error":"..."}` | problem 文档；`Retry-After` / `Allow` 等头原样保留 |

  **客户端要改**：解析错误体的那一处。以往读 `["detail"]` / `["error"]` 的地方改读 `["detail"]`（字段名
  统一了，不再是三种），401/403/429 各自的 `Retry-After` / `WWW-Authenticate` / `Allow` 头不受影响。

  **服务端通常不用改**：路由、handler、`add_exception_handler` 都一行不动。**handler 手写的响应体也
  不会被改动** —— 统一的是「框架的错误」，应用自己写的 `return json('{"error":"..."}', 400)` 出去什么样
  还是什么样（要连它一起统一，照旧挂 `ProblemDetailsMiddleware`，它的职责从「开启」翻转成了「改写」）。

  **不想改客户端就回退**：一句

  ```mojo
  app.use_legacy_error_bodies()   # 装 LegacyErrorBodiesMiddleware + 给 handler 下形状标志
  ```

  它做两件事，因为错误出自两个地方：中间件改写链路上的那些，`app.legacy_error_bodies` 标志负责 404
  —— 路由不匹配由管道 terminal 回答，terminal 是 `raises thin`（连一次字符串拼接都干不了），body 只能在
  最外层中间件返回**之后**由 dispatcher 补上，链内的中间件碰不到它。

  回退的诚实边界：**1.x 从来没有单一形状**，所以「旧行为」也还原不成一个东西。回退给的是统一形状
  `{"status": N, "detail": ...}`（校验例外，它原来的 body 就是那个数组）。要某条路径逐字节复刻旧状的，
  用 `add_exception_handler` 自己接管那个状态码。

  附带一个变好的副作用：形状**不再由装配顺序决定** —— CSRF 的 403 自己就是 problem 文档，装在
  `ProblemDetailsMiddleware` 内侧或外侧产出的 body 逐字节相同。



### 1.0.0（0.x 阶段收口;自此仅 MAJOR 破坏）

- **`background_sse_stream` → `sync_sse_stream`（`nova.http.sse`）**：旧名暗示后台线程,实际同步跑完 producer 才返回(与 `nova_sse_stream` 同构、多了 content_type 控制)。改名后语义显式——同步填充 SSE 流。真后台(handler 返回后由 Python 线程持续填充)请用 `nova.http.streaming.background_stream_response`。迁移:全库搜 `background_sse_stream` 改为 `sync_sse_stream` 即可,签名与行为不变。

- **WebSocket 房间改事件驱动 hub 模型（`nova.ws.WsRoom`，随 flare 0.2 落地，DS-1 拍板）**：房间不再基于「阻塞连接 handler + Python 队列的协作 drain」模式,改为 flare 0.2 并发 hub 上回调内使用的纯 Mojo 房间——成员以 hub `peer_id` 标识、`broadcast` 直接推送(deliver-or-drop,无 `drain`)、断连在 `on_close` 自动退房。旧协作 API 移除:`join(mut conn)` / `leave(mut conn)` / `drain(mut conn)` / `broadcast(msg, exclude_sender=...)` 不再存在;`broadcast_to_room(room_id, msg)` 全局函数移除(纯 Mojo 房间无进程级状态来源)。迁移:旧 handler 迁移为 `WsHubHandler`(on_open 里 `room.join(hub, peer_id)`、on_message 里广播、on_close 里 `room.leave(peer_id)`),示例见 docs/websockets.md「事件驱动房间」;跨线程推送改用线程安全的 `WsHubRef.send_text` / `broadcast_text`。

### 0.10.0

0.10.0 是首个包含**破坏性变更**的版本(生产加固与架构债务清理的代价)。升级时请重点核对本节。

- **请求体大小限制默认化**(行为变更,防 DoS):`Nova` 的 `max_body_size` 默认从「无限制」改为 **10 MiB**,请求体超限返回 413。需要处理大请求的应用显式调用 `set_max_body_size(-1)` 恢复无限制(或按需调大)。
- **`json()` 响应默认加 `X-Content-Type-Options: nosniff`**(行为变更,防 JSON 劫持):此前需显式启用 SecurityHeaders 才有;现在所有 `responses.json()` 快捷响应默认带该头。若应用有反向断言(如测试「不存在 nosniff」)需同步更新。
- **`Nova.mcp()` 移除,改 `mcp_mount()`**(API 变更,解除 app↔mcp 循环依赖):应用代码 `var app = Nova(); ... app.mcp(...)` 改为 `mcp_mount(app, path, server^)`(函数从 `nova` 顶层导入)。同步解锁的顶层新导出:`mount_oauth(app)` / `mcp_set_oauth_required` / `pkce_pair` / `pkce_challenge`。
- **`flare.http` 直接 import 收敛到 `nova.http`**(import 迁移):全仓库 60+ 文件的 `from flare.http import ...` 改为 `from nova.http import ...`(公共原语类型同一,re-export 零开销)。**SSE 例外**:`from nova.http.sse import ...` 显式加载(`nova.http.__init__` 刻意不 re-export sse,避免包初始化循环)。
- **observability / orm 导出面收敛**(import 迁移):`nova.observability.__init__` 只保留公共 API(类型/中间件/官方入口 `MetricsMiddleware`/`HealthRegistry`/`TraceMiddleware`/`OtlpExporter`/`liveness_handler`/`readiness_handler`/日志公共面/`otlp_export_now`);底层 `metrics_*` / `health_*` / `trace_*` / `fields_of*` 原始操作函数**退回子模块** `nova.observability.metrics` / `health` / `trace` / `logger`。`nova.orm.__init__` 移除私有符号 `_mig_to_py_dict`(回归 `nova.orm.migration`)。若应用从顶层 import 了这些底层函数,请改为从子模块导入。
- **可信代理支持**(新增,非破坏):`Nova.set_trusted_proxies(List[String])` + `NovaRequest.client_ip()` / `peer_ip()`。默认无 trusted 时 `client_ip()` 直接返回 peer 并忽略 `X-Forwarded-For`(防伪造)。反代部署请配置 trusted 列表,否则取不到真实客户端 IP。
- **优雅关闭**(新增,非破坏):`Nova.run(..., graceful_shutdown_ms=...)` 停止收新请求 → 排空 in-flight → 退出。生产部署建议显式设置。
- **benchmark 门禁**(开发者相关):`bench.py` 改为 `--samples 5 --warmup 1000` 取中位数,并新增相对基线 `--max-drop 30%` 硬失败。本地基准流程见 `tests/bench.py --baseline`。
- **注释语言统一 / 资源所有权契约**:纯注释与文档性变更,零行为影响;资源 `close()` 语义按「独占型 / 共享型」契约文档化(见 CHANGELOG)。

### 0.9.0

- **GraphQL over HTTP**(纯增量):`GraphQLHandler(schema).register_routes(app)` 挂载 `POST/GET /graphql`。无破坏性变更。
- **OTLP 版本单一来源**(修复):`telemetry.sdk.version` 改读根目录 `VERSION` 文件,不再硬编码。无应用侧改动。

### 0.8.0

- **Datastar SSE 超媒体**(纯增量):`nova.datastar` 的 `patch_elements` / `patch_signals` 直接生成 Datastar 1.0 协议事件。无破坏性变更。
- **HTTP/3 (QUIC)**(新增能力):`Nova.run(..., http3=True)` 额外起 UDP/QUIC 监听(默认同端口)。QUIC 强制 TLS,必须配置 `ssl_certfile` + `ssl_keyfile`(证书须 CA 签名含 SAN)。
- **Redis 任务队列 / 响应缓存**(新增能力,资源纪律):`TaskBroker` / `QueueWorker` / `RedisResponseCache` 均为**独占型资源**,必须显式 `close()`(Mojo move 语义下自动析构会双重 close fd)。新增 `nova.tasks.RedisClient`(纯 Mojo RESP)。
- **DevTools**(新增能力):`DevTools.install()` + `DevTools.register_routes(app)` 挂载 `/__nova__/*` 五个 JSON 端点。

### 0.7.0

- **生产缺口闭环**(2026-08-27,全部为纯增量,无破坏性变更):①`nova.concurrent.run_blocking` 阻塞 handler 线程池隔离(基于 Flare `block_in_pool`,`MAX_BLOCKING_POOL` 共享上限);②`nova.events.CrossProcessBus` 跨 worker UDP 组播事件广播(at-most-once,适用于 WS 房间/SSE tick/缓存失效信号);③`nova.tasks.TaskScheduler` Cron/定时间隔调度(`add_every`/`add_cron`,五段 cron,内部 `ThreadPoolExecutor`);④`nova.http.sse` SSE 断点续传(`sse_event_with_id`/`sse_resume_id`/`SseReplayBuffer`,`Last-Event-ID` 头已加入请求透传白名单);⑤`nova.gateway.WSGIApp`/`ASGIApp` 网关桥(PEP 3333 + ASGI 3.0,桥回 `flare.Response`);⑥`nova.orm.SQLiteFFIDriver` 纯 Mojo SQLite FFI 驱动(零 Python 依赖,`executemany` 零 Python 调用快速路径,10k 行 14.9ms;JIT 无法解析 libsqlite3 符号,须 `mojo build -Xlinker -lsqlite3`)。

### 0.6.0

- **Agent 栈 P0/P1/P2 全线闭环**(2026-08-26):`nova.agent` 新增 `AgentEventSource` SSE 流式输出与 HITL(人工审批,`approval_prefix`)、`AgentSession` 会话持久化(`session.mojo` + `store.mojo`)、`AgentToolkit` 工具集、`AgentPipeline` 流水线、`MultiAgentOrchestrator` 多智能体编排,以及 HTTP 层 `agent/http.mojo`(SSE 订阅者按身份退休,断连零泄漏)。对已有应用为纯增量,无破坏性变更。
- **全链路 UTF-8 修复**(正确性修复,应用侧收益):`NovaRequest.body_text` 不再把非 ASCII 字节替换为 `?`(此前中文/emoji JSON 请求体必然损坏);错误响应 detail、JWT 工具函数、SSE 帧负载、OpenAPI 生成等 9 处逐字节 `chr()` 双重编码全部改为字节区间整段复制。依赖 `json >= 0.1.1`(UTF-8 字节精确)。**注意**:若应用曾为规避双重编码写过 workaround(如手动 `encode("latin-1")`),升级后应删除。
- **CLI Runner 改走 libc `system(3)`**(`nova.cli`):shell 命令执行不再经 Python hop,行为一致。
- **SSE 帧格式(源自 0.5.5,消费方需适配)**:`nova.llm.provider.chat_to_sse_stream` 不再透传上游 OpenAI chunk,而是逐帧提取 `delta.content` 重组为 `data: {"content":"..."}` 帧(role/usage/`[DONE]`/空帧丢弃)。直接消费该流输出的客户端需按新帧格式解析;非流式 `chat_to_sse` 与 `/api/chat` 不受影响。

### 0.5.0

- **分发模式**:`nova` 包不再随附 246 个源码文件,改为分发三个预编译 `.mojoc`(flare/json/nova)与 `std.mojoc` 同一模式。用户环境编译时间从分钟级降到秒级,且不暴露框架源码。对应用作者:导入方式完全不变,无需改代码;仅需注意编译时使用 `-I src` 的本地开发方式改为「直接编译、由包自带预编译产物」。
- **新增(无破坏)**:`nova.observability.otlp`(OTLP/HTTP 零 SDK 导出)、`nova.orm.async_engine.AsyncEngine`(基于 asyncpg 的异步 PostgreSQL 引擎)。AsyncEngine 依赖 `pip install asyncpg`,非 pixi 依赖;测试无 asyncpg 或无可达 PostgreSQL 时自动跳过。

### 0.4.x

- **版本单一来源**:版本号只维护在根目录 `VERSION`,`pixi.toml` 与 README 徽章同步。应用侧无需改动,但 CI 脚本若硬编码版本号需要改为读取 `VERSION`。
- **CI 门禁**:新增全库零警告门禁 `scripts/zero_warning_gate.sh`。若应用 vendor 了 flare/json 并自行编译,需保证 0 弃用警告。
- **测试任务名修正**:`test-websocket` 指向 `tests/test_wsroom.mojo`(此前指向不存在的文件);run_tests.sh section 编号重排为 1-55。

### 0.3.x

- **多 Worker 运行时**:新增三种模式——单进程(默认)、`--worker`、`--workers N`(master 监督 + SO_REUSEPORT 内核级连接分发)。单进程模式行为与 0.2.x 完全一致,应用代码无改动。若部署到 systemd/Docker,可参考 `deploy/nova.service` 的 `--workers` 用法。

### 0.2.x

- 0.1.x → 0.2.x 无已知破坏性变更。新增 MCP / A2A / LLM Provider / 可观测性 / TLS + HTTP/2 均为纯增量。

## 四、Mojo 1.0.0 语言迁移(应用代码)

0.5.0 要求 Mojo 1.0.0 final。若应用代码是从 1.0b2 或更早版本迁移而来,以下语法变更会直接影响编译(0.5.0 迁移时全库实测,均为机械性替换):

### 4.1 指针与内存 API

- `UnsafePointer` 更名为 `Pointer`;`alloc` 更名为 `unsafe_alloc`(自 `std.memory.alloc` 导入)。
- **指针偏移**:`p + n`(运算符重载 `Pointer.__add__`)已弃用,改 `p.unsafe_offset(n)`。注意 `unsafe_offset` 按元素偏移(`Pointer[UInt8]` 的元素偏移等于字节偏移,`Pointer[Int]` 则按 8 字节)。
- `p[i]` 读取改为 `p.unsafe_offset(i)[]`;写入改 `p.unsafe_offset(i).unsafe_write(v)`。
- `bitcast` 更名为 `unsafe_bitcast`。
- 析构:`def __del__` 更名 `def __deinit__(deinit self)`;trait `ImplicitlyDeletable`/`ImplicitlyDestructible` 统一为 `Deinitable`(prelude 内建,免 import)。

### 4.2 语言语义

- `Copyable` 已隐含 `Movable`,多余的 `& Movable` trait 组合需移除。
- 闭包参数一律标注 `raises thin`;`thin` 闭包不能捕获环境,捕获环境的需求需改为模块级函数。
- `try` 块内声明的 `var` 在块外不可见,需在 `try` 前预声明。
- `PythonObject()` 不能作默认参数值,改用 `Optional[PythonObject] = None` 并在函数体内构造。
- `Python.evaluate` 只执行单表达式;多语句用 `exec(code_str, ns)`;写文件用 `builtins.open`。

### 4.3 GPU(如使用 MAX Engine)

- `std.gpu.host` 整体移入 `max.gpu.host`(DeviceContext / DeviceBuffer / HostBuffer);`barrier`、`block` 同理从 `std.gpu` 移入 `max.gpu`。
- `trait_downcast` 在 1.0.0 已弃用:替代方案为在 `conforms_to` 分支内直接调用 trait 方法,或反射字段遍历时用 `comptime assert conforms_to(type_of(field), _Base)` 提供 trait 证据后再取字段指针。

### 4.4 编译注意

- `-D ASSERT=` 的合法值为 `none` / `warn` / `safe` / `all`(`unchecked` 不存在)。
- 重模块首次编译(JIT)较慢(可达数分钟),CI 建议先 `mojo build` 再运行测试;后台编译用 `< /dev/null > log 2>&1 &` 避免挂起。
- 弃用警告的暴露时机:单文件编译测不全;`mojo precompile` 只做类型检查、不实例化方法体,方法体内的弃用警告需通过实际引用(测试或 gate 探针)触发。

## 五、迁移自检清单

- [ ] `pixi.toml` 中 `mojo>=1.0.0`,`pixi install` 后 `mojo --version` 确认
- [ ] 全库无 `UnsafePointer` / `alloc` / `__del__` / `p + n` 残留(grep 验证)
- [ ] 全库无 `from flare.http import`(应已改为 `from nova.http import`;SSE 为 `from nova.http.sse import`)
- [ ] 无 `Nova.mcp(` 调用(应改为 `mcp_mount(app, path, server^)`);observability 底层函数改从子模块导入
- [ ] 上传/流式接口按需检查 `max_body_size`(默认 10 MiB,超限 413;大请求 `set_max_body_size(-1)`)
- [ ] `pixi run test` 全量通过(确认收尾打印 `ALL TESTS PASSED` 且 failed 为 0 —— **不要对某个写死的 passed 数字**,基线会随版本增长:这里曾长期写着 84,实际早已是 129)
- [ ] `scripts/zero_warning_gate.sh` 通过(0 弃用警告)
- [ ] 独立应用按 `getting-started.md` 方式 B 在干净环境 `pixi add nova` + 编译通过
- [ ] `VERSION` 与 `pixi.toml` 版本一致

## 相关文档

- [安装与起步(方式 B 独立应用)](getting-started.md)
- [发布流程](release.md)
- [版本记录](version.md)
- [完整变更明细](https://github.com/mojothon/nova/blob/main/CHANGELOG.md)
