# todo-tutorial —— 「从零开始构建 Todo API」配套代码

正文教程:[`docs/tutorial.md`](../../tutorial.md)(路由/ORM/参数校验/中间件/测试,纯 JSON API)。

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `ch1/src/main.mojo` | 第一章快照:Hello Nova |
| `ch2/src/` | 第二章快照:+ 模型/数据库/CRUD |
| `ch3/src/` | 第三章快照:+ POST 契约与 422 |
| `ch4/src/` | 第四章快照:+ 参数 404 与错误 |
| `ch5/src/` | 第五章快照:+ 中间件 |
| `src/` | 第六章终点态(完整工程):+ OpenAPI 与 TestClient 测试 |

逐章快照只收录 `src/`,供「每章都编译得过去」门禁与对照阅读,运行任一章快照都以本目录为工作目录。

## 运行

```bash
pixi install                       # 建好教程环境(mojo + 发布的 nova)
pixi run mojo build ch2/src/main.mojo -o todo-ch2 -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./todo-ch2  # 跑某一章的服务
pixi run run                       # 跑终点态服务(src/main.mojo)
pixi run test                      # 终点态端到端测试(src/test_todo.mojo)
```

说明:

- 环境依赖已声明 `bcrypt`/`jinja2`(发布的 nova 包 run-deps 不含它们,但 `nova.security.hash` 与 `TemplateResponse.jinja2` 运行时需要);教程根出现新 `pixi.lock` 属运行产物,勿提交。
- 服务或测试会在工作目录生成 SQLite 文件(`todo.db`/`test_todo.db` 等,含 `-shm`/`-wal`),属本地运行产物,删除即可。
- 阶段快照里的 ORM 应用也必须 `mojo build` 带 `-lpython3.14`/`-lsqlite3`;裸 JIT 解析不了这两个库的符号。
- 仓库 CI 的 `pixi run tutorial-smoke` 会逐章编译本教程并跑终点态冒烟,与正文代码保持同步。
