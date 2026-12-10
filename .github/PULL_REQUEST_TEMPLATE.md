## 描述 (Description)

请说明本次变更：动机 + 做了什么 + 如何验证。

- 相关 issue：#<issue>

## 变更类型 (Type of change)

- [ ] feat（新功能）
- [ ] fix（缺陷修复）
- [ ] docs（文档）
- [ ] perf（性能优化）
- [ ] refactor（重构）
- [ ] test（测试）
- [ ] build / ci / chore

## 测试 (Testing)

- [ ] `bash scripts/gates.sh` 全绿（fast 档，pre-push 必跑）
- [ ] 用户可见行为变更另跑 `bash scripts/gates.sh --full`
- [ ] 本地单测通过：`bash tests/run_tests.sh --only test_<module>.mojo`（或 `pixi run test-<module>`）
- [ ] lint 0（src 与 tests 无弃用 / docstring 警告）
- [ ] 涉及外部依赖时优雅跳过（无外部环境时 CI 保持绿色）
- [ ] 如涉及用户可见行为变更，CHANGELOG.md 与文档已更新

## 检查清单 (Checklist)

- [ ] 遵循 CONTRIBUTING.md 的提交规范与编码规范
- [ ] 未擅自 bump 版本号（由维护者在发布流程中处理）
