# 研究计划:nova 与 Mojo 生态参考项目差距分析

**日期**: 2026-08-27
**目标**: 分析 nova(0.6.0,Mojo 1.0.0,PLAN 31/31 完成)与 6 个 Mojo 生态项目对比,找出 nova 可补充/更新的地方。

## 参考项目清单
1. Sweet-Framework (Harmeet10000) - Mojo web 框架
2. bellows (i2y) - Mojo web 框架
3. mojo-http (codetalcott) - Mojo HTTP 库
4. FireClaw (Eldergenix) - Mojo web 框架
5. mojo-template (conorbronsdon) - Mojo 模板
6. floki (thatstoasty) - Mojo web 框架

## 研究问题
对每个项目回答:
- 定位、架构、核心特性(路由/中间件/模板/ORM/WS/SSE/静态文件/CLI/热重载/OpenAPI)
- 差异化亮点(其他项目没有的)
- 活跃度、版本、对 Mojo 版本支持
- 对 nova 有启发/可借鉴的缺失能力

## 执行策略(breadth-first,并行)
- Subagent A: Sweet-Framework + FireClaw(两个框架特性深挖)
- Subagent B: bellows + mojo-http(框架 + HTTP 库)
- Subagent C: mojo-template + floki(模板 + 框架)
- 主 agent 加载 wechat-article-search skill 搜 "Mojo web 框架" 公众号文章,补充中文生态视角
- 主 agent 结合 nova 源码/文档现状做差距综合

## 信息检索要求
- 每个 subagent 用 web_search + web_fetch 访问 GitHub README/docs/源码,优先原始仓库而非二手文章
- 关键词包含项目名 + mojo;时间范围为 2025-2026
- WeChat 检索关键词:"Mojo 语言 web 框架"、"Mojo HTTP"、"Mojo 生态",时间 2025-2026

## 产出
- research_report_nova_gap_analysis.md(含差距分析 + 建议补充项 + 优先级)
