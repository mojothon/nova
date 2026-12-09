# bookmarks-tutorial —— 「带登录与页面的书签应用」配套代码

正文教程:[`docs/tutorial-bookmarks.md`](../../tutorial-bookmarks.md)(浏览器侧全能力:模板/会话/CSRF/记住我/i18n/数据完整性)。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `ch1/src/` | 第一章快照:骨架(可独立编译) |
| `ch2/src/` | 第二章快照:+ 模型/数据库/首页 |
| `ch3/src/` | 第三章快照:+ 注册/登录/登出 |
| `ch4/src/` | 第四章快照:+ 书签 CRUD 与页面守卫 |
| `ch5/src/` | 第五章快照:+ CSRF 与记住我 |
| `ch6/src/` | 第六章快照:+ i18n 与端到端测试(11 断言) |
| `src/` | 第七章终点态(完整工程):+ 唯一索引与精确查询(13 断言) |
| `templates/` `static/` | 终点态使用的模板与静态资产(所有章节共用,运行时以 cwd 相对定位) |

逐章快照只收录 `src/`,供「每章都编译得过去」门禁与对照阅读;模板/静态资产不随快照复制,运行任一章快照都要以本目录为工作目录。

## 运行

```bash
pixi install                    # 建好教程环境(mojo + 发布的 nova)
pixi run mojo build ch3/src/main.mojo -o bookmarks-ch3 -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./bookmarks-ch3  # 跑某一章的服务(以本目录为 cwd)
pixi run run                    # 跑终点态服务(src/main.mojo)
pixi run test                   # 终点态端到端测试:13 项断言(src/test_bookmarks.mojo)
pixi run mojo build ch6/src/test_bookmarks.mojo -o bookmarks-ch6-test -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./bookmarks-ch6-test  # 第六章快照:11 项断言
```

说明:

- 环境依赖已声明 `bcrypt`/`jinja2`(发布的 nova 包 run-deps 不含它们,但 `nova.security.hash` 与 `TemplateResponse.jinja2` 运行时需要);教程根出现新 `pixi.lock` 属运行产物,勿提交。
- 服务或测试会在工作目录生成 `bookmarks.db`(+`-shm`/`-wal`),属于本地运行产物,删除即可。
- 阶段快照里的 ORM 应用也必须 `mojo build` 带 `-lpython3.14`/`-lsqlite3`;裸 JIT 解析不了这两个库的符号。
- 仓库 CI 的 `pixi run tutorial-smoke` 会逐章编译本教程并跑终点态冒烟,与正文代码保持同步。
