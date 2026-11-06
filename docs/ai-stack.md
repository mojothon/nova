# AI Agent 栈 (AI Stack)

Nova 内置一整套 AI 协议栈：MCP（Model Context Protocol）、A2A（Agent-to-Agent）、LLM 多厂商 Provider 与 Agent 编排引擎。

## MCP Server / Client

`nova.mcp`：内置 JSON-RPC 2.0 分发器，支持 MCP Streamable HTTP 传输（2025 规范），tools / resources / prompts 全量。

```mojo
from nova.mcp import (
    McpServer, McpServerInfo, McpServerCapabilities,
    McpTool, ToolInputSchema, ToolInputProperty,
    mcp_mount,
)

var caps = McpServerCapabilities(tools=True)
var server = McpServer(McpServerInfo("MyTools", "1.0"), caps)

# 注册工具（handler 为 Python 函数）
var schema = ToolInputSchema()
schema.add_property(ToolInputProperty(
    name="name", type_name="string", description="Name to greet", required=True,
))
server.register_tool(
    McpTool(name="greet", description="Greet a user",
            input_schema=schema, handler_name="greet"),
    greet,
)

# 一键挂载 POST /mcp（JSON-RPC）与 GET /mcp（SSE）
mcp_mount(mut app, "/mcp", server^)
```

扩展挂载 `mcp_mount(app, path, server^)` 是推荐方式（`nova.app` 不静态依赖 `nova.mcp`，保持单向分层）；底层手动挂载 `mcp_init_server(server^)` + `app.post("/mcp", mcp_handler)` + `app.get("/mcp", mcp_handler_get)` 仍可用。OAuth 门禁：`mount_oauth(mut app)` 挂载 `/oauth/*`（RFC 7591 动态注册 + PKCE），`mcp_set_oauth_required(True)` 开启 Bearer 校验。

内置资源处理器：`file_resource_handler`（防路径穿越）、`sqlite_resource_handler`（SQLite 白名单）、`http_resource_handler`（HTTP 工厂）；`register_builtin_resources` 一键挂载。

客户端：`McpClient(url)`，`nova.mcp.client`。

> 完整 API 见 [MCP 服务](mcp.md)。

## A2A（Agent-to-Agent）

`nova.a2a`：`AgentCard` / `Task` / `TaskStatus` / `Skill` 类型，`A2AClient` 客户端，`A2AAgent(db_path="")` SQLite 持久化。

```mojo
from nova.a2a import A2AAgent, A2AClient, AgentCard, Task

var agent = A2AAgent(db_path="agents.db")
var client = A2AClient("http://127.0.0.1:8000/")
```

> 完整 API 见 [A2A 代理协议](a2a.md)。

## LLM Provider

`nova.llm`：统一 chat 接口，SSE 流式原生集成 Nova 响应系统。

```mojo
from nova.llm import OpenAIProvider, Message, ChatRequest

var client = OpenAIProvider(api_key="sk-...")
var msgs = List[Message]()
msgs.append(Message.system("Be concise"))
msgs.append(Message.user("What is Nova?"))
var resp = client.chat(ChatRequest(model="gpt-4o", messages=msgs))
print(resp.content)
```

- **Provider**：`OpenAIProvider` / `AnthropicProvider`（原生 Flare HttpClient，零 SDK）；`MaxEngineProvider`（本地 MAX Engine 推理，CPU 实测端到端可用）；`OpenAICompatProvider` + 5 个厂商工厂 `deepseek_provider` / `qwen_provider` / `gemini_provider` / `mistral_provider` / `ollama_provider`。
- **工具函数**：`chat_simple` / `chat_simple_stream`；`estimate_tokens` / `estimate_request_tokens`；`default_pricing`（12 个模型定价表）。
- **生产辅助**：`CostLedger` 成本台账（`CostEntry`）、`FallbackProvider` 故障切换、`ChatProvider` trait + `Fallbackable`。

流式到 Nova SSE：

```mojo
def handler(req) raises -> Response:
    var ch = provider.chat_to_sse(build_request(req))
    return stream_sse_response(ch^)
```

### 结构化输出（Schema 约束 + 类型化解码 + 自纠重试）

`nova.llm.structured`：用 JSON Schema 约束模型输出，并把结果直接解码为 Mojo 类型。

```mojo
from nova.llm import chat_structured, JsonSchema, Message, ChatRequest
from nova.llm.types import ChatResponse
from json.reflection import JsonDeserializable
from json.prelude import Value

struct Person(JsonDeserializable, Movable):
    var name: String
    var age: Int

    def __init__(out self, name: String, age: Int):
        self.name = name
        self.age = age

    @staticmethod
    def from_json_value(json: Value) raises -> Self:
        return Self(name=json["name"].string_value(), age=Int(json["age"].int_value()))

# 1) 链式构建 schema
var schema = (
    JsonSchema.object("Person")
    .prop("name", JsonSchema.string().min_length(1))
    .prop("age", JsonSchema.integer().minimum(0.0))
)

# 2) 调用：校验失败自动追加 schema+错误自纠重试，成功解码为 Person
var msgs = List[Message]()
msgs.append(Message.user("Extract the person from the text."))
var result = chat_structured[Person](
    client, ChatRequest(model="gpt-4o", messages=msgs), schema
)
print(result.value.name, result.value.age)   # 类型化结果
print(result.attempts)                       # 1 = 首轮通过, >1 = 自纠触发
```

- **`JsonSchema` 构建器**：`object` / `array` / `string` / `integer` / `number` / `boolean` / `null` / `enum` / `any_of` / `all_of`，加上 `prop(required)` / `min_length` / `max_length` / `pattern` / `minimum` / `maximum` / `exclusive_minimum` / `exclusive_maximum` / `min_items` / `max_items` / `unique_items` / `description` / `title`。
- **`ChatRequest.response_format`**：接受五种形式——空串、`"json_object"`、`"json_schema"`、裸 JSON Schema `{...}`、或完整 `{"type":"json_schema","json_schema":{...}}` 对象。
- **`chat_structured[T, P](client, request, schema, max_retries=3) -> StructuredResult[T]`**：附加 `response_format` → 校验输出 → 失败时把 schema + 精确校验错误追加为用户消息重试；`StructuredResult` 携带 `value`（解码结果）、`response`（原始响应）、`attempts`。
- **跨厂商**：OpenAI 原生 `response_format`；Anthropic 无原生字段，自动转为强制 `tool_use` 调用（`tool_choice`）；任何 `ChatProvider`（含 `FallbackProvider` / `OpenAICompatProvider`）都可用。

> 完整 API 见 [LLM Provider](llm.md)。

## Agent 编排

`nova.agent`：ReAct 风格 Agent，通过 MCP 服务器发现并执行工具。

```mojo
from nova.agent import Agent
from nova.mcp import McpClient

var mcp = McpClient("http://127.0.0.1:8000/mcp")
var agent = Agent(llm_url="http://127.0.0.1:9000/v1")
agent.add_mcp(mcp)
var result = agent.run("What is 1 + 2?")
print(result.content)
```

- **Agent 核心**：`Agent`（ReAct 循环）+ `AgentResult` / `AgentTurn` / `ToolCall`；`approval_prefix` 支持人工审批（HITL）。
- **HTTP 层**：`register_agent` / `register_pipeline` / `agent_handler` / `agent_approve_handler` / `agent_reject_handler` / `agent_status_handler`——审批流 + SSE 流式输出。
- **流水线与多智能体**：`AgentPipeline` 多步流水线；`MultiAgentOrchestrator` + `split_task_planner` / `text_concat_aggregator` 实现任务拆分-并行执行-结果聚合。
- **持久化**：`nova.agent.store` SQLite 会话与审计日志。
- **有界状态**：进程级 agent 状态两处有上界，均可在 cell 的 cfg 里调 —— 审批表 `approval_table_max`（默认 128，
  先淘汰最老的终态条目，全都在途才淘汰最老的 pending）、SSE 内存重放窗口 `sse_history_max`（默认 256；
  开持久化时订阅者仍从 SQLite 日志补齐，内存窗口只影响无持久化部署的重放条数）。并行 MCP 调用
  （`parallel_tools=True`）与串行路径同权限：带 `bearer_token` 时两个路径都发 `Authorization: Bearer`，
  `https://` 端点两个路径都支持。

## 测试

`pixi run test-mcp`、`pixi run test-mcp-client`、`pixi run test-a2a`、`pixi run test-llm`、`pixi run test-llm-anthropic`、`pixi run test-llm-extra`、`pixi run test-agent` 等。
