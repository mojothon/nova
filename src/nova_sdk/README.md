# nova_sdk — Python client for the nova Agent HTTP API

> **Legacy source-tree mirror.** New projects should use the packaged
> `nova-agent` SDK at `sdk/python` (`pip install ./sdk/python`,
> `from nova_agent import NovaAgentClient`). This copy is kept for in-tree
> compatibility only; it is not published or covered by the SDK gate.

a dependency-free Python client for the HTTP surface nova exposes
through `nova.agent.http.register_agent_http(app, path_prefix="/agent")`.

The SDK talks JSON over HTTP, so it works against a compiled nova server,
`pixi run mojo run main.mojo` in any project with nova installed, or a remote deployment. No SDK dependency on the Mojo
toolchain.

## Quick start

```python
from nova_sdk import NovaAgent

agent = NovaAgent(base_url="http://127.0.0.1:8080", path="/agent")

# single turn
result = agent.run("build a to-do list for today")
print(result["content"])
print(result["turns"], result["tool_calls"])

# raw response (status, headers, body)
resp = agent.run_raw("summarize the docs/ folder", timeout=120)
```

## Endpoints wrapped

| Method | URL | SDK method |
|---|---|---|
| POST | `/agent` | `run(message, timeout)` → dict |
| POST | `/agent/stream` | `run_stream(message)` → generator of SSE `data:` frames |
| GET | `/agent/tasks` | `list_tasks(limit=20)` |
| GET | `/agent/tasks/{id}` | `get_task(task_id)` |
| GET | `/agent/events` | `stream_events()` → generator of SSE frames |
| POST | `/agent/{id}/approve` | `approve(approval_id)` |
| POST | `/agent/{id}/reject` | `reject(approval_id)` |
| GET | `/agent/{id}` | `approval_status(approval_id)` |

Errors: non-2xx raises `NovaAgentError(status, body)`. Timeouts are
honoured per request via the `timeout` argument.
