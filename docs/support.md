# 支持政策与维护承诺 (Support Policy & LTS)

本文档是 Nova 框架对使用者的**书面支持承诺**，与 [README 版本段](../README.md)、[发布策略](release.md)、[SECURITY.md](../SECURITY.md) 一脉相承。商业团队在做技术选型时，可据此评估框架的长期可维护性。

## 一、版本策略

Nova 自 0.4.0 起遵循 [语义化版本 2.0.0](https://semver.org/lang/zh-CN/)：

- **MAJOR (X.0.0)**：存在不兼容 API 变更时递增，随发布提供迁移指南。
- **MINOR (0.X.0)**：以向后兼容方式新增功能时递增。0.x 阶段（1.0.0 之前）MINOR 可包含不兼容变更，但必须在 release notes 中逐条标注，并在 [迁移指南](migration-guide.md) 中给出升级路径。
- **PATCH (0.0.X)**：向后兼容的缺陷修复时递增，保证不引入破坏性变更。
- 版本号单一来源为根目录 `VERSION` 文件；`pixi.toml`、README 徽章、docs 与 recipe 必须与之同步。

**1.0 之后**：不兼容变更只在 MAJOR 递增时引入；MINOR 与 PATCH 严格向后兼容（API 与行为双承诺），公共 API 冻结范围以 `nova` 包顶层导出面为准。

## 二、支持窗口

| 阶段 | 支持内容 | 窗口 |
|------|----------|------|
| 当前 MINOR | 新功能、缺陷修复、安全修复、文档 | 至下一 MINOR 发布 |
| 上一 MINOR | 严重缺陷修复、安全修复 | 至下下 MINOR 发布（约一个发布周期） |
| 更早版本 | 不提供主动支持 | 建议升级；发布时在 release notes 标注 |

**升级通道**：`pixi add nova -c https://prefix.dev/mojo-force` 拉取新版本；[迁移指南](migration-guide.md) 覆盖 0.x 阶段全部破坏性变更与机械性迁移步骤。

## 三、安全更新承诺

漏洞处置遵循 [SECURITY.md](../SECURITY.md)（GitHub 私有漏洞报告 + 安全修复发布流程）：

- **响应目标**：安全报告 72 小时内确认并给出处置计划。
- **严重漏洞**：发布 PATCH 修复，release notes 与 CHANGELOG 同步公告；修复版本上传 prefix.dev `mojo-force` 频道。
- **供应链**：依赖锁定于 `pixi.lock`，发布构建锁定 `recipe.yaml` 依赖区间；CVE 审计见 [SBOM / 依赖清单](../DEPENDENCIES.md)。

## 四、发布节奏

- **功能 MINOR**：按需发布——`[Unreleased]` 累积 1 个里程碑或 2+ 独立功能后发布（历史节奏约 1 个/周）。
- **安全 PATCH**：即时发布，不受发布节奏约束。
- **发布门禁**：全量测试（79 节）、零弃用警告、双层性能门禁（绝对 5000 QPS + 相对基线 30% 硬失败）、`mkdocs build` 通过，全部为 CI 强制。

## 五、维护治理

- **代码托管**：`mojothon/nova`（当前私有）；对外分发经 prefix.dev `mojo-force` 频道。
- **变更纪律**：全部变更经 CHANGELOG 记录、迁移指南同步、测试覆盖后合入 `main`；不引入未记录的行为变更。
- **依赖策略**：运行时依赖（mojo / max / flare / json）全部锁定区间并随生态升级验证；编译器升级（Mojo 1.0 系）会先行全库迁移 + 门禁验证后再 bump。

## 六、路线图（双轨：内核轨 MINOR 增量 + 生态轨并行）

nova 定位为**基础框架**——第三方开发者在其上构建各类应用。据此，规划方向按「框架内核」与「生态」分轨推进：内核轨是策略中立、opt-in/小面形态的 MINOR 增量；生态轨是独立项目、独立扩展包与运维资产，与内核轨并行、互不阻塞。已发布能力见 [版本记录](version.md)；以下为规划方向，非时间承诺，按社区反馈调整优先级。

### 内核轨（0.x MINOR 增量，策略中立）

> **0.12.0 已交付内核轨四项**（2026-08-31，详见 [版本记录](version.md)）：① 任务执行历史持久化与状态查询 API（`nova.tasks.history`，Redis-backed）→ ② i18n / 国际化管线（`nova.i18n` opt-in 独立包，locale 协商 + 模板本地化）→ ③ trace 采样策略配置（`nova.observability.sampler`，对齐 OTel 三采样器）→ ④ 数据库迁移工具增强（`nova.orm.migration_scripts`，autogenerate 可逆迁移 + versions 目录组织，对齐 Alembic）。全部走 opt-in/小面形态。

下一批内核方向待生态轨样板应用的真实组合压力暴露扩展点缺口后确定，暂不预设排期。

### 生态轨（独立项目 / 独立包 / 运维资产，可并行推进）

1. **商业级样板应用**（SaaS 骨架，nova_starter 演进）：认证 + ORM + Redis + SSE + 任务调度组合的真实参考实现，同时承载 OAuth2 客户端参考实现与多租户参考模式——以真实组合压力暴露内核扩展点缺口，使内核增量有的放矢。
2. **OAuth2 完整服务端授权服务器**（授权码 + 客户端凭据流、authorize/token/introspect 端点、PKCE）：定位独立扩展包 `nova-oauth` 或样板应用内沉淀，视样板验证后的实际需求定夺；对接第三方登录的 OAuth2 **客户端**流为小面功能，优先随样板交付。
3. **metrics 默认面板 / 告警模板**：运维工件，不入框架代码，作为 docs 参考资产或运维仓库交付。

### 双轨关系与底层演进

对基础框架而言，「下游开发者能基于它做出来」比「框架内置多少」更重要。样板应用先行收益双向：既直接服务「SaaS 做新项目」的实际需求，又以真实组合压力暴露内核扩展点缺口。内核轨与生态轨并行推进、互不阻塞，生态轨不消耗 MINOR 版本节奏。

跨轨底层演进项：**生态依赖适配**（Mojo async/await 落地后的并发模型升级；Windows 原生支持跟进），随上游生态就绪推进。

## 相关文档

- [版本记录](version.md) | [发布策略与流程](release.md) | [迁移指南](migration-guide.md) | [安全政策](../SECURITY.md)
