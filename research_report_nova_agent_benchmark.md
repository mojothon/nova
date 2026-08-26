# nova Agent 能力栈评估:对比 bellows / FireClaw / Mojoflow 的差距与升级路径

## Executive Summary

nova 已经具备一个相当完整的 native-Mojo agent 协议栈:多步 ReAct 工具循环、真流式 SSE、MCP 与 A2A 双向支持、零 Python SDK 依赖(105 个 .mojo 纯手工实现)、以及超越同类框架的可观测性(W3C TraceContext/Prometheus/OTLP)、成本记账、HITL 审批循环与 SQLite 持久化。对照"A native-Mojo agent framework on a from-scratch async I/O stack (tool loop, structured/typed output, streaming, MCP + A2A as client and server)"这一基准(即 bellows 的定位声明),nova 七项中五项强具备、两项不达标:结构化/类型化输出是硬缺失(全库无 response_format/JSON Schema 校验与 Mojo 类型映射),单 agent 内工具调用为串行、agent 的 HTTP stream 端点为缓冲实现、MCP 服务端 SSE 长连接非真流、底层异步 I/O 依赖 vendored flare 库而非自研。与三个参考框架相比,nova 在生产级能力(可观测性、成本、HITL、持久化)上显著领先,但缺 bellows 的并行工具调用与结构化输出自纠、缺 FireClaw 的内置工具集与权限模型。核心结论:nova 距离目标只差"structured/typed output"这一项硬能力和若干协议深度的打磨,补齐后即为当前 Mojo 1.0.0 稳定版生态中能力最完整的 agent+web 一体化框架。

## 背景:评估基准与对比对象

用户引用的能力描述 "A native-Mojo agent framework on a from-scratch async I/O stack (tool loop, structured/typed output, streaming, MCP + A2A as client and server)" 正是 bellows 仓库(https://github.com/i2y/bellows)的定位声明,因此本次评估以 bellows 宣称的能力为对照基准,同时引入 FireClaw(Claw Code 的 Mojo 净室重实现)与 Mojoflow(AI-native 全栈 Mojo 框架)作为补充参考。评估方法:nova 侧基于对 `src/nova/` 下 agent/llm/mcp/a2a/http/observability 模块的源码逐项盘点;三个框架侧基于 GitHub 源码与文档抓取(含 GitH、ub API 核验活跃度)。需要说明:bellows 基于 Mojo 1.0.0b2(2026-07-12 创建、单 commit、0 star 的验证型项目),FireClaw 实际完成度约 40-50%(README 宣称的 184+ 工具实为蓝图),Mojoflow 的 README 已被 audos 平台自动生成内容覆盖且处于社区资助申请阶段——三者的"宣称能力"与"实际达成"需分别对待。

## 七项能力逐项对比

下表为 nova 与三个参考框架在七项基准上的判定("具备"=实现且可用,"部分"=有实现但深度不足,"缺失"=无实现)。

| 能力基准 | nova (0.5.5, Mojo 1.0.0 final) | bellows (Mojo 1.0.0b2) | FireClaw (Mojo + Python bridge) | Mojoflow (信息有限) |
|---|---|---|---|---|
| native-Mojo(无 Python SDK) | 具备:agent/llm/mcp/a2a 全 Mojo 源码,仅胶水用 Python interop | 具备:单二进制,零 Python | 部分:计算密集路径 Mojo,HTTP/TLS/OAuth/WebSocket 走 Python bridge | 宣称全栈 Mojo,细节不可核实 |
| from-scratch async I/O | 部分:HTTP 应用层自研(FastAPI-like),底层 socket/TLS/HTTP2 依赖 vendored flare 库(71 处 from flare) | 具备:libuv 桥接自研 HTTP/1.1(~20万 req/s 单核)+ HTTP/2 h2c(h2spec 141/146) | 缺失:Mojo 原生异步在路线图,当前用 Python asyncio 桥接 | 未知 |
| tool loop | 具备:多步 ReAct(max_turns=8)+ role=tool 回喂 + HITL;单 agent 内工具调用串行,并行仅在多 agent fan-out(ThreadPoolExecutor) | 具备:多步 ReAct + 并行工具调用(线程池,实测 2x 加速) | 部分:工具分发/权限/hooks 架构在,但对话循环 HTTP 接线缺失 | 宣称 agent loops |
| structured/typed output | 缺失:全库无 response_format/JSON Schema 校验;工具结果以纯文本 JSON 回喂 | 具备:schema().str().num() 链式构建 + FromJSON 映射 Mojo struct + 不符 schema 自动重试自纠 | 部分:ToolSpec 带 JSON Schema input_schema | 未知 |
| streaming | 具备:chat_stream/chat_to_sse_stream 真逐帧(flare HttpDownload);HTTP 层 SSE/NDJSON/心跳齐备;但 agent 的 HTTP stream 端点是缓冲的(跑完才发) | 具备:SSE 客户端逐 token 回调 + 服务端 serve_sse 实时推送 | 具备:Anthropic API 客户端 + SSE 逐 token(经 Python 桥接) | 未知 |
| MCP client + server | 具备(部分):server POST JSON-RPC 2.0 完整(tools/resources/prompts 三通道);client connect/list/call/read/ping。短板:server SSE 长连接非真流(只发一条通知即关)、resources/templates/list 定义未实现、client 无连接池 | 具备:client(MCPClient 消费任意 MCP server 工具)+ server(Agent 作为 MCP 工具被真实 Claude Code CLI 调用) | 具备(宣称):stdio/WebSocket/HTTP 三传输 + OAuth PKCE,但 PARITY.md 显示客户端管线仍 partial | 未知 |
| A2A client + server | 部分:client 完整(A2AClient fetch_card/create/send/get/poll + 可作为 agent tool 经 call_agent 路由);server 业务对象完整(A2AAgent 全任务生命周期 + SQLite 持久化),但 HTTP 暴露依赖上层 register_agent,pushNotifications/streaming 未深入 | 具备:client(A2AClient 委托子任务并 as_tool 接入工具箱)+ server(A2AAgentServer,Agent Card + JSON-RPC message/send) | 缺失:无 A2A 协议支持(仅工具内 agent 编排) | 未知 |

## nova 的能力盘点(源码证据)

### 已强具备的部分

tool loop 是 nova 最成熟的模块(`src/nova/agent/agent.mojo`,41KB):标准多步 ReAct 循环,`run_stream` 内 `for turn in range(self.max_turns)`(默认 8),每轮检查 `finish_reason == "tool_calls"`,以 `role="tool"` 消息回喂,中间结果通过 `List[Message]` 跨轮携带,并有 `trace`/`audit_log`(AgentTurn 含 timestamp/duration/decision)做工具级审计。HITL 审批循环完整:approval resolver 支持 approve/reject/wait,`wait` 时以 `approval_prefix()` 暂停,配套 `POST /agent`(202 + 审批接口)、`GET /agent/events`(独立审批事件总线,SQLite 可重放)、agent_status/task 轮询端点。

LLM 层(`src/nova/llm/provider.mojo` + `extra.mojo`)是 from-scratch 实现的 OpenAI/Anthropic 双线格式客户端:手工映射 wire format、原生解析两家的 SSE 并跨帧重组流式 tool_calls(`_tool_acc_merge`)、`chat_to_sse_stream` 经 `ContentDeltaSseSource` 逐帧透出增量。`extra.mojo` 提供 `ChatProvider` trait、泛型 `FallbackProvider[P0,P1]` 主备切换、5 个 vendor 工厂(deepseek/qwen/gemini/mistral/ollama)、`estimate_tokens` 与 `CostLedger`(12 模型定价的美元成本记账,agent 层复用)。

MCP 双向(`src/nova/mcp/server.mojo` + `client.mojo`):服务端 JSON-RPC 2.0 dispatch 完整,initialize/ping/tools/resources/prompts 全通道,工具注册接受 Python callable handler,带 `_invoke_handler` 超时控制;资源通道做了防路径穿越、白名单与工厂机制。客户端支持 connect/list_tools/call_tool/list_resources/read_resource/ping/request,记忆并回显 `MCP-Session-Id` header。

可观测性是 nova 相对所有参考框架的独有优势(`src/nova/observability/`):Zero-SDK W3C TraceContext(traceparent/tracestate 解析与构建)、Prometheus metrics(counter/gauge/histogram + Middleware + handler)、NDJSON 结构化日志、OTLP/HTTP exporter 一应俱全——而 bellows 的 README 诚实清单明确"无依赖注入、无可观测性/使用追踪"。

### 差距清单(按严重度排序)

第一,结构化/类型化输出硬缺失。全源码对 `response_format`/`json_schema`/`structured_output` 零命中,`ChatRequest` 无 response_format 字段,工具结果以纯文本 JSON 字符串回喂且无 schema 校验。这是与 bellows 最直接的能力差——bellows 有 `@fieldwise_init struct Weather(FromJSON)` + `schema().str("city").num("temp_c")` 链式构建 + 模型跑偏自动重试自纠。缺少它意味着:无法保证模型输出符合类型约束、解析错误要到运行时才暴露、没有"重试纠正"这一可靠性机制。

第二,单 agent 内并行工具调用缺失。`agent.mojo` 的 `run_stream` 对单轮多个 tool_calls 用 `for i in range(len(reply.tool_calls))` 串行执行;并行只存在于 `multi.mojo` 的 `MultiAgentOrchestrator._execute_plan`(ThreadPoolExecutor)的子 agent 级 fan-out。bellows 已实测并行工具调用带来约 2x 加速(两个 400ms I/O 工具),且对 MCP/A2A 网络扇出场景收益更明显。

第三,agent 的 HTTP stream 端点是缓冲实现。`agent/http.mojo` 的 `POST /agent/stream` 文档明确注明当前是缓冲实现(agent 跑完才发),非逐帧真流;而 LLM 层 `chat_to_sse_stream` 已是真流,缺口在 agent 循环到 HTTP 层之间。

第四,MCP 服务端 SSE 长连接非真流。`server.mojo` 的 `mcp_handler_get` 只发一条固定 `notifications/message` 通知后立即 `ch.close()`,没有真正的 server→client 会话通知流;`resources/templates/list` 常量已定义但 dispatch 未实现;client 无连接池;JSON-RPC 错误码面较窄。

第五,A2A 的流式方向未深入。客户端经 `call_agent` 工具路由到 peer 是 poll 模式(create_task + 50ms×60 轮询)而非 streaming/pushNotifications;A2AAgent 服务端的 HTTP message/send 路由依赖上层 `register_agent` 接线。

第六,底层异步 I/O 依赖 flare 而非自研。nova 的 HTTP 层是 FastAPI-like 封装,真正的 reactor/socket/TLS/HTTP2 来自 vendored flare 库。这不影响"agent 框架"定位(flare 同样是纯 Mojo),但与 bellows 的"从零实现 HTTP/1.1 + HTTP/2 + TLS"相比,"from-scratch async I/O stack"的表述需要限定为"应用层自研、协议层复用 flare"。战略上这不一定是劣势——flare 由 Modular 维护且随 Mojo 演进,缺点是 flare 历史上出现过 Mojo 1.0 兼容性缺陷(记忆中有 4 类编译错误需修复的记录),nova 对编译器升级的暴露面比 bellows 小得多。

## 三个参考框架的可借鉴点

bellows 的可借鉴点集中在三处:并行工具调用(线程池并发执行单轮多 tool_calls 后一次性回填,已实测加速);结构化输出自纠(schema builder 链式 API + FromJSON trait 映射 + 失败自动重试);Agent-as-MCP-tool(把整个 Agent 包装为 MCP 工具,真实 Claude Code CLI 可直接调用编译后的 Mojo 子 agent——这是 nova 目前缺的对外集成姿势)。其"同步 run() + 异步 run_agent_async() 双 API"也值得参考。需要注意 bellows 基于 Mojo 1.0.0b2,其 `_suspend_async`/resume handle bitcast 桥接方案依赖旧编译器行为,迁移 1.0.0 final 有语法代差成本——这恰好是 nova 已占据的位置(nova 全家已跑在 1.0.0 final 上)。

FireClaw 的可借鉴点:三层权限模型(只读/工作区写入/完全访问 + 按名称/前缀的工具禁用列表 + 工具执行前后 hooks 中间件拦截)是 agent 安全设计的完整范式;会话持久化与压缩(跨重启保存/恢复);token 成本追踪(按模型定价分解);配置层级(workspace > 本地设置 > 环境变量 > CLI 标志);以及 Python bridge 隔离策略(每个桥接模块对外呈现纯 Mojo 接口,Mojo 类型进/出,其他包禁止直接 import Python)。但其完成度仅约 40-50%(12/184 工具、命令多数存根、API 层 HTTP 接线缺失),且存在 Claw Code 知识产权争议背景,借鉴时应取其架构思想而非代码。其"计算密集路径用原生 Mojo、I/O 密集路径用 Python 桥接"的混合策略,与 nova 的纯 Mojo 路线是两种哲学,nova 的纯 Mojo 在单二进制部署和确定性析构上更彻底。

Mojoflow 的信息可信度最低:README 被 audos 平台自动生成的同步说明覆盖(不含任何框架信息),主要信息来源是作者在 Modular 论坛的自荐帖(AI-native 全栈:HTTP 路由 + LLM 调用 + agent loops + 声明式 UI + CLI),项目处于社区资助申请阶段且未获批,功能细节无法从代码核实。其"一个语言搞定全栈"的定位与 nova 有理念重叠,但无可借鉴的具体实现;需注意同名项目 johngrimes/mojoflow(agentic 编码 workflow skills,与 Mojo 无关)造成的混淆。

## 升级与升华路径

### P0:补齐硬差距(直接决定能否宣称具备完整能力)

1. 结构化/类型化输出。在 `llm/types.mojo` 的 `ChatRequest` 增加 `response_format`(json_schema 模式),实现 schema builder(链式 `str()/num()/integer()/array()/object()` API,可参考 bellows 与 FireClaw 的 ToolSpec input_schema);提供 `FromJSON`-style trait 让用户以 `@fieldwise_init struct` 声明目标类型;模型输出校验失败时自动重试(建议 2-3 次,带 last_error 提示)。同时给工具调用结果加 schema 校验,替换现在纯文本 JSON 回喂。

2. 单 agent 内并行工具调用。`agent.mojo` 的串行 for 循环改为并发执行(可复用 nova 已有的 Python ThreadPoolExecutor 模式或 `tasks/` 模块),单轮多 tool_calls 全部完成后一次性回填。对 MCP/A2A 远程工具扇出收益最大(网络往返重叠)。

3. agent 层真流式。将 `POST /agent/stream` 的缓冲实现改为逐帧:agent 循环内把每轮 LLM delta 经 `chat_to_sse_stream` 链路实时推给 SSE 通道,工具调用与最终结果以结构化事件(如 `data: {"type":"tool_call"...}`)穿插。nova 的 LLM 层已是真流,这是打通最后一跳的工程问题。

4. MCP 深度补全。服务端实现真正的 SSE 长连接(server→client 通知流,可参考 `HeartbeatSseChannel` 心跳机制);补 `resources/templates/list` dispatch;client 加连接池与复用;扩展 JSON-RPC 错误码面。

### P1:生产级增强(把已有的强项补齐为闭环)

5. agent 运行自动埋点:把 `trace.mojo`/`metrics.mojo` 接入 agent 循环(每 turn 的 span、工具调用延迟直方图、token 成本 metric),让 `CostLedger` 与 W3C trace 贯通——这是 nova 相对 bellows 的差异化护城河,应做深。

6. A2A pushNotifications/streaming 方向补全:客户端增加 streaming 模式(替代纯 poll),服务端补 `message/stream` 与通知推送,并固化 A2AAgent 的 HTTP 接线为框架内建(不再依赖上层 register_agent)。

7. Agent-as-MCP-tool 与 Agent-as-A2A-tool:提供一行 API 把 Nova Agent 包装成 MCP 工具或 A2A skill,使 Claude Code/其他 MCP 客户端可直接调用 Mojo agent——这是 bellows 已验证的对外姿势,nova 借现成的 MCP/A2A 基础设施实现成本低。

8. MCP 认证与限流:OAuth PKCE(参考 FireClaw 的 oauth bridge)与请求限流,补 bellows 明示的"服务器认证、请求限制简陋"短板。

### P2:框架升华(差异化定位)

9. 内置原生工具集:定义 `Tool` trait(编译期静态分发,参考 FireClaw)+ 首批高价值内置工具(文件读写/glob/grep/Bash/WebFetch),让 agent 开箱即用而不仅是协议栈——FireClaw 的 184 工具蓝图对 nova 是"协议完备后自然生长"的路径。

10. 权限与安全模型:三层权限(只读/工作区写入/全访问)+ 工具黑名单 + pre/post hooks,这是 agent 落地到生产环境的必要条件,FireClaw 已有完整设计可借鉴。

11. 会话持久化与压缩:已有 SQLite 基础(任务、SSE 事件),扩展为完整会话历史 + token 预算压缩(借鉴 FireClaw 的 /compact)。

12. Agent SDK/客户端库:经 Python interop 导出 `NovaAgent` 给 Python 生态调用,或提供 TS/HTTP 客户端,扩大消费面。

13. 拥抱 Mojo 1.0.0 稳定版红利:Mojo 1.0(2026-08-12 发布)编译器已 Apache 2.0 开源、Python interop 提速约 12x、interior origins 防悬垂对长驻 agent 进程友好、`runtime.initialize_runtime()` 允许 C/C++ 宿主调用——nova 已是生态中少数完整跑在 1.0.0 final 的框架,应把"Mojo 1.0.0 稳定 API 上最完整的 agent+web 一体化框架"作为对外定位,而 bellows 的 b2 代码仍在迁移窗口内。

## 结论

nova 距离"A native-Mojo agent framework on a from-scratch async I/O stack"的完整声明,只差一项硬能力(结构化/类型化输出)与四项深度打磨(单 agent 并行工具、agent 层真流式、MCP SSE 长连接、A2A streaming),外加一项表述修正(异步 I/O 为"应用层自研 + flare 协议层",非完全 from-scratch)。在七项基准中,nova 的 tool loop、streaming、MCP 双向、A2A 客户端、native-Mojo 均已达"具备"级,且在生产级维度(可观测性、成本记账、HITL、持久化、多 agent 编排)全面领先三个参考框架——bellows 无任何可观测性,FireClaw 完成度 40-50%,Mojoflow 无可核实实现。战略上最值得强调的升华点是:Mojo 1.0.0 正式版已发布且编译器开源,nova 是当前生态中完整运行在稳定 API 上的最大规模 Mojo 框架(105 个 .mojo、60 项测试全绿),而 bellows 仍锁在 1.0.0b2 的 workaround 上;补齐 structured output 与并行工具调用后,nova 将成为 Mojo 生态中唯一同时具备"完整 agent 协议栈 + 生产级可观测性 + 稳定语言基线"的框架。

## Limitations

本报告对 nova 的评估基于源码盘点(未做端到端 agent 运行验证);bellows/FireClaw/Mojoflow 的能力判定主要基于其 README、PARITY.md 与 GitHub API 元数据,未经独立运行验证,其中 bellows 的验证结论与 FireClaw 的能力宣称均出自作者自述,Mojoflow 因 README 被覆盖只能依赖论坛自荐帖。三框架均为极早期项目(star 个位数、完成度 40-50%),其"宣称能力"与生产可用性之间有实质差距,本报告已尽力区分。

## References

1. [bellows - GitHub 仓库](https://github.com/i2y/bellows)
2. [bellows runtime.mojo (异步桥接源码)](https://raw.githubusercontent.com/i2y/bellows/main/src/bellows/runtime.mojo)
3. [bellows 仓库元数据 (GitHub API)](https://api.github.com/repos/i2y/bellows)
4. [FireClaw - GitHub 仓库](https://github.com/Eldergenix/FireClaw)
5. [FireClaw PARITY.md (实际完成度)](https://raw.githubusercontent.com/Eldergenix/FireClaw/main/PARITY.md)
6. [FireClaw tools/__init__.mojo (ToolSpec)](https://raw.githubusercontent.com/Eldergenix/FireClaw/main/packages/tools/__init__.mojo)
7. [Mojoflow - GitHub 仓库](https://github.com/Lyvena/Mojoflow)
8. [Modular 论坛 - Introducing Mojoflow](https://forum.modular.com/t/introducing-mojoflow-ai-native-full-stack-framework-for-mojo/2956)
9. [Mojo 1.0.0 Release](https://mojolang.org/releases/v1.0.0/)
10. [Claude Code 源码泄露深度技术分析 (iEasynote)](https://ieasynote.com/article/71/Claude+Code+源码洩漏：深度技術分析)
11. [微信文章 - Mojo 1.0 正式发布 (Modular AI)](https://mp.weixin.qq.com)
12. [微信文章 - LLVM 之父宣布 Mojo 1.0 发布,编译器全面开源 (虞大胆的叽叽喳喳)](https://weixin.sogou.com)
