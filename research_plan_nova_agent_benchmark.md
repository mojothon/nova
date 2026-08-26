# 研究计划:nova vs bellows/FireClaw/Mojoflow Agent 框架能力评估

## 目标

评估 nova 是否具备"A native-Mojo agent framework on a from-scratch async I/O stack (tool loop, structured/typed output, streaming, MCP + A2A as client and server)"这一能力;若不具备,列出差距清单;对比三个开源 Mojo agent 框架(bellows/FireClaw/Mojoflow),给出可升级/升华的路径。

## 用户定义的能力基准(逐项打分)

1. native-Mojo(非 Python 包装,纯 Mojo 实现)
2. from-scratch async I/O stack(自研异步 I/O:HTTP 服务器/客户端)
3. tool loop(多步 ReAct 循环、并行工具调用)
4. structured/typed output(JSON Schema 校验 + 映射为 Mojo 类型)
5. streaming(SSE 流式,客户端消费 + 服务端推送)
6. MCP client + server
7. A2A client + server

## 研究分工

### 任务 A(本地 code-explorer):nova 能力栈盘点
- 盘点 `src/nova/agent/`、`src/nova/mcp/`、`src/nova/a2a/`、`src/nova/llm/`、`src/nova/http/`、`src/nova/observability/` 的公开 API 与实现深度
- 逐项对照能力基准,给出"具备/部分/缺失"判断及证据(文件+符号)
- 重点确认:类型化输出是否有 schema 校验与 Mojo 类型映射?tool loop 是否支持并行调用?流式是否客户端+服务端双端?MCP/A2A 是否 client+server 双向?async I/O 是否 from-scratch(flare 依赖的边界)?

### 任务 B(research_subagent):bellows + FireClaw 深度研究
- 抓取两个仓库 README + 文档 + 示例代码,提取能力清单
- 聚焦:agent 循环 API 形态、结构化输出机制、MCP/A2A 实现深度、异步 I/O 栈架构、已知局限

### 任务 C(research_subagent):Mojoflow 深度研究
- 同上,聚焦 Mojoflow 的 flow/编排能力、与 nova 的差异化(若有 graph/flow 抽象)

## 信息检索策略

- **微信文章检索**(wechat-article-search skill):检索 "Mojo agent 框架"、"Mojo LLM 框架"、"bellows Mojo" 等关键词,补充中文社区对 Mojo agent 生态的评价与最佳实践(2025-2026 时间窗)
- **web 检索**:GitHub README(raw)、文档站、相关讨论(issues/discussions/Hacker News)
- **本地代码分析**:code-explorer 直接读 nova 源码

## 时间范围

框架发展现状(2026-08);bellows 基于 Mojo 1.0.0b2(注意 nova 已迁移 1.0.0 final,需评估语法代差)。

## 输出

最终报告 `research_report_nova_agent_benchmark.md`,含:
- 逐项能力对比表(nova/bellows/FireClaw/Mojoflow × 7 项基准)
- nova 差距清单(缺失/薄弱项)
- 升级与升华路径(分优先级)
- 借鉴点(从三个框架各提炼 2-3 个)
