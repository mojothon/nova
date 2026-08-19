# 多 Worker 模型

Nova 支持多 Worker 进程模型，利用 `SO_REUSEPORT` 实现内核级连接分发，突破单核性能瓶颈。

## 运行时模式

### Single Process（默认）

```bash
pixi run mojo run -I src main.mojo
```

单进程运行，适合开发调试。

### Worker 模式

```bash
# 启动 4 个 Worker 进程
nova_cli --workers 4
```

Master 进程管理 Worker 生命周期，每个 Worker 独立 accept 连接。

### Master-Worker 架构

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
- **QPS 提升**：单 Worker ~23k，4 Worker ~100k+

## 使用方式

```bash
# CLI
nova_cli --workers 4

# 直接运行
pixi run mojo run -I src src/main.mojo --workers 4

# 启动脚本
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
