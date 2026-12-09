# 生产部署

本页把仓库里已经存在的部署资产串成一条路径：编译 → 预检 → 选一种运行方式 → 多 worker 调优。
所有命令中的路径以仓库根目录为基准；部署到 `/opt/nova` 时把相对路径换成绝对路径即可。

## 部署模型：为什么不是一个静态二进制

Nova 的编译产物**不是**静态链接的单文件。它在运行时仍依赖三类外部资源：

- **共享库**：`libflare_*.so` 等，随 pixi 环境装在 `.pixi/envs/default/lib/`；
- **Python 运行时**：DI、ORM、模板、bcrypt 等通过 Python 互操作调用，需要 `libpython3.14.so`；
- **环境变量**：跨机裸执行时必须显式导出（见下表）。

所以生产环境要么**携带完整 pixi 环境**（systemd / 裸机方案），要么**用官方 Docker 镜像**（已把这些打进镜像）。不要试图只拷贝 `nova` 二进制到一台干净机器上运行。

| 变量 | 作用 | 什么时候必须设 |
|---|---|---|
| `LD_LIBRARY_PATH` | 找到 `libflare_*.so` / `libpython` | 所有跨机部署（systemd unit / Docker 镜像已内置） |
| `PYTHONPATH` | 找到 `mojo-bcrypt`（原生 KDF） | 用了 `nova.security.hash` legacy 校验时；否则可省略 |
| `CONDA_PREFIX` / `MODULAR_HOME` / `MOJO_PYTHON_LIBRARY` | 编译器/解释器定位 | 运行编译产物时通常无需；编译或 doctor 诊断时需要 |

完整依赖版本与构建号见仓库根 `DEPENDENCIES.md`。

## 一、编译产物

开发树里两种方式二选一：

```bash
# 开发/验证也必须先编译（JIT 解析不了 PyGILState_*）
pixi run mojo build -I src src/main.mojo -o nova-dev \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3 && \
  ./nova-dev --workers 4

# 编译成生产二进制（systemd / Docker 用）
pixi run mojo build -I src src/main.mojo -o /opt/nova/nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
```

> **为什么带 `-Xlinker` 三件套**：`src/main.mojo` 通过 `nova.http` 拉入了 HTTP/3（GIL 互操作）与 SQLite 符号，裸 `mojo build` 会 `undefined reference to PyGILState_Ensure` 而链接失败；JIT（`mojo run`）更直接报 `Symbols not found: [ PyGILState_Release, PyGILState_Ensure ]`，所以开发验证也必须走上面的 `mojo build`。普通用户示例（只 import `Nova` / `json` / `text`）不需要这三个参数。CI 的 `Build server binary` 步骤用的就是上面这条命令。
>
> **平台边界**：发布矩阵目前仍以 `linux-64` 为主；`osx-arm64` 走手动 `probe-osx` 链，Windows 没有 Mojo 构建。`nova create` 因此只声明 `platforms = ["linux-64"]`，不要在没有发布件的情况下盲目加平台。
>
> **reload 版本提示**：`pixi run dev` 的 reload 循环在本仓库 main 已修复 GIL 卡住问题，但 5.0.2 及更早的发布包仍会只起服、不重载；遇到时先 `pixi update` 到包含该修复的 nova 版本。

## 二、运行方式

### 方式 A：systemd（Linux 裸机，推荐）

仓库自带 [`deploy/nova.service`](https://github.com/mojothon/nova/blob/main/deploy/nova.service)，已配置 `User=www-data`、`Restart=on-failure`、资源上限与 `SIGTERM` 优雅关闭。

```bash
sudo mkdir -p /opt/nova /var/lib/nova
sudo cp -r src pixi.toml pixi.lock README.md /opt/nova/
cd /opt/nova && pixi install
pixi run mojo build -I src src/main.mojo -o /opt/nova/nova \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
sudo cp deploy/nova.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now nova
sudo systemctl status nova
```

unit 里已经写了 `Environment=LD_LIBRARY_PATH=...` / `PYTHONPATH=...`、`LimitNOFILE=65536`、`TimeoutStopSec=15`。如需调整 worker 数，编辑 `ExecStart=/opt/nova/nova --workers N` 后 `daemon-reload`。

### 方式 B：Docker

```bash
docker build -t nova:5.0.2 .
docker run --rm -p 8080:8080 nova:5.0.2 --workers 4
```

镜像关键点（详见仓库根 `Dockerfile`）：

- `FROM ghcr.io/prefix-dev/pixi:latest` —— 自带完整 pixi 运行时；
- `ENV NOVA_HOST=0.0.0.0` —— 容器内监听回环会让宿主 `-p` 访问不到（healthcheck 也会"假健康"）；
- `ENTRYPOINT ["/app/nova"]` 而非 `CMD` —— 否则 `docker run <image> --workers 4` 的参数传不进二进制；
- 内置 `HEALTHCHECK`，探测 `http://127.0.0.1:8080/health`。

> **生产加固提醒**：当前 Dockerfile 是单阶段构建、以 root 运行、且未 pin base image digest。对安全有硬要求时，建议自行加多阶段 + 非 root 用户（`USER www-data`）+ digest pin，并在 CI 里加一次 `docker build` 冒烟——目前 CI 不构建 Docker 镜像，镜像坏了不会被现有门禁发现。

### 方式 C：反向代理 + TLS

Nova 自身可以终结 TLS（`app.run(ssl_certfile=...)`），但生产更常见的是让 Nginx / Caddy 做 TLS 终结，Nova 只监听 `127.0.0.1`。注意：

- 若开启 `ssl_concurrent=True`，它只对**纯 raw 路由 + 无中间件/hook/静态挂载/异常处理器**的 app 放行，否则直接抛错（普通路由要构造 `NovaRequest` 与 DI scope，会进 Python，在 Mojo 线程里碰 Python 是挂死而非报错）。细节见 [慢端点隔离](slow-endpoints.md) 与 [性能基准](benchmarks.md)。

## 三、多 worker 的部署含义

`--workers N` 用 `SO_REUSEPORT` 让内核按连接哈希分发；master 只监督重启，不在 worker 间转发消息。因此：

- **同一个客户端的两次连接不保证落在同一 worker**；
- 进程内内存状态在 `N` 个 worker 下只有 `1/N` 视图——限流、内存会话、内存缓存、WS 房间、SSE 重放缓冲、事件总线、指标计数器、并发闸门都受影响。

**上线前必读** [多 Worker 模型](worker.md) 的「跨进程状态边界」表。常用组合：会话/缓存用 Redis 后端，WS 房间用 `WsRoomBus`，跨进程事件用 `CrossProcessBus`（同机）或 `RedisBus`（跨主机），指标在 Prometheus 侧按实例聚合。

worker 数的经验起点是 `min(核数, 4)`；`--workers` 超过核数时 doctor 会报 warn。

## 四、部署前预检

编译完、上线前，应在目标机器用同一套环境回答"现在能不能起得来"。框架内置了 `--doctor` 预检（JSON 报告，16+ 项检查：入口文件、libpython、link-path、端口占用、host 暴露、worker 数等），它不 bind、不 fork、不二次 import 应用：

> ⚠️ **现状说明**：`nova` 可执行文件目前**未安装到 pixi task / PATH**，`production-toolkit.md` 里写的 `nova serve --doctor` 直接敲会 `command not found`。由 `nova create` 生成的工程自带一个 CLI wrapper、`pixi run cli` 与 `pixi run dev` task，可在工程内跑 `pixi run cli make:model ...` / `pixi run cli serve --doctor`，或用 `pixi run dev` 热重载。下面给出一条**实测可跑**的本地调用方式（Mojo 禁止包内 `main`，CLI 被导出为可导入的 `run_cli()` 函数，需要一个顶层 wrapper）。
>
> wrapper 里**必须 `exit(run_cli())`**：`run_cli()` 返回进程退出码，写成 `_ = run_cli()` 会把它丢掉——`--doctor` 报告 `ok:false` 时 shell 仍拿到 0，CI 预检永远绿灯（仓库自身的 `src/main_cli.mojo` 就是正确写法）。发布包用户无需 `-I src`：已实测仅凭安装好的 `nova` 包即可编译。

```bash
# 1) 写一个顶层 wrapper（CLI 入口是 nova.cli.nova_cli.run_cli()，不是 main）
cat > /tmp/nova_cli.mojo <<'EOF'
from std.sys import exit
from nova.cli.nova_cli import run_cli

def main() raises:
    exit(run_cli())
EOF

# 2) 编译成 CLI 二进制（仓库内用 -I src；只装了发布包则去掉 -I src）
pixi run mojo build -I src /tmp/nova_cli.mojo -o /tmp/nova-cli \
  -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3

# 3) 跑预检（输出 JSON 报告，阻塞项失败时退出码 1）
#    必须走 pixi run：直接执行二进制时 mojo 不在 PATH，doctor 的 compiler 项会误报 fail
pixi run /tmp/nova-cli serve --doctor --port 8080 --workers 4
```

`pixi run test-serve-doctor` 跑的是 doctor 的契约测试（不产出 CLI 二进制）。报告里 `ok: false` 时按每条 `checks[].fix` 处理——比如端口被占用时 `checks[].name` 为 `port-free`、`status` 为 `fail`。

没有 doctor 可用时，最小人工门禁是：

```bash
# 1) 用上面编出的 ./nova-dev 起服（生产环境换成 /opt/nova/nova）
./nova-dev --workers 1 > /tmp/nova.log 2>&1 &
curl -fsS http://127.0.0.1:8080/health
# 2) 端口确实被占用（确认不是空跑）
ss -ltnp | grep ':8080'
```

## 五、外部数据库

同步 ORM 目前 SQLite 开箱可用；PostgreSQL / MySQL 走共享 `DatabaseDriver` 契约 + asyncpg 异步引擎。本地起真实服务做冒烟：

```bash
docker compose -f deploy/docker-compose.db.yml up -d
# PG 在 15432、MySQL 在 13306（避开本机默认端口）
```

连接串与故障注入脚本见 [ORM](orm.md) 与 [ORM 会话与会话池](orm-session.md)。

## 六、上线检查清单

- [ ] `pixi run test` 收尾为 `ALL TESTS PASSED` 且 failed 为 0
- [ ] `pixi run gates-full` 全绿（含零警告、文档片段、全量测试）
- [ ] 目标机 `pixi install` 后 `LD_LIBRARY_PATH` / `PYTHONPATH` 已就绪
- [ ] doctor（或人工门禁）全部阻塞项通过，`--workers` 未超过核数
- [ ] 有状态组件已按 [worker.md](worker.md) 换成跨进程后端（Redis / CrossProcessBus / WsRoomBus / SseJournal）
- [ ] `GET /health` 经反向代理可达，不只是容器内可达
- [ ] systemd 的 `Restart=on-failure` 与 `TimeoutStopSec` 已按应用启动时间调整
- [ ] 监控已接：指标端点 + [可观测性](observability.md) 的 Grafana 面板 / 告警模板

## 相关文档

- [多 Worker 模型](worker.md) — 进程模型与跨进程状态边界
- [生产工具箱](production-toolkit.md) — 阻塞任务隔离、事件广播、调度、SSE 续传、doctor
- [支持政策与维护承诺](support.md) — 平台承诺、已知限制、安全更新
- [可观测性](observability.md) — 指标、面板、告警
