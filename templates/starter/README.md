# Nova starter —— 5 分钟跑起来的 JSON API

一个可直接复制到新项目的 Nova 工程：健康检查 + SQLite CRUD，全部逻辑都在 `src/main.mojo` 一个文件里。

## 前置条件

- Linux x86-64
- [pixi](https://pixi.sh/) 已安装

## 5 分钟上手

```bash
# 1. 复制模板到你的项目位置
cp -r templates/starter ~/my-nova-app
cd ~/my-nova-app

# 2. 安装依赖（首次约 1–2 分钟）
pixi install

# 3. 启动服务
pixi run dev
```

另开一个终端验证：

```bash
curl http://127.0.0.1:8000/health
# {"status":"ok"}

curl -X POST http://127.0.0.1:8000/api/items \
  -H 'content-type: application/json' \
  -d '{"title":"buy milk"}'
# {"id":1,"title":"buy milk"}

curl http://127.0.0.1:8000/api/items
# [{"id":1,"title":"buy milk"}]
```

停止服务用 `Ctrl+C`。

## 端点

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 健康检查 |
| GET | `/api/items` | 列出全部条目 |
| POST | `/api/items` | 新建条目（`title` 必填） |
| GET | `/api/items/{id}` | 查询单条 |
| DELETE | `/api/items/{id}` | 删除单条 |

## 常用命令

```bash
pixi run dev     # 编译并启动开发服务
pixi run build   # 只编译，产物 starter-api
pixi run test    # 进程内 TestClient 冒烟测试
```

## 目录结构

```text
starter/
├── pixi.toml          # 依赖与 tasks；nova 版本约束会随模板更新
└── src/
    ├── main.mojo      # 应用全部代码（模型 / 数据库 / handler / 路由）
    └── test_starter.mojo
```

改数据库位置：给 `build_app()` 传另一个 DSN，例如 `build_app("sqlite:///./data.db")`。生产环境可替换为 PostgreSQL/MySQL，见 `docs/orm.md`。
