"""Agent orchestration engine for Nova (方向一: Agent protocol stack).

Provides a ReAct-style agent that drives an OpenAI-compatible LLM
through a tool-calling loop, executing tools discovered from MCP servers.

Quick start::

    from nova.agent import Agent
    from nova.mcp import McpClient

    var mcp = McpClient("http://127.0.0.1:8000/mcp")
    var agent = Agent(llm_url="http://127.0.0.1:9000/v1")
    agent.add_mcp(mcp)
    var result = agent.run("What is 1 + 2?")
    print(result.content)
"""

from nova.agent.agent import (
    Agent,
    AgentResult,
    AgentTurn,
    ToolCall,
    approval_prefix,
)
from nova.agent.pipeline import (
    AgentPipeline,
)
from nova.agent.multi import (
    MultiAgentOrchestrator,
    split_task_planner,
    text_concat_aggregator,
)
from nova.agent.http import (
    agent_init,
    agent_handler,
    agent_approve_handler,
    agent_reject_handler,
    agent_status_handler,
    register_agent,
    register_pipeline,
)
