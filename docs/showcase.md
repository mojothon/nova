---
title: 社区案例 | Nova Showcase
description: 真实团队用 Nova 构建 API、agent、内部工具与边缘服务的案例。可匿名投稿，每个案例标注环境、Nova 与 Mojo 版本。
---

# 社区案例 {#showcase}

**English summary**: Real-world Nova deployments, with environment, version and measured metrics attached.

功能列表说明 Nova 能做什么，案例说明谁真的在用。这里只收录**可核实**的生产或准生产案例：投稿人确认可公开，维护者核对环境与版本后再合并。没有真实数据时宁可不写，也不要用估算冒充指标。

## 投稿入口 {#submit}

用 [生产案例投稿模板](https://github.com/mojothon/nova/issues/new?template=showcase.md) 新建 issue。公司名可以匿名；指标必须来自真实运行，迁移前数据缺失时写「首次实现」并给出当前基线。

## 案例模板 {#template}

投稿请按下面字段组织，方便直接转成案例条目：

```markdown
### 项目/公司名
（可匿名）

### 场景
（API / agent / 内部工具 / 边缘服务，简述做了什么）

### 环境
硬件/系统/部署方式：
Nova 版本：
Mojo 版本：

### 迁移前后指标
延迟：
内存：
部署复杂度或机器数：

### 引语
> 2–3 句可直接引用的原话。

### 可选材料
架构图 / 代码片段 / 公开链接：
```

维护者核对后会把内容整理成下面的案例条目，并在 CHANGELOG 记录。

## 已收录案例 {#cases}

目前还没有经过核实的案例。第一个案例合入后，本页会按「场景 / 环境 / 指标 / 引语」四段展示，保证每条都标注环境与版本。

想先了解可复现的框架开销数据，见[与 FastAPI/Flask 对比](comparison.md)；想从头写服务，见[5 分钟 starter 模板](https://github.com/mojothon/nova/blob/main/templates/starter/README.md)。
