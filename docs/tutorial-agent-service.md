---
title: Nova + MCP/A2A：做一个可用的 agent 服务 | Build an Agent Service
description: 用 Nova 同时挂载 MCP tools 与 A2A AgentCard，写一个能被工具调用、能被其他 agent 发现的 HTTP 服务，附 curl 验证命令。
---

# Nova + MCP/A2A：做一个可用的 agent 服务 {#agent-service}

**English summary**: Mount MCP tools and an A2A AgentCard on one Nova app, then verify discovery and task creation with curl.

这篇教程把 Nova 内置的两种 agent 协议接在同一个 HTTP 服务上：

- **MCP**：让 LLM 客户端调用你的工具（tools/call）
- **A2A**：让其他 agent 发现你的能力（AgentCard）并创建任务

完整 API 参考见 [MCP 服务](mcp.md)、[A2A 代理协议](a2a.md) 与 [AI 栈概览](ai-stack.md)。

## 1. 服务骨架 {#skeleton}

先让 A2A 端点跑起来。下面是一份自包含程序：

```mojo
# nova-smoke
from std.python import Python
from nova import Nova
from nova.a2a import A2AAgent

def main() raises:
    """Run the agent service."""
    var app = Nova()
    var agent = A2AAgent("assistant", "http://127.0.0.1:8000/a2a")
    var handler = Python.evaluate(
        "lambda p, t: {'result': p.get('message', '')}"
    )
    agent.add_skill("echo", "Echo", handler, description="Echo a message")
    agent.mount(app, "/a2a")
    app.run(host="127.0.0.1", port=8000)
```

编译并启动：

```bash
pixi run mojo build -I src main.mojo -o agent-api \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" \
  -Xlinker -lpython3.14 -Xlinker -lsqlite3
LD_LIBRARY_PATH=.pixi/envs/default/lib ./agent-api
```

## 2. 验证 A2A 发现与任务 {#a2a-verify}

在另一个终端执行：

```bash
curl http://127.0.0.1:8000/a2a/card
curl http://127.0.0.1:8000/.well-known/agent-card.json
curl -X POST http://127.0.0.1:8000/a2a/tasks \
  -H 'Content-Type: application/json' \
  -d '{"message":"hello"}'
```

`POST /a2a/tasks` 返回 `task_id` 与状态；任务生命周期与 SSE 续传见[A2A 代理协议](a2a.md)，HTTP 端点的测试形状见 `tests/test_a2a_http.mojo`。

## 3. 加一个 MCP 工具 {#mcp-tool}

MCP 工具 handler 是一个 Python 函数，接收参数字典、返回内容块列表。把下面片段加到 `main()` 里 `app.run()` 之前：

```mojo
from nova.mcp import (
    McpServer, McpServerInfo, McpServerCapabilities,
    McpTool, ToolInputSchema, ToolInputProperty,
    mcp_mount,
)

var caps = McpServerCapabilities(tools=True)
var server = McpServer(McpServerInfo("AssistantTools", "1.0"), caps)
var py = Python.import_module("builtins")
var echo = Python.evaluate(
    "lambda args: [{'type': 'text', 'text': args.get('message', '')}]"
)
var schema = ToolInputSchema()
schema.add_property(ToolInputProperty(
    name="message", type_name="string",
    description="Text to echo", required=True,
))
server.register_tool(
    McpTool(name="echo", description="Echo a message",
            input_schema=schema, handler_name="echo"),
    echo,
)
mcp_mount(mut app, "/mcp", server^)
```

验证 tools/list：

```bash
curl -X POST http://127.0.0.1:8000/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
```

工具超时、SSE 订阅与 OAuth 见[MCP 服务](mcp.md)。

## 4. 接上 LLM {#llm}

工具只是能力，调度交给 LLM Provider。配置方式与多厂商 fallback 见 [LLM Provider](llm.md)；如果只需要把任务状态推给前端，用 A2A 的 SSE 端点就够，不必引入 LLM。

## 5. 上线前检查 {#checklist}

- AgentCard 的 `url` 必须是外部可达地址，不能写 `localhost`
- 任务持久化传 `db_path`，否则进程重启后任务丢失
- MCP 与 A2A 共用同一 origin 时，`/.well-known/agent-card.json` 只能有一个 Agent
- 用[生产部署](deployment.md)的多 Worker 模式前，先确认 SQLite 路径可写

想先看框架开销再决定协议组合，回到[与 FastAPI/Flask 对比](comparison.md)。
