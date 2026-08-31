# MCP 服务与客户端（`nova.mcp`）

Nova 内置完整的 Model Context Protocol (MCP) 支持：JSON-RPC 2.0 分发器 + MCP Streamable HTTP 传输（2025 规范），覆盖 tools / resources / prompts 三类能力，并提供 OAuth 鉴权、内置资源处理器与原生客户端。

## 快速开始

```mojo
from nova import Nova
from nova.mcp import (
    McpServer, McpServerInfo, McpServerCapabilities,
    McpTool, ToolInputSchema, ToolInputProperty,
    mcp_mount,
)

var app = Nova()

# 1) 声明能力与工具
var caps = McpServerCapabilities(tools=True)
var server = McpServer(McpServerInfo("MyTools", "1.0"), caps)

# 工具 handler 是一个 Python 函数：def handler(args_dict) -> list[dict]
var py = Python.import_module("builtins")
var greet = Python.evaluate(
    "lambda args: [{'type': 'text', 'text': 'Hello, ' + args.get('name', 'World') + '!'}]"
)

var schema = ToolInputSchema()
schema.add_property(ToolInputProperty(
    name="name", type_name="string",
    description="Name to greet", required=True,
))
server.register_tool(
    McpTool(name="greet", description="Greet a user",
            input_schema=schema, handler_name="greet"),
    greet,
)

# 2) 一键挂载：POST /mcp（JSON-RPC）+ GET /mcp（SSE）
mcp_mount(mut app, "/mcp", server^)
```

`mcp_mount(app, path, server^)` 是推荐方式：它把 tools/resources/prompts 序列化进共享状态，并同时注册 POST（JSON-RPC 调用）与 GET（SSE 事件流）两条路由。底层手动方式 `mcp_init_server(server^)` + `app.post(path, mcp_handler)` + `app.get(path, mcp_handler_get)` 仍然可用，二者等价。

## 服务端 API

### McpServer

`McpServer(server_info, capabilities, tool_timeout_ms=0)` 是配置构建器。`tool_timeout_ms` 限制每个 handler 的调用时长（tools/call、resources/read、prompts/get），超时以 `isError: true` 返回；`0` 表示不设限。

| 方法 | 说明 |
|------|------|
| `register_tool(tool, handler)` | 注册工具，handler 为 Python 函数 `def (args_dict) -> list[dict]` |
| `register_resource(resource, handler)` | 注册资源，handler 接收 `{"uri": ...}` 参数，返回资源内容列表 |
| `register_prompt(prompt, handler)` | 注册提示词，handler 接收 `{"name": ..., "arguments": ...}`，返回消息列表 |

注册时会自动打开对应能力位（`has_tools` / `has_resources` / `has_prompts`）。

### 类型

| 类型 | 说明 |
|------|------|
| `McpServerInfo(name, version)` | 服务标识 |
| `McpServerCapabilities(tools, resources, prompts)` | 能力声明 |
| `ToolInputProperty(name, type_name, description, required)` | 输入属性 |
| `ToolInputSchema` | 输入模式，`add_property()` 逐个添加 |
| `McpTool(name, description, input_schema, handler_name)` | 工具定义 |
| `McpResource(uri, name, description, mime_type, handler_name)` | 资源定义 |
| `McpPrompt(name, description, arguments, handler_name)` | 提示词定义 |

`handler_name` 为空时默认取 `name`（资源取 `uri`）作为分发键。

### 限流与通知

`mcp_set_rate_limit(requests_per_minute)` 为 MCP 端点设置全局限速，超限返回 429；`mcp_rate_limit_reset()` 清空计数。`mcp_notify(method, params)` 向所有 SSE 订阅者推送服务端通知（如工具列表变更）。

## 内置资源处理器

`register_builtin_resources(mut server, file_root="", sqlite_db="", enable_http=True, http_timeout_ms=10000)` 一键注册三个前缀模板资源：

| 资源 | 前缀 | 说明 |
|------|------|------|
| 文件系统 | `file://` | 根目录限定的文件读取，防路径穿越 |
| SQLite | `sqlite://` | 固定数据库文件的只读查询 |
| HTTP | `http://` | HTTP 工厂抓取（默认启用，超时 10s） |

对应底层工厂 `file_resource_handler(root)`、`sqlite_resource_handler(db_path)`、`http_resource_handler(timeout_ms)` 可单独使用。

## OAuth 鉴权

MCP 端点可叠加 OAuth 2.1 门禁（RFC 7591 动态注册 + PKCE）：

```mojo
from nova.mcp import mount_oauth, mcp_set_oauth_required

# 1) 挂载 /oauth/* 端点（register + authorize + token）
mount_oauth(mut app)

# 2) 开启 Bearer 校验：无合法 token 的 MCP 请求返回 401
mcp_set_oauth_required(True)
```

客户端侧工具：`pkce_pair()` 生成 (verifier, challenge) 对，`pkce_challenge(verifier)` / `pkce_verifier()` 单独生成，`oauth_exchange_code(base_url, client_id, code, verifier, redirect_uri)` 换取访问令牌，`mcp_oauth_check_auth(auth_header)` 手动校验。

## 客户端 McpClient

`McpClient(base_url, timeout_ms=10_000)` 是纯 Mojo 客户端，基于 `nova.http` 的 `HttpClient`：

```mojo
from nova.mcp import McpClient

var client = McpClient("http://127.0.0.1:8000/mcp")
client.with_bearer("token").connect()

var tools = client.list_tools()          # List[McpTool]
var result = client.call_tool("greet",  # 工具返回内容
    '{"name": "Nova"}')
var res = client.read_resource("file:///etc/hostname")
var ok = client.ping()                   # 健康检查
client.close()
```

| 方法 | 说明 |
|------|------|
| `with_bearer(token)` | 设置 Bearer 令牌（返回自身，可链式） |
| `connect()` / `close()` | 建立 / 释放连接（惰性，RPC 前自动连接） |
| `list_tools()` / `list_resources()` / `list_prompts()` | 枚举工具 / 资源 / 提示词 |
| `call_tool(name, args_json)` | 调用工具，返回结果内容列表 |
| `read_resource(uri)` | 读取资源内容 |
| `get_prompt(name, arguments_json="{}")` | 渲染提示词模板，返回 messages JSON |
| `ping()` | 存活探测 |
| `request(method, params_json)` | 任意 JSON-RPC 方法 |

## 依赖方向说明

`nova.app` 不静态导入 `nova.mcp`——MCP 通过 `mcp_mount` 扩展缝挂载，依赖图保持单向（app ← mcp），避免循环导入。完整示例见 `src/nova/mcp/__init__.mojo` 与 `src/nova/mcp/server.mojo`。

## 测试

`tests/test_mcp.mojo`（注册/调用/JSON-RPC 分发）、`tests/test_mcp_sse.mojo`（SSE 传输与通知）、`tests/test_mcp_client.mojo`（客户端全方法），配套 `tests/mcp_mock_server.py` 模拟服务端。
