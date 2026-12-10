# 安装与起步

## 环境要求

- Mojo 1.2.0 或更高版本（预编译包由 Mojo 1.2.0 构建）
- [pixi](https://pixi.sh) 包管理器

## 安装矩阵

| 你的目标 | 渠道 | 一条命令 | 适用范围 |
| :--- | :--- | :--- | :--- |
| 直接拿可运行工程 | 仓库 starter 模板 | `cp -r templates/starter ~/myapp && cd ~/myapp && pixi install && pixi run dev` | Linux x86-64，需 pixi |
| 直接拿可运行工程（发布后） | PyPI `nova-starter-cli` | `pip install nova-starter-cli && nova-starter new myapp` | Python 3.10+；仓库维护者配置 `PYPI_API_TOKEN` 后手动触发发布 |
| 把框架装进自己的项目 | conda `mojo-force` | `pixi workspace channel add https://prefix.dev/mojo-force && pixi add nova "mojo>=1.2.0,<2" "python>=3.14,<3.15"` | Linux x86-64，预编译 `nova.mojoc` |
| 调用 Agent HTTP API | PyPI `nova-agent` | `pip install nova-agent` | Python 3.10+，与 Mojo 框架独立 |
| 开发/调试框架本身 | 源码 | `git clone https://github.com/mojothon/nova.git && cd nova && pixi install` | 以 `-I src` 引用源码 |

目前验证平台是 Linux x86-64；macOS / Windows 尚未验证。

## 两种使用方式

- **方式 A（开发者模式）**：克隆 nova 仓库，以 `-I src` 引用源码，适合框架开发与调试。
- **方式 B（独立项目，推荐）**：把 nova 作为已发布的 conda 依赖装入全新项目，构建自己的应用，无需携带框架源码。

## 方式 A：开发者模式（克隆仓库源码）

```bash
# 克隆仓库
git clone https://github.com/mojothon/nova.git
cd nova

# 使用 pixi 安装依赖
pixi install

# 验证安装：编译并 JIT 运行一个最小探针（不启动服务）
cat > /tmp/nova_probe.mojo <<'EOF'
from nova import Nova
def main() raises:
    var app = Nova()
    print("Nova OK")
EOF
pixi run mojo run -I src /tmp/nova_probe.mojo
```

## 方式 B：作为已发布依赖创建独立应用（推荐）

nova 以 conda 包发布（内含预编译的 `nova.mojoc`，以及惰性引用的 `flare.mojoc`/`json.mojoc`，三者随包分发到 `lib/mojo/`，与 `std.mojoc` 同目录解析）。独立应用项目只需把 nova 装为依赖，**不能也不需要在自己的项目里复制框架源码**。

### 1. 准备 nova 包（channel）

从本仓库构建产物获得本地 channel（产物目录 `output/linux-64/` 即一个标准 conda channel）：

```bash
cd nova
pixi run build   # 生成 output/linux-64/nova-<version>-*.conda 与 repodata.json
```

也可直接使用线上发布的 nova channel（见[版本记录](version.md)）。

### 2. 创建并初始化独立项目

在 nova 仓库**之外**新建目录（不要在 nova 项目内创建应用）：

```bash
pixi init myapp
cd myapp
```

### 3. 配置 pixi.toml 的 channels

把 nova 所在的 channel（本地绝对路径或线上地址）加入 channels，并保留 nova 运行所需的系统 channel：

```toml
[workspace]
channels = [
    "https://conda.modular.com/max/",
    "conda-forge",
    "https://repo.prefix.dev/modular-community",
    "https://prefix.dev/mojo-force",
    "/absolute/path/to/nova/output",   # nova 包 channel（本地构建产物目录）
]
```

### 4. 安装依赖

```bash
# 显式锁 Python 3.14：发布构建链 libpython3.14，解析器可能选到旧版
pixi add nova "mojo>=1.2.0,<2" "python>=3.14,<3.15"
pixi install
```

验证安装（此时还没写 `main.mojo`，用一个最小探针即可）：

```bash
cat > /tmp/nova_probe.mojo <<'EOF'
from nova import Nova

def main() raises:
    var app = Nova()
    print("Nova OK")
EOF
# 发布包里 nova.mojoc 已在 mojo 默认搜索路径中，无需 -I
pixi run mojo run /tmp/nova_probe.mojo
```

### 5. 编写应用入口

创建 `main.mojo`：

```mojo
from nova import Nova, NovaRequest, Response, text

def hello(req: NovaRequest) raises -> Response:
    return text("Hello, Nova!")

def main() raises:
    var app = Nova()
    app.get("/hello", hello)
    app.run(port=8080)
```

### 6. 编译并运行

发布的 `nova.mojoc` 已在 mojo 默认搜索路径中，直接编译即可（不需要写 `-I`）：

```bash
pixi run mojo build -o app main.mojo
./app
```

访问 `http://localhost:8080/hello` 即可看到响应。多 worker 模式直接加参数：

```bash
./app --workers 4
```

## 第一个 Nova 应用

创建 `main.mojo`：

```mojo
from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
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

运行（方式 A 开发者模式）：

```bash
pixi run mojo run main.mojo
```

若为方式 B 独立项目，则编译成产物运行：`pixi run mojo build -o app main.mojo && ./app`（干净环境实测：`./app` 起来后 `GET /hello` → `Hello, Nova!`、`/health` → `{"status": "ok"}`）。发布的 `nova.mojoc` 已在 mojo 的默认搜索路径里，**不需要**写 `-I`；另外 pixi 环境里并不存在 `$PREFIX` 这个变量（只有 `$CONDA_PREFIX`），原先写的 `-I ${PREFIX}/lib/mojo` 会让 shell 解析成不存在的 `/lib/mojo`。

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
from nova.app import Nova
from nova.middlewares import LoggerMiddleware
from app.routers.api import api_router

def main() raises:
    var app = Nova()

    # 注册中间件
    app.add_middleware(LoggerMiddleware())

    # 注册路由组
    app.include_router(api_router)

    # 注册生命周期钩子
    app.on_startup(lambda: print("服务启动中..."))
    app.on_shutdown(lambda: print("服务正在关闭..."))

    # 启动服务
    app.run(host="0.0.0.0", port=8080)
```
