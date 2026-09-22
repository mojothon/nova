# A2A 代理协议（`nova.a2a`）

Agent-to-Agent (A2A) 协议实现：基于 AgentCard / Task / Skill 三件套的跨 Agent 协作，支持同步调用与 SSE 流式任务更新，任务带 SQLite 持久化。

## 快速开始（Agent 端）

```mojo
from nova import Nova
from nova.a2a import A2AAgent, Skill

var app = Nova()

# 声明 Agent：name + 对外 url（AgentCard 会暴露给对端）
var agent = A2AAgent("assistant", "http://localhost:8000/a2a")

# 注册技能：入参/出参为 JSON schema 字符串
var skill = Skill(
    name="web_search",
    description="Search the web",
    input_schema='{"type": "object", "properties": {"q": {"type": "string"}}}',
    output_schema='{"type": "object"}',
)
agent.add_skill(skill)

# 订阅任务事件：任务被创建/更新时回调
agent.on_event("task", fn(event) raises:
    print("task event:", event)
)

# 挂载 /a2a 端点：POST（任务管理）+ GET（SSE 流）
agent.mount(mut app, "/a2a")
```

`A2AAgent(name, url, description="", db_path="")`：`url` 是本 Agent 对外可达地址，写入 AgentCard；`db_path` 非空时任务写入 SQLite（默认 `:memory:`）。

## 快速开始（客户端）

```mojo
from nova.a2a import A2AClient

var client = A2AClient("http://127.0.0.1:8000/a2a")

var card = client.fetch_card()          # AgentCard（name/url/skills）
var discovered = client.discover()      # 经标准 /.well-known/agent-card.json 发现
var task = client.create_task("Summarize the meeting")  # 创建任务
# 追加消息（多轮对话）：
var reply = client.send_message(task.id, "Focus on action items")

# 轮询状态直至 completed / failed
var status = client.get_task_status(task.id)
print(task.id, status)
```

## Agent 端 API

| 方法 | 说明 |
|------|------|
| `add_skill(skill)` | 注册技能 |
| `create_task(input)` | 创建任务（状态 submitted） |
| `update_task_status(task_id, status, status_msg="")` | 更新任务状态 |
| `get_task(task_id)` / `get_task_status(task_id)` | 查询任务（返回 `Task`，是副本）/ 状态 |
| `list_tasks()` / `delete_task(task_id)` / `clear_tasks()` | 枚举（返回 `List[Task]`）/ 删除任务 |
| `cancel_task(task_id)` | 取消任务 |
| `add_artifact(task_id, artifact)` | 向任务追加产物 |
| `on_event(kind, handler)` | 订阅事件（task / skill），handler 为 Python 函数 |
| `execute_skill(skill_name, arguments)` | 手动执行技能 |
| `get_context()` / `set_context(dict)` / `clear_context()` | Agent 级共享上下文 |
| `load_persisted_tasks()` / `persisted_count` | SQLite 持久化恢复 / 计数 |
| `mount(mut app, path="/a2a")` | 挂载路由（POST 任务管理 + GET SSE 流） |

挂载后端点行为：`GET /a2a/card` 返回 AgentCard；标准发现端点 `/.well-known/agent-card.json`（协议固定路径，与挂载路径无关，位于 origin 根；同一 origin 仅能有一个 AgentCard，后挂载的 Agent 覆盖）自动注册；`POST /a2a/tasks` 创建任务；`GET /a2a/tasks/{id}` 查询；`POST /a2a/tasks/{id}/messages` 追加消息；`PATCH /a2a/tasks/{id}` 更新状态；`GET /a2a/tasks/{id}/events` 订阅 SSE 事件流（含 Last-Event-ID 续传）。

## 任务生命周期

`TaskStatus` 状态机：`submitted → working → completed | failed | cancelled | rejected | input_required | auth_required`。`input_required` 表示需要对端补充输入，客户端可再 `send_message` 继续推进。`Task` 携带 `id` / `status` / `history`（状态事件）/ `messages`（对话轮次）/ `artifacts`（产物），三者都是 `List[json.Value]`——即 wire 上的那份 JSON 形状。

任务存在 Mojo 的 `TaskTable` 里（2.0 起不再是 Python dict）：`mount()` 交出去的是这张表的地址，所以 HTTP 层与 Agent 共用同一批任务——请求创建的 task，`list_tasks()` 看得到。`get_task()` 返回的是任务副本，改它不会动到存着的那份（2.0 前返回的是存储里的 dict，调用方等于在改共享状态）。

`execute_skill` 自己推着任务走：开始时置 `working`，Python handler（或 agent）正常返回后置 `completed`，抛异常置 `failed`。handler 返回前自己改过状态（`input-required` 之类重新向对端要输入）则保留它的值，不被 `completed` 覆盖——handler 拿到的是渲染出来的 task dict，其中的 `status` 会被读回存着的那份。

## 底层挂载

`nova.a2a.http` 的 `a2a_mount(agent_py, mut app, path)` 提供底层挂载入口；`AgentCard(name, url)` 可独立构造。`A2A_PROTOCOL_VERSION` 常量标识协议版本。

## 测试

`tests/test_a2a.mojo`（Agent 生命周期与技能执行）、`tests/test_a2a_client.mojo`（客户端全方法）、`tests/test_a2a_http.mojo`（HTTP 端点行为），配套 `tests/a2a_mock_server.py` 模拟对端。
