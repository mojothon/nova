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
| `McpServerCapabilities(tools, resources, prompts, sampling)` | 能力声明（`sampling` 控制是否声明 `sampling/createMessage` 支持） |
| `ToolInputProperty(name, type_name, description, required)` | 输入属性 |
| `ToolInputSchema` | 输入模式，`add_property()` 逐个添加 |
| `McpTool(name, description, input_schema, handler_name)` | 工具定义 |
| `McpResource(uri, name, description, mime_type, handler_name)` | 资源定义 |
| `McpPrompt(name, description, arguments, handler_name)` | 提示词定义 |

`handler_name` 为空时默认取 `name`（资源取 `uri`）作为分发键。

### 限流与通知

`mcp_set_rate_limit(requests_per_minute)` 为 MCP 端点设置全局限速，超限返回 429；`mcp_rate_limit_reset()` 清空计数。`mcp_notify(method, params)` 向所有 SSE 订阅者推送服务端通知（如工具列表变更）。

### 服务端采样（Sampling）

MCP Sampling 允许服务端在需要时向客户端发起 LLM 采样请求（如工具结果需要 LLM 归纳）。`McpServerCapabilities` 的 `sampling=True` 会在 initialize 响应中声明 `"sampling": {}`。

```mojo
from nova.mcp import mcp_request_sampling, mcp_poll_sampling_result

# 1) 服务端向所有 SSE 订阅者广播 sampling/createMessage 请求帧
var req_id = mcp_request_sampling(
    '[{"role": "user", "content": {"type": "text", "text": "Summarize the tool output."}}]',
    max_tokens=512,
    system_prompt="You are a concise summarizer.",
)

# 2) 轮询客户端应答（按 request_id 消费一次；客户端回复前返回 None）
var result = mcp_poll_sampling_result(req_id)
```

| 函数 | 说明 |
|------|------|
| `mcp_request_sampling(messages_json, max_tokens, system_prompt="", temperature=1.0, stop_sequences="[]") -> Int` | 广播带自增 id 的 `sampling/createMessage` 请求帧，返回 request_id |
| `mcp_poll_sampling_result(request_id) -> Optional[String]` | 轮询并消费一次客户端应答；error 响应以 `{"error": ...}` 保真返回 |

底层 `_dispatch_json_rpc` 会识别客户端 POST 回来的"无 method、有 id"JSON-RPC 响应帧（HTTP 202），归入 sampling results 缓存——普通请求帧、通知与非法 JSON 不会误判。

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
from nova.mcp import mount_oauth, mcp_set_oauth_required, mcp_set_oauth_authorizer

# 1) 挂载 /oauth/* 端点（register + authorize + token）
mount_oauth(mut app)

# 2) 提供身份与授权：返回稳定的非空主体（subject）表示已认证该用户并同意
#    本次 client_id / redirect_uri / scope；返回 None 或空串表示拒绝。
#    未配置时 /oauth/authorize 直接 403（PKCE 只证明客户端持有密钥，
#    不证明“谁”同意了授权），令牌与会话都绑定该主体。
mcp_set_oauth_authorizer(
    Python.evaluate("lambda auth, cid, uri, scope: 'user-42'")
)

# 3) 开启 Bearer 校验：无合法 token（或未携带主体）的 MCP 请求返回 401
mcp_set_oauth_required(True)
```

未配置授权器时 `/oauth/authorize` 直接返回 403（fail-closed）。暂无资源所有者登录的应用可显式退回旧行为：

```mojo
from nova.mcp import mcp_set_oauth_require_identity

# 关闭主体强制：PKCE 流程照旧签发令牌，但令牌不携带主体，
# 所有会话落在同一个匿名主体下（mcp_oauth_subject 为空串）。
mcp_set_oauth_require_identity(False)
```

开启 Bearer 门禁后，除 `initialize` 外的请求必须携带由同一主体签发的 `MCP-Session-Id`：未知会话 404、跨主体访问 403。POST（`mcp_handler`）与 GET 流（`mcp_handler_get`）共用同一道门，退路模式下两处放行规则一致。

**同意了什么也要跟着凭证走**：授权时请求的 `scope` 会随 code 一起签发，兑换时原样进入令牌，`/oauth/token` 响应带 `scope` 字段，服务端可用 `mcp_oauth_scope(auth_header)` 读回（与 `mcp_oauth_subject` 并列：一个说「谁」，一个说「同意了什么」）。未请求 scope 时为空串，响应里不带该字段。兑换时 `redirect_uri` 为**必填**且与 code 签发时完全一致（RFC 6749 §4.1.3：授权请求带了该参数，兑换就必须带且逐字节相同）——省略即 `invalid_grant`。

```mojo
from nova.mcp import mcp_oauth_scope

# 在业务侧按同意范围收窄能力，而不是拿到 token 就当全权
if mcp_oauth_scope(auth_header) != "mcp:read":
    ...
```

客户端侧工具：`pkce_pair()` 生成 (verifier, challenge) 对，`pkce_challenge(verifier)` / `pkce_verifier()` 单独生成，`oauth_exchange_code(base_url, client_id, code, verifier, redirect_uri)` 换取访问令牌（`redirect_uri` 必填），`mcp_oauth_check_auth(auth_header)` 手动校验。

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
| `open_notification_stream(recv_timeout_ms=500)` | 打开 SSE 通知订阅流（见下） |
| `reply_to_sampling(request_id, result_json)` | 应答服务端的 `sampling/createMessage` 请求 |

### SSE 通知订阅

客户端可订阅服务端推送（通知与 sampling 请求帧）。传输为纯 Mojo（flare `TcpStream` + `HttpDownload` 手写 GET wire，携带 `MCP-Session-Id` / `MCP-Protocol-Version` 头与 Bearer 令牌），零 Python urllib 依赖。

```mojo
from nova.mcp import McpClient

var client = McpClient("http://127.0.0.1:8000/mcp")
client.with_bearer("token").connect()

var stream = client.open_notification_stream()
while True:
    var note = stream.next()          # None = 接收超时(流保活),循环重试
    if not note:
        continue
    if note.value().is_request and note.value().method == "sampling/createMessage":
        # 服务端发起采样:回帖 LLM 结果
        client.reply_to_sampling(
            note.value().request_id,
            '{"content": [{"type": "text", "text": "ok"}], "role": "assistant"}',
        )
    else:
        print("notification:", note.value().method, note.value().params)
```

`McpNotification` 字段：`method` / `params` / `is_request`（带 id 的请求帧为 true）/ `request_id`。`next()` 为拉取式消费：`: keep-alive` 心跳帧自动跳过；接收超时返回 `None` 且流保持存活；服务端关闭后返回 `None` 永久（用 `close()` 显式释放连接）。注意 `next()` 是阻塞等待式，适合放在独立线程/后台任务中轮询（如经 `run_blocking` 调度）。

## 依赖方向说明

`nova.app` 不静态导入 `nova.mcp`——MCP 通过 `mcp_mount` 扩展缝挂载，依赖图保持单向（app ← mcp），避免循环导入。完整示例见 `src/nova/mcp/__init__.mojo` 与 `src/nova/mcp/server.mojo`。

## 测试

`tests/test_mcp.mojo`（注册/调用/JSON-RPC 分发）、`tests/test_mcp_sse.mojo`（SSE 传输、通知与 Sampling 双向）、`tests/test_mcp_client.mojo`（客户端全方法）、`tests/test_mcp_client_sse.mojo`（客户端 SSE 订阅流与采样应答），配套 `tests/mcp_mock_server.py` 模拟服务端。
