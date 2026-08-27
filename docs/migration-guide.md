# 迁移指南 (Migration Guide)

本指南面向两类读者:一是把应用从 Nova 旧版本(0.1.x–0.5.x)升级到 0.6.0 的开发者;二是在 Nova 0.x 阶段跟随框架升级、需要同步更新应用代码的开发者。0.x 阶段按 SemVer 允许次版本间存在不兼容变更,本指南汇总这些变更与升级步骤,避免逐个版本排查。

完整变更明细见 [CHANGELOG.md](../CHANGELOG.md);版本策略与兼容性承诺见 [README 版本段](../README.md)。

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

## 二、升级步骤

1. 同步依赖:在 `pixi.toml` 中确认 `mojo>=1.0.0`(0.5.0 起要求 Mojo 1.0.0 final,不支持 1.0b2),`pixi install` 更新环境。
2. 若使用独立应用分发(方式 B,见 `getting-started.md`):重新 `pixi add nova` 拉取新版 conda 包,删除旧的 `.mojoc` 缓存后重新编译,秒级完成。
3. 对照下方「已知变更」清单逐项检查应用代码。
4. 跑全量测试:`pixi run test`(或 `tests/run_tests.sh`)。
5. 确认版本号单一来源:根目录 `VERSION` 文件与 `pixi.toml` 的 `version` 字段保持一致。

## 三、已知变更(按版本)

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
- [ ] `pixi run test` 全量通过(60 passed / 0 failed / 1 skipped)
- [ ] `scripts/zero_warning_gate.sh` 通过(0 弃用警告)
- [ ] 独立应用按 `getting-started.md` 方式 B 在干净环境 `pixi add nova` + 编译通过
- [ ] `VERSION` 与 `pixi.toml` 版本一致

## 相关文档

- [安装与起步(方式 B 独立应用)](getting-started.md)
- [发布流程](release.md)
- [版本记录](version.md)
- [Mojo 1.0.0 迁移评估报告](../research_report_mojo100_migration.md)
