# 开发工具与热重载（`nova.cli`）

`nova` CLI 提供项目脚手架、模型生成与进程管理；热重载开发服务器基于轮询式文件监控（`os.stat`，零外部依赖），改码即重启。

> **CLI 的可用性（先读这段）**：`nova` 可执行文件**不在已发布的 conda 包里**——`pixi install` 后
> PATH 中并没有 `nova` 命令。下面的命令适用于**持有仓库源码**、自行构建 CLI 的开发者
> （构建方法见 [deployment.md](deployment.md) 的「写一个顶层 wrapper」示例）。
> 发布包用户若要跑应用，用 `mojo build` + `./app` 即可，见 [getting-started.md](getting-started.md)；
> 若要 `serve --doctor` 这类 CLI 能力，按 [deployment.md](deployment.md) 从源码构建 CLI wrapper。

## CLI 命令

```bash
nova create myapp                        # 脚手架新项目
nova make:model User name:String role:String  # 生成 NovaModel struct
nova run                                 # 单 worker，编译后启动
nova run --reload                        # 开发模式：热重载
nova run --workers 8                     # 生产：8 worker
nova run --port 9000 --workers 4         # 自定义端口 + 多 worker
nova run --entry src/main.mojo           # 指定入口文件（默认 src/main.mojo）
nova --help                              # 帮助
```

| 选项 | 说明 | 默认值 |
|------|------|--------|
| `--host TEXT` | 绑定地址 | `127.0.0.1` |
| `--port INT` | 绑定端口 | `8080` |
| `--workers INT` | worker 进程数 | `1` |
| `--reload` | 启用热重载（开发模式） | 关闭 |
| `--entry TEXT` | 入口 `.mojo` 文件 | `src/main.mojo` |

## Runner（进程管理）

`Runner(entry="src/main.mojo", binary="nova_server", host="127.0.0.1", port=8080, workers=1, reload=False)` 是 CLI 后端：

| 方法 | 说明 |
|------|------|
| `build()` | 用原生 libc `system(3)` 执行 `mojo build <entry> -o <binary>`，失败返回 `False` 且不重启 |
| `start_workers(list)` / `stop_workers(list)` | 通过 `subprocess.Popen` 拉起 / 终止 N 个 worker 进程 |
| `run_once()` | 生产模式：编译一次 → 启动 N worker → 阻塞等待退出 |
| `run_with_reload()` | 开发模式：编译启动后进入监控循环，源码变更自动重建并重启 |

## 热重载

### CLI 方式

`nova run --reload` 即热重载开发模式：监控入口文件所属源码树，检测到 `.mojo` 变更后重新编译并重启服务。

### 编程方式

```mojo
from nova.cli.dev import DevServer, nova_dev

# 方式一：DevServer 类（命令 + 监控目录）
var cmd = List[String]("./nova_server")
var dirs = List[String]("src/")
var dev = DevServer(cmd, dirs)
dev.set_poll_interval(1.0)      # 轮询间隔（秒）
dev.add_exclude("*.pyc")        # 追加排除模式
dev.start()                     # 阻塞运行

# 方式二：便捷函数
nova_dev(List[String]("./nova_server"), List[String]("src/"), poll_interval=1.0)
```

`DevServer(cmd, watch_dirs)` 用轮询快照（mtime + size）检测变更；`set_poll_interval(seconds)` 调轮询频率，`add_exclude(pattern)` 忽略特定文件。内置排除 `__pycache__`、`*.pyc`、`*.db`、`*.db-shm`、`*.db-wal`，避免缓存与数据库文件触发重启。`start()` 阻塞并接管子进程生命周期：变更即终止旧进程 → 重启新进程，`Ctrl+C` 干净退出。

## 设计要点

编译走原生 `system(3)`（无 Python 跳转），进程管理走 `subprocess`；轮询监控不依赖 inotify / watchdog，跨平台一致。生产用 `run_once()` 配多 worker（结合 `nova.worker` 的 SO_REUSEPORT 内核级分发），开发用 `run_with_reload()` / `DevServer` 保证迭代速度。

## 测试

`tests/test_devtools.mojo` 覆盖脚手架与模型生成器，热重载与进程生命周期由 `nova.cli.runner` / `nova.cli.dev` 内部逻辑承载，随 `tests/run_tests.sh` 全量门禁验证。
