---
name: 文档改进
about: 报告文档错误、缺口或提出改写建议
title: "[Docs] "
labels: documentation
assignees: ''
---

## 哪一篇

页面路径或 URL：`docs/...`

## 问题

读者照着做会卡在哪里？是命令跑不通、概念缺失，还是表述过期？

## 建议

具体改哪一段、补什么命令或例子。尽量给出可直接粘贴的内容。

## 验收标准

- [ ] 修改后 `mkdocs build --strict` 通过
- [ ] 若代码块参与编译，确认是否需要 `# nova-smoke` 标记
- [ ] CHANGELOG.md 已记录（纯文档变更也记）
