---
title: 从 FastAPI 迁移到 Nova：逐段对照 | Migrate FastAPI to Nova
description: 按应用入口、路由、请求校验、依赖注入、中间件和部署六个维度，把 FastAPI 代码逐段翻译成 Nova/Mojo，附可复制命令。
---

# 从 FastAPI 迁移到 Nova：逐段对照 {#fastapi-to-nova}

**English summary**: A segment-by-segment FastAPI → Nova migration guide covering routes, validation, DI, middleware and deployment.

这篇教程不讨论“哪个框架更好”，只回答一件事：**你手上的 FastAPI 代码，逐段换成 Nova 该怎么写**。术语速查见[从 FastAPI 迁移](from-fastapi.md)，可复现的吞吐对照见[与 FastAPI/Flask 对比](comparison.md)。

## 迁移对照表 {#mapping}

| FastAPI | Nova / Mojo | 关键差异 |
| :--- | :--- | :--- |
| `app = FastAPI()` | `var app = Nova()` | Nova 用 `var`，应用是值类型 |
| `@app.get("/users")` | `app.get("/users", handler)` | 路由是显式注册，不是装饰器 |
| `def handler() -> dict` | `def handler(req: NovaRequest) raises -> Response` | 处理器拿 `NovaRequest`，返回 `Response` |
| `return {"ok": True}` | `return json('{"ok":true}')` | 响应要显式构造 |
| Pydantic model | `struct` + `Validatable` | 编译期结构 + 运行时校验 |
| `Depends(...)` | [依赖注入容器](di.md) | 注册工厂后按类型取 |
| `@app.middleware("http")` | `MiddlewareHandler(fn)` + `add_middleware` | 洋葱模型顺序显式 |
| `uvicorn main:app --workers 4` | `./nova-api --workers 4` | 多进程用 SO_REUSEPORT |

## 1. 应用入口与路由 {#entry}

FastAPI：

```python
from fastapi import FastAPI

app = FastAPI()

@app.get("/health")
def health():
    return {"status": "ok"}
```

Nova 等价写法（可直接编译）：

```mojo
# nova-smoke
from nova import Nova, NovaRequest, Response
from nova.http.responses import json

def health(req: NovaRequest) raises -> Response:
    """Health probe."""
    return json('{"status":"ok"}')

def main() raises:
    """Run migrated API."""
    var app = Nova()
    app.get("/health", health)
    app.run(host="127.0.0.1", port=8000)
```

路径参数、版本化与 `url_for` 见[路由系统](routing.md)。

## 2. 请求体校验 {#validation}

FastAPI 用 Pydantic；Nova 把结构定义成 Mojo `struct`，再用 `Validatable` 校验。完整字段约束见[请求体校验](validation.md)，这里只记迁移顺序：

1. 把 Pydantic 字段搬进 `struct`
2. 实现 `validate()`，返回错误字段列表
3. 在处理器里 `req.parse_body[MyStruct]()`
4. 校验失败用 `bad_request(...)` 返回，不要抛裸异常

## 3. 中间件与异常处理 {#middleware}

FastAPI 的 `@app.middleware("http")` 在 Nova 里对应 `MiddlewareHandler(fn)`，按注册顺序形成洋葱链：

- Recovery / Logger / Timing / CORS / RateLimit 都是内置件
- 顺序影响响应头与错误包装，见[中间件体系](middleware.md)
- 业务异常统一走[异常处理](exception-handling.md)，不要在处理器里直接 `print`

## 4. 数据库访问 {#database}

FastAPI 项目里常见的 `async with Session() as session` 在 Nova 里有两种迁法：

- 直接 SQL：用 [ORM 查询构建器](orm-query.md) 或原生 FFI
- 事务封装：用 [会话与会话池](orm-session.md)，把 commit/rollback 边界搬到 `Session`

把 SQLAlchemy 模型迁成 Mojo `struct` 后，查询返回值是结构化值，不再是 Python dict。

## 5. 部署与进程模型 {#deploy}

```bash
# 编译
pixi run mojo build -I src main.mojo -o nova-api \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" \
  -Xlinker -lpython3.14 -Xlinker -lsqlite3

# 起 4 个 worker
LD_LIBRARY_PATH=.pixi/envs/default/lib ./nova-api --workers 4
```

uvicorn 的 worker 数可以直接搬到 `--workers`；端口、SO_REUSEPORT 与主从监督见[多 Worker 模型](worker.md)，反向代理与 systemd 见[生产部署](deployment.md)。

## 6. 一个稳妥的迁移顺序 {#plan}

1. 先迁 `/health` 与只读 GET，确认编译、测试、部署链路通
2. 再迁请求体校验与错误码，对照原服务的集成测试
3. 最后迁数据库写入与中间件顺序
4. 每一阶段都用[性能基准](benchmarks.md)的方法复测，不要跨方法学比数字

想从头写而不是迁移现有服务，回到[用 Nova 写第一个 Mojo API](tutorial-first-api.md)。
