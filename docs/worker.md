# 多 Worker 模型

Nova 支持多 Worker 进程模型，利用 `SO_REUSEPORT` 实现内核级连接分发，突破单核性能瓶颈。CLI 参数通过 `/proc/self/cmdline` 读取（Mojo 编译后 `sys.argv` 为空）。

## 运行时模式（三模式）

### 1. Single Process（默认）

```bash
pixi run mojo run -I src src/main.mojo
```

单进程运行，适合开发调试。无需额外参数。

### 2. Worker 模式（`--worker`）

```bash
pixi run mojo run -I src src/main.mojo --worker
```

以从属进程方式运行：当前进程作为 worker 加入由外部 master 管理的进程组，自身不承担监督职责。

### 3. Master-Worker 模式（`--workers N`）

```bash
pixi run mojo run -I src src/main.mojo --workers 4
```

当前进程成为 master，监督 N 个 worker 子进程：每 500ms 轮询 worker 存活状态，崩溃自动重启；优雅停机（SIGTERM → 等待 10s → SIGKILL）。

## Master-Worker 架构

```
┌────────────────────────────────────┐
│         Master Process             │
│  ┌──────────────────────────────┐ │
│  │     Worker Manager           │ │
│  │  poll() / spawn / restart   │ │
│  └──────────────────────────────┘ │
└────────────────────────────────────┘
           │         │         │
    ┌──────┘    ┌────┘    └──────┐
    ▼           ▼                ▼
┌────────┐ ┌────────┐     ┌────────┐
│Worker 1│ │Worker 2│ ... │Worker N│
│epoll   │ │epoll   │     │epoll   │
│SO_REUSE│ │SO_REUSE│     │SO_REUSE│
└────────┘ └────────┘     └────────┘
    │           │                │
    └───────────┴────────────────┘
           Kernel (SO_REUSEPORT)
                  │
              Port 8080
```

## 特性

- **内核级负载均衡**：`SO_REUSEPORT` 实现连接均匀分发
- **进程隔离**：Worker 崩溃不影响其他 Worker
- **自动重启**：Master 每 500ms 轮询，崩溃 Worker 自动拉起
- **优雅关闭**：SIGTERM → 等待 10s → SIGKILL
- **QPS 提升**：单 Worker 31,182，4 Worker 117,614（扩展比 3.77x，近线性）

## 使用方式

```bash
# 主从监督模式（推荐，SO_REUSEPORT 内核分发）
pixi run mojo run -I src src/main.mojo --workers 4

# 从属 worker 模式
pixi run mojo run -I src src/main.mojo --worker

# 启动脚本（start_workers.sh）
bash start_workers.sh
```

## 技术实现

### 进程管理

基于 Python `subprocess.Popen` 创建 Worker 子进程，Master 通过 `os` 模块管理进程生命周期。

### Worker 启动

Worker 继承父进程环境变量（用于共享库发现），通过 `/proc/self/cmdline` 读取 CLI 参数（Mojo 编译后 `sys.argv` 为空）。

### 端口复用

所有 Worker 共享同一个端口，内核通过哈希算法将连接分发给不同的 Worker：

```mojo
app.run(host="0.0.0.0", port=8080, reuse_port=True)
```

### 配置文件

```bash
# start_workers.sh
export NOVA_WORKERS=4
export NOVA_HOST=0.0.0.0
export NOVA_PORT=8080
```
