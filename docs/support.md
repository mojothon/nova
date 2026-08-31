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

## 六、路线图（规划方向，按商业价值排序）

已发布能力见 [版本记录](version.md)。以下为规划方向，非时间承诺，按社区反馈调整优先级：

1. **服务端会话管理**（现为无状态 JWT，缺服务端会话/撤销/续期语义）。
2. **数据库迁移工具**（类 Alembic 的 schema 版本化，ORM 三驱动已齐但缺迁移管线）。
3. **OAuth2 服务端授权流**（现有 MCP 客户端的 OAuth；服务端授权码/客户端凭据流待补）。
4. **多租户隔离**（租户级路由/数据隔离/中间件）。
5. **i18n / 国际化**（模板与错误消息的本地化管线）。
6. **生态依赖适配**（Mojo async/await 落地后的并发模型升级；Windows 原生支持跟进）。

## 相关文档

- [版本记录](version.md) | [发布策略与流程](release.md) | [迁移指南](migration-guide.md) | [安全政策](../SECURITY.md)
