# 教程配套代码(docs/examples)

本目录承载 Nova 两篇叙事式教程的配套完整工程与逐章快照。正文教程才是「先做后解释」的主线,这里是你卡住时对照的完整答案,建议先亲手敲一遍再翻阅。只想立刻拿到可运行工程、不想逐章学习的话,用仓库根的 [`templates/starter`](https://github.com/mojothon/nova/blob/main/templates/starter/README.md)（5 分钟复制即用）。

- [第一篇:从零开始构建 Todo API(todo-tutorial)](todo-tutorial/README.md)—— 正文 [`docs/tutorial.md`](../tutorial.md)
- [第二篇:带登录与页面的书签应用(bookmarks-tutorial)](bookmarks-tutorial/README.md)—— 正文 [`docs/tutorial-bookmarks.md`](../tutorial-bookmarks.md)

每个教程目录自带 `pixi.toml`,可独立 `pixi install` 复现教程环境(含 mojo 与发布的 nova 包)。

## 为什么用「目录快照」而不是 git tag 标章节?

两篇教程都选择在仓库内用 `chN/` 目录保存「第 N 章终点态」的源码快照,而非给每个章节打 git tag:

- nova 主仓库的 tag 命名空间属于版本发布(`v0.13.0` 等),混入 `tutorial-ch6` 之类会污染发布语义;
- tag 指向的是历史 commit,而章节目录会随教程修订持续演进,旧 tag 很快失真;
- 章节状态已由两层机制等价承载:可独立编译的 `chN/src/` 快照,加上 CI 门禁 `pixi run tutorial-smoke`(逐章编译 + 终点态 TestClient 冒烟,见 `scripts/tutorial_smoke.sh`)。

GitHub 上浏览本目录即可看到每章源码;想按章运行的具体命令见各教程的 README。

## 正文代码块与快照的关系(门禁边界说明)

教程正文里的代码块分两类:教学性裁剪片段(「把这几行加进 `main.mojo`」式的局部摘录,按设计不可独立编译)与整章完整文件(如 `docs/tutorial.md` 中镜像本目录 chN 文件的代码)。因此:

- 编译门禁 (`pixi run tutorial-smoke`) 以本目录的 `chN/` 快照 + 终点态为准,逐章真实编译并冒烟——不抽取正文代码块再编译,后者对裁剪片段必然误报,且等效于重造快照模型;
- 正文若要展示整章文件,应保持与本目录文件逐字一致(文档清扫与破坏性发布的教程复核会同时维护两侧);
- 两篇教程的正文表述策略不同:`todo-tutorial` 的整章展示与本目录文件镜像,`bookmarks-tutorial` 的正文是独立的教学化重写(不逐字镜像,以本目录为准编译)。

早期候选方案「CI 抽取文档代码块编译门禁」据此正式关闭(2026-09-04):可执行状态已由快照 + smoke 全覆盖,残留风险是正文 ↔ 快照的表述漂移而非编译有效性,由破坏性发布的强制教程复核兜底。

⚠️ **这条结论只覆盖教程那半边**(2026-09-29 补记)。**API 页**(`docs/*.md`)没有 `chN` 快照对应物,
于是没有任何东西编译过它们 —— `docs/cache.md` 就在这状态下躺了很久:它一直写着内存后端
「命中在 Python dict 上 ⇒ 会碰 Python」,而那时后端早已是纯 Mojo 且承诺了 `python_free`。

API 页因此改用**标注制**:代码块以 `# nova-smoke` 开头即参与编译
(`pixi run docs-snippet-smoke`;抽取器 `scripts/extract_doc_snippets.py`),**未标注的块一律不碰**
—— 这样既不会重蹈「裁剪片段必然误报」的覆辙,又顺手让示例变成可复制粘贴的完整程序。
编译一个标注块时,同页中它之前的**定义型**块会被前置,所以 `orm.md` 里「定义模型」之后的示例
不必各自重复一遍模型定义(含 `main` 的块不前置,免得撞出两个入口)。

上线当天它就在 `orm.md` 抓出四处文档错误:`@comptime` 应为 `@staticmethod`、
`find_all(User)` 应为 `find_all[User]()`、`PostgresDriver(...)` 应为 `.connect(...)`、
`values()` 须返回 list 且还要实现 `columns()` / `id_column()` —— 四处都是读者照抄就会编译失败的错误。
