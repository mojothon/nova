# 安装与起步

## 环境要求

- Mojo 1.0.0 final 或更高版本
- pixi 包管理器（推荐）或 pip

## 安装

```bash
# 克隆仓库
git clone https://github.com/mojothon/nova.git
cd nova

# 使用 pixi 安装依赖
pixi install

# 验证安装
pixi run mojo run -I src -e "from nova import Nova; print('Nova OK')"
```

## 第一个 Nova 应用

创建 `main.mojo`：

```mojo
from nova import Nova
from nova.core.request import NovaRequest
from nova.http.responses import json, text

def hello(req: NovaRequest) raises -> Response:
    return text("Hello, Nova!")

def health(req: NovaRequest) raises -> Response:
    return json('{"status": "ok"}')

def main() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.get("/health", health)
    app.run(port=8080)
```

运行：

```bash
pixi run mojo run -I src main.mojo
```

访问 `http://localhost:8080/hello` 即可看到响应。

## 项目结构

推荐的 Nova 项目目录布局：

```text
myapp/
├── src/
│   ├── nova/                    # 框架源码
│   ├── app/
│   │   ├── controllers/         # 路由处理函数
│   │   ├── middlewares/         # 自定义中间件
│   │   ├── models/              # ORM 模型定义
│   │   └── routers/             # 路由注册
│   └── main.mojo                # 应用入口
├── static/                      # 静态文件
├── templates/                   # 模板文件
├── pixi.toml
└── tests/
```

## 应用入口

```mojo
from nova import Nova
from nova.app import Nova

def main() raises:
    var app = Nova()

    # 注册中间件
    from nova.middlewares import LoggerMiddleware
    app.add_middleware(LoggerMiddleware())

    # 注册路由组
    from app.routers.api import api_router
    app.include_router(api_router)

    # 注册生命周期钩子
    app.on_startup(lambda: print("服务启动中..."))
    app.on_shutdown(lambda: print("服务正在关闭..."))

    # 启动服务
    app.run(host="0.0.0.0", port=8080)
```
