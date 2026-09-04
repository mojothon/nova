# 教程配套代码(docs/examples)

本目录承载 Nova 两篇叙事式教程的配套完整工程与逐章快照。正文教程才是「先做后解释」的主线,这里是你卡住时对照的完整答案,建议先亲手敲一遍再翻阅。

- [第一篇:从零开始构建 Todo API(todo-tutorial)](todo-tutorial/README.md)—— 正文 [`docs/tutorial.md`](../../tutorial.md)
- [第二篇:带登录与页面的书签应用(bookmarks-tutorial)](bookmarks-tutorial/README.md)—— 正文 [`docs/tutorial-bookmarks.md`](../../tutorial-bookmarks.md)

每个教程目录自带 `pixi.toml`,可独立 `pixi install` 复现教程环境(含 mojo 与发布的 nova 包)。

## 为什么用「目录快照」而不是 git tag 标章节?

两篇教程都选择在仓库内用 `chN/` 目录保存「第 N 章终点态」的源码快照,而非给每个章节打 git tag:

- nova 主仓库的 tag 命名空间属于版本发布(`v0.13.0` 等),混入 `tutorial-ch6` 之类会污染发布语义;
- tag 指向的是历史 commit,而章节目录会随教程修订持续演进,旧 tag 很快失真;
- 章节状态已由两层机制等价承载:可独立编译的 `chN/src/` 快照,加上 CI 门禁 `pixi run tutorial-smoke`(逐章编译 + 终点态 TestClient 冒烟,见 `scripts/tutorial_smoke.sh`)。

GitHub 上浏览本目录即可看到每章源码;想按章运行的具体命令见各教程的 README。
