---
title: 用 Nova 写第一个 Mojo API（含部署） | Build Your First Mojo API
description: 从零用 Nova 写一个可运行的 Mojo JSON API：安装、/health、SQLite CRUD、本地验证、多 Worker 部署，全部命令可复制。
---

# 用 Nova 写第一个 Mojo API（含部署） {#first-mojo-api}

**English summary**: Build a runnable JSON API in Mojo with Nova, then deploy it with multi-worker `SO_REUSEPORT`.

这篇教程面向会 Python、但没写过 Mojo 的读者。目标是 20 分钟内得到一个**能跑、能测、能部署**的 API，而不是先学完整语言规范。想直接拿工程，跳过手写步骤用 [5 分钟 starter 模板](https://github.com/mojothon/nova/blob/main/templates/starter/README.md)。

## 1. 安装工具链 {#install}

Nova 目前验证于 Linux x86-64，需要 `pixi` 与 Mojo 1.2.x：

```bash
curl -fsSL https://pixi.sh/install.sh | bash
git clone https://github.com/mojothon/nova.git
cd nova
pixi install
pixi run mojo --version
```

更细的渠道（conda / PyPI CLI / 源码）见[安装与起步](getting-started.md)。

## 2. 写第一个处理器 {#first-handler}

新建 `main.mojo`，下面是一个自包含 API。`NovaRequest` 是请求对象，普通 Mojo 函数就是处理器，不需要装饰器或基类：

```mojo
# nova-smoke
from nova import Nova, NovaRequest, Response
from nova.http.responses import json

def health(req: NovaRequest) raises -> Response:
    """Health probe."""
    return json('{"status":"ok"}')

def main() raises:
    """Run the API."""
    var app = Nova()
    app.get("/health", health)
    app.run(host="127.0.0.1", port=8000)
```

编译并运行：

```bash
pixi run mojo build -I src main.mojo -o nova-api \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" \
  -Xlinker -lpython3.14 -Xlinker -lsqlite3
LD_LIBRARY_PATH=.pixi/envs/default/lib ./nova-api
curl http://127.0.0.1:8000/health
```

预期输出：`{"status":"ok"}`。

## 3. 加 SQLite CRUD {#sqlite-crud}

starter 模板已经把 `list/create/get/delete` 四条路由拼好了。复制出来直接在自己的工程里跑：

```bash
cp -r templates/starter ~/myapp
cd ~/myapp
pixi install
pixi run dev
```

在另一个终端验证：

```bash
curl http://127.0.0.1:8000/health
curl -X POST http://127.0.0.1:8000/items \
  -H 'Content-Type: application/json' \
  -d '{"title":"first item"}'
curl http://127.0.0.1:8000/items
```

ORM 的连接池、事务与模型定义见 [ORM 概述](orm.md) 和 [会话与会话池](orm-session.md)。

## 4. 测试而不是手点 {#test}

starter 自带进程内 TestClient 测试，不启真实 TCP 就能跑完整 CRUD：

```bash
cd ~/myapp
pixi run test
```

测试写法见[测试客户端](testing.md)；为什么 TestClient 能省掉端口占用问题，见[性能基准](benchmarks.md)的门禁说明。

## 5. 部署 {#deploy}

编译产物是单个可执行文件，部署时只需要 `.pixi/envs/default/lib` 里的动态库：

```bash
# 单进程
LD_LIBRARY_PATH=/opt/nova/lib ./nova-api

# 多进程（SO_REUSEPORT 内核分发）
LD_LIBRARY_PATH=/opt/nova/lib ./nova-api --workers 4
```

多 Worker 模式、主从监督与连接分发细节见[多 Worker 模型](worker.md)；systemd、健康检查与灰度发布见[生产部署](deployment.md)。

## 6. 下一步 {#next}

- 把请求体换成带校验的 struct：[请求体校验](validation.md)
- 比较框架开销与完整管线负载：[与 FastAPI/Flask 对比](comparison.md)
- 从 FastAPI 迁一个现有服务：[逐段对照](tutorial-fastapi-migration.md)
- 加可观测性：[可观测性](observability.md)
