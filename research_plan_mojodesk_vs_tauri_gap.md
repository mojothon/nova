# Research Plan: mojodesk vs Tauri 差距分析与提升路线图

## 目标
回答用户三个问题：
1. mojodesk（Mojo + nova + pywebview）与基于 Rust 的 Tauri 还有哪些差距
2. 如何对 mojodesk 进行提升
3. 如何完善 mojodesk 各项功能，使其可用于各种应用项目开发

## 背景
- mojodesk 位于 `/home/rontom/mojo_project/mojodesk`，版本 0.1.1
- 架构：Mojo core（nova HTTP 引擎）+ pywebview 真窗口（launcher 子进程）+ headless 降级
- 已有功能：DesktopApp facade、Command trait 命令（内置+Python 运行时注册）、EventBus 事件（SSE）、Window 窗口控制（open/set_title/resize/close/focus）、JS bridge（window.mojodesk）
- 参考基准：Tauri v2（Rust core + 系统 WebView，2024 年 10 月发布 v2 正式版）

## 信息检索策略
- **微信公众号检索（必须）**：加载 `wechat-article-search` skill，搜索关键词：`Tauri 桌面应用 框架 对比`、`Tauri 2.0 功能`、`Mojo 桌面开发`、`pywebview 桌面应用`、`WebView 桌面框架 选型`，时间范围近 1-2 年
- **Web 检索**：Tauri 官方文档（tauri.app）、GitHub（tauri-apps/tauri、plugins-workspace）、比较文章
- **本地代码探索**：code-explorer 子代理读 mojodesk src/ 全部源码，产出功能清单与能力边界

## 子代理分配
1. **Agent A（code-explorer）**：盘点 mojodesk src/ 源码，产出完整功能清单、模块边界、能力上限
2. **Agent B（research_subagent）**：研究 Tauri v2 核心功能体系（命令/事件/多窗口/托盘/菜单/剪贴板/对话框/通知/全局快捷键/拖放/WebviewWindow）
3. **Agent C（research_subagent）**：研究 Tauri 打包分发（bundler/AppImage/deb/msi/dmg/NSIS）、自动更新、签名、安全模型（capabilities/CSP/IPC）、官方插件生态
4. **Agent D（research_subagent）**：微信公众号+中文生态视角，搜 Tauri/Mojo/pywebview 对比与桌面框架选型文章

## 合成输出
- 差距清单（按类别：窗口与系统能力 / 命令与 IPC / 事件 / 安全 / 打包分发 / 生态插件 / 开发者体验）
- 提升路线图（按优先级 P0/P1/P2，每项给出实现思路与 Mojo 侧可行性）
- 最终报告：research_report_mojodesk_vs_tauri_gap.md
