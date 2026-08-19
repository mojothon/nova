# AI Agent 栈 (AI Stack)

Nova 内置一整套 AI 协议栈：MCP（Model Context Protocol）、A2A（Agent-to-Agent）、LLM 多厂商 Provider 与 Agent 编排引擎。

## MCP Server / Client

`nova.mcp`：内置 JSON-RPC 2.0 分发器，支持 MCP Streamable HTTP 传输（2025 规范），tools / resources / prompts 全量。

```mojo
from nova.mcp import (
    mcp_init_server, mcp_handler, mcp_handler_get,
    McpServer, McpServerInfo, McpServerCapabilities,
    McpTool, ToolInputSchema, ToolInputProperty,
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

mcp_init_server(server^)
app.post("/mcp", mcp_handler)
app.get("/mcp", mcp_handler_get)
```

内置资源处理器：`file_resource_handler`（防路径穿越）、`sqlite_resource_handler`（SQLite 白名单）、`http_resource_handler`（HTTP 工厂）；`register_builtin_resources` 一键挂载。

客户端：`McpClient(url)`，`nova.mcp.client`。

## A2A（Agent-to-Agent）

`nova.a2a`：`AgentCard` / `Task` / `TaskStatus` / `Skill` 类型，`A2AClient` 客户端，`A2AAgent(db_path="")` SQLite 持久化。

```mojo
from nova.a2a import A2AAgent, A2AClient, AgentCard, Task

var agent = A2AAgent(db_path="agents.db")
var client = A2AClient("http://127.0.0.1:8000/")
```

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

## 测试

`pixi run test-mcp`、`pixi run test-mcp-client`、`pixi run test-a2a`、`pixi run test-llm`、`pixi run test-llm-anthropic`、`pixi run test-llm-extra`、`pixi run test-agent` 等。
