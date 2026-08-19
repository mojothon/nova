# 研究计划：Nova 框架生产就绪度评估

## 用户问题
截至 2026-08-18，Nova（Mojo 编写的 FastAPI 风格 Web 框架）是否达到生产级框架标准？能否用于实际商业项目开发？还是仍有改进/升华空间？

## 查询类型
Depth-first：单一核心问题（生产就绪度），需从多个独立维度深入评估后综合判断。

## 已确认的现状事实（lead 快速调查）
- src 380 个 .mojo 文件、126,214 行；tests 59 .mojo + 8 .py
- PLAN.md 31/31 项完成（含 HTTPS/TLS、HTTP/2、MCP、A2A、LLM、Agent、GraphQL、ORM、WS）
- docs/ 有完整 MkDocs（架构/DI/异常/ORM/测试/worker 等 20+ 页）
- 无 .github CI 配置；63 处 TODO/FIXME
- README 性能声明 23.6k QPS；实测单 Worker 26-37k（wrk -t12 -c400）
- 工作记忆：全量 `pixi run test` 长期未整跑，各 section 单独验证；Mojo 1.0b2 beta

## 研究维度与 Subagent 分工（并行 4 路）

### Subagent A — 代码库内部生产就绪度审计（code-explorer）
- 读取并分类 63 处 TODO/FIXME（功能未完成 vs 已知限制 vs 文档）
- 错误处理体系完整性（ExceptionHandler 注册表、HTTPErrorInfo）
- 安全模块完整性（JWT/CSRF/SecurityHeaders/CORS/RateLimit）与测试
- 可观测性（metrics/health/logger/tracing）生产可用性
- Python 桥接依赖分布，热路径残留
- 输出：代码质量信号清单

### Subagent B — 测试与 CI 验证状态审计（code-explorer）
- tests/run_tests.sh 的 section 结构与测试覆盖矩阵
- Makefile/pixi.toml/bench.py 的验证命令
- 无 CI 的影响面；哪些领域有测试、哪些缺失
- 输出：测试覆盖矩阵 + CI 状态报告

### Subagent C — 业界生产级框架标准对照（research_subagent，web + wechat）
- 调研 FastAPI/Express/Gin/Axum 的"生产就绪"公认要素
- 用 wechat-article-search skill（带时间参数）补充中文社区观点
- 输出：生产框架要素清单 + 业界标准做法

### Subagent D — Mojo 语言与工具链成熟度（research_subagent，web + wechat）
- Mojo 1.0b2 稳定性、breaking change 频率、版本节奏
- 包管理/调试器/IDE/profiler/部署（Docker/云）成熟度
- 社区规模与人才可得性
- 输出：语言/工具链成熟度对生产的约束

## 信息检索策略
- Web search：业界框架标准、Mojo 生态现状（英文源为主）
- wechat-article-search（use_skill 加载，带时间参数，如"近一年"）：中文技术社区对"生产级框架"与 Mojo 落地的讨论
- 代码库工具：A/B 用静态审计；性能数据引用已实测结果（26-37k req/s）
- 综合：以代码库事实为主，业界标准为对照，语言生态为约束，产出差距分析与升华路线

## 综合与产出
- 最终报告：research_report_nova_production_grade.md
- 结构：执行摘要 → Nova 现状全景 → 生产级标准对照 → 差距分析 → 红队视角（为何/何时可上生产）→ 升华路线图 → 结论 → 参考来源
