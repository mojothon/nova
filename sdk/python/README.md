# nova-agent

Nova agent HTTP 表面的 **Python 客户端 SDK**（纯标准库，零第三方依赖）。

它镜像 `nova.agent.http.register_agent` 暴露的端点，让你在 Python 侧驱动一个运行中的 Nova agent 服务：

| 方法 | HTTP 端点 |
|---|---|
| `NovaAgentClient.run(message)` | `POST /agent` |
| `run_stream(message)` / `run_text(message)` | `POST /agent/stream` |
| `approve(approval_id)` / `reject(approval_id)` | `POST /agent/{id}/approve` \| `/reject` |
| `status(approval_id)` | `GET /agent/{id}` |
| `tasks()` | `GET /agent/tasks` |

## 安装

```bash
pip install .
# 或开发模式
pip install -e .
```

要求 Python ≥ 3.10，无额外依赖（SSE 读取用标准库 `urllib` 逐行迭代）。

## 用法

```python
from nova_agent import NovaAgentClient, ApprovalRequired

client = NovaAgentClient("http://localhost:8080", timeout=600.0)

# 一次性运行，拿到最终结果 dict
result = client.run("把 build 目录清理一下")
print(result)

# 流式：逐条产出事件 dict
for event in client.run_stream("总结 README"):
    print(event)

# 只要纯文本增量
print(client.run_text("写一句问候"))

# 若引擎在需要人工审批的工具调用处暂停，会抛出 ApprovalRequired
try:
    client.run("删除生产数据库（危险操作）")
except ApprovalRequired as paused:
    client.approve(paused.payload["approval_id"])
```

## 错误模型

- `AgentError` — 服务端运行失败（HTTP 502），带 `status` 与 `payload`
- `AgentUnavailable` — 服务不可用（HTTP 503）
- `ApprovalRequired` — 引擎暂停等待人工审批，`payload` 内含 `approval_id`

## 测试

```bash
python3 sdk/python/test_nova_agent.py
```

该测试也在仓库门禁 `scripts/gates.sh` 的 fast 档中运行（`python-sdk` 一项）。

## 许可证

MIT，见仓库根目录 `LICENSE`。
