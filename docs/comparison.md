# Nova vs FastAPI vs Flask

这一页回答一个很具体的问题：**同一个最小 JSON API，三个框架各自的框架开销是多少？** 数字来自本机可复现脚本，原始日志随仓库提交，不用口头宣称。

> 口径警告：这里的负载是 `/health` + `/api/items`，**无数据库、无鉴权、无中间件**。它测的是框架自身开销，与 [性能基准](benchmarks.md) 里带完整中间件链 / SQLite 写入的数字**不可直接比较**。生产吞吐请用你自己的负载复测。

## 环境快照（2026-12-10）

| 项目 | 值 |
| :--- | :--- |
| CPU | Intel Core i7-9700K @ 3.60GHz（8 核 / 8 线程） |
| OS | Linux 6.2.0-34-generic x86_64 |
| 负载工具 | wrk debian/4.1.0-3build1，keep-alive |
| 负载 | `wrk -t8 -c64 -d10s http://127.0.0.1:<port>/health` |
| Nova | 5.0.2，Mojo 1.2.x，Python 3.14（pixi） |
| FastAPI | 0.166.0 / uvicorn 0.56.0 / pydantic 2.14.4，Python 3.11 |
| Flask | 3.1.3 / waitress 3.0.2 / Werkzeug 3.1.9，Python 3.11 |

Python 侧框架跑在独立的 Python 3.11 venv，Nova 跑在 pixi 的 Python 3.14 环境；这本身就是一种真实部署形态差异，数字不是「同运行时微基准」。

## 结果

| 框架 | Requests/sec | 平均延迟 | P99 延迟 | 首次回答（5 次中位） |
| :--- | ---: | ---: | ---: | ---: |
| **Nova** | **101,952** | 0.678 ms | 3.039 ms | 111 ms |
| FastAPI | 2,820 | 22.808 ms | 47.811 ms | 332 ms |
| Flask | 2,633 | 24.517 ms | 60.266 ms | 219 ms |

同一负载下 Nova 吞吐约为 FastAPI 的 **36 倍**、Flask 的 **39 倍**；P99 延迟低一个数量级。冷启动也更快：111 ms vs 332 / 219 ms。

这些是**框架开销下界**，不是生产承诺；真实业务里数据库、网络与序列化会主导耗时。原始日志见 [`benchmarks/comparison/results/2026-12-10/`](https://github.com/mojothon/nova/tree/main/benchmarks/comparison/results/2026-12-10)。

## 复现

```bash
# 需要 wrk、curl、python3、pixi
bash benchmarks/comparison/run.sh

# 可选参数
THREADS=16 CONNS=256 DURATION=30s bash benchmarks/comparison/run.sh
```

脚本会：

1. 用固定版本在 `benchmarks/comparison/.venv` 安装 FastAPI / Flask 依赖；
2. 编译 `benchmarks/comparison/nova_app.mojo` 到 `.build/`（不进仓库）；
3. 依次启动三个服务，各自 `2s` 预热 + `10s` 测量；
4. 把冷启动、wrk 原始输出、依赖版本和聚合结果写到 `results/<日期>/`。

三个等价实现分别是 [`nova_app.mojo`](https://github.com/mojothon/nova/blob/main/benchmarks/comparison/nova_app.mojo)、[`fastapi_app.py`](https://github.com/mojothon/nova/blob/main/benchmarks/comparison/fastapi_app.py)、[`flask_app.py`](https://github.com/mojothon/nova/blob/main/benchmarks/comparison/flask_app.py)。

## 迁移对照

| 你要做的事 | FastAPI | Flask | Nova |
| :--- | :--- | :--- | :--- |
| 应用入口 | `FastAPI()` | `Flask(__name__)` | `Nova()` |
| 路由 | `@app.get("/x")` | `@app.get("/x")` | `app.get("/x", handler)` |
| 请求体校验 | Pydantic model | 手动 `request.get_json()` | `parse_body[Struct](req)` + `Validatable` |
| 响应 | 返回 dict / `JSONResponse` | `jsonify(...)` | `json(...)` / `json_response(...)` |
| 中间件 | `@app.middleware("http")` | `@app.before_request` | `MiddlewareHandler(fn)` + `add_middleware` |
| 进程模型 | uvicorn / gunicorn worker | waitress / gunicorn | `--workers N`（SO_REUSEPORT） |
| 类型系统 | Python type hints | Python type hints | Mojo `struct` / 静态编译 |

从 FastAPI 迁移的完整写法见 [从 FastAPI 迁移](from-fastapi.md)；路由与校验细节见 [路由](routing.md) 与 [校验](validation.md)。

## 什么时候不该选 Nova

诚实列边界，避免选型踩坑：

- **需要现成 Python 生态中间件/SDK**：FastAPI/Flask 的 pip 生态远大于 Mojo 当前生态。
- **团队没有 Mojo 经验**：编译模型、struct 与链接参数需要学习成本。
- **目标是 macOS / Windows**：目前只在 Linux x86-64 验证。
- **数据库重、查询复杂**：先看 [ORM](orm.md) 与 [会话](orm-session.md) 是否覆盖你的用法，再用你自己的查询复测。

如果你只是要一个可复制的工程，先从 [5 分钟 starter](https://github.com/mojothon/nova/blob/main/templates/starter/README.md) 开始，再回来做选型对比。
