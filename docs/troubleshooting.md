# 故障排查

本页只收录**在仓库里真实出现过、且有明确解法**的问题。每条按「症状 → 原因 → 修复」组织；如果你的问题不在表里，先看 [支持政策](support.md) 的已知限制，再提 issue。

## 一、安装与编译

### `Mojo precompiled file is incompatible with the current version of the Mojo compiler`

- **症状**：`pixi add nova` 后编译/加载应用直接报此错。
- **原因**：`nova.mojoc` 由 Mojo 1.2.0 构建，预编译模块绑定构建它的编译器版本。发行包的 mojo 约束是 `>=1.2.0,<2`——它排不掉所有更新的 1.x，若解析到不兼容的编译器版本就会拒绝加载。这条在 CI 的 `downstream-verify` job 首次真跑时实证过。
- **修复**：新建 pixi 工程显式带上界，**不要省略**：

  ```bash
  pixi add nova "mojo>=1.2.0,<2"
  # 已装错的工程：改 pixi.toml 的 mojo 约束后重新 pixi install
  ```

  完整安装步骤见 [安装与起步](getting-started.md)。

### `undefined reference to PyGILState_Ensure`（链接失败）

- **症状**：`mojo build src/main.mojo` 到链接阶段报一堆 `undefined reference`。
- **原因**：应用经 `nova.http` 拉入了 HTTP/3 的 GIL 互操作与 SQLite 符号，裸 `mojo build` 不链 `libpython` / `libsqlite3`。**注意**：普通 hello-world 示例（只 import `Nova` / `json` / `text`）不需要这些参数——别给所有项目都套。
- **修复**：编译命令带 `-Xlinker` 三件套：

  ```bash
  pixi run mojo build -I src src/main.mojo -o nova \
    -Xlinker -L"$PWD/.pixi/envs/default/lib" -Xlinker -lpython3.14 -Xlinker -lsqlite3
  ```

  CI 的 `Build server binary` step 用的就是这条。更多见 [部署指南](deployment.md)。

### `command not found: mojo` / `mkdocs` / `nova`

- **症状**：在裸 shell 里敲 `mojo` / `mkdocs` / `nova` 找不到命令。
- **原因**：这些工具装在 pixi 环境里，不在系统 `PATH`。仓库根目前也**没有**注册 `nova` task，直接敲 `nova serve --doctor` 会失败（见 [部署指南](deployment.md) 的实测 wrapper 方案）。`nova create` 生成的工程则自带 CLI wrapper、`pixi run cli` 与 `pixi run dev`，不用找 PATH 里的 `nova`。
- **修复**：命令统一走 `pixi run`：

  ```bash
  pixi run mojo --version
  pixi run mkdocs serve          # `make doc` 内部也走这条
  pixi run gates                 # 门禁

  # 生成工程内可直接用 CLI wrapper：
  pixi run cli --help
  pixi run cli serve --doctor
  ```

  若是 CI 的 `mojo build` 找不到 mojo：确认调用走的是 `pixi run` 而不是裸 `bash`（构建脚本依赖 pixi 激活后的 `MODULAR_HOME`）。

### `-I ${PREFIX}/lib/mojo` 解析成 `/lib/mojo`

- **症状**：照旧文档写 `-I ${PREFIX}/lib/mojo`，编译报找不到模块。
- **原因**：pixi 环境里没有 `$PREFIX` 变量（只有 `$CONDA_PREFIX`），`${PREFIX}` 被 shell 解析成空串，路径变成不存在的 `/lib/mojo`。
- **修复**：**不用写 `-I`**——发布的 `nova.mojoc` 已在 Mojo 默认搜索路径里。直接 `pixi run mojo run main.mojo`。旧写法已在 [安装与起步](getting-started.md) 修正。

### `mojo run -e "..."` 报参数错误

- **症状**：`mojo run -e "from nova import Nova"` 报无法识别 `-e`。
- **原因**：Mojo 没有 `-e` / `-c` 选项，`mojo run` 只接受文件（此外只有 repl）。README 曾写过这条坏命令。
- **修复**：把探针写进文件再 `mojo run <file>`，例如：

  ```bash
  cat > /tmp/nova_probe.mojo <<'EOF'
  from nova import Nova
  def main() raises:
      var app = Nova()
      print("Nova OK")
  EOF
  pixi run mojo run -I src /tmp/nova_probe.mojo
  ```

## 二、启动与运行时

### `Startup FAILED: ... never accepted a connection (worker exit code: N)`

- **症状**：`nova serve` 的 launcher 等了 10s 仍未等到应用 accept，报 worker 退出码。
- **原因**：worker 进程在 import/启动阶段就崩了；旧版本会先骗一句 "Nova is running" 再失败，现在改成探到真的 accept 才打 ready 行。
- **修复**：按退出码定位——先看 `/tmp` 下应用日志的编译错误，再用 doctor 的 `checks[].fix` 逐项排（入口文件、libpython、link-path、端口）。`nova serve` 的退出码会透传 worker 的非零退出码。

### `AddressInUse`（多 worker 第二个进程起不来）

- **症状**：带 `--workers N` 启动时第二个 worker 报地址已被占用。
- **原因**：4.1.2 之前 `SO_REUSEPORT` 只能由 app 自己传，第三方 app 的第二个 worker 直接撞端口。4.1.2 起由 `Nova.run` 替带 worker 标记的进程打开。
- **修复**：确认用的是 ≥ 4.1.2 且**没有手写覆盖** `reuse_port=False`；自己调用 `app.run(...)` 时要传 `reuse_port=True`。机理见 [版本记录](version.md) 4.1.2 条与 [性能基准](benchmarks.md)。

### 容器"健康"但宿主访问不到 / healthcheck 假阳性

- **症状**：Docker 镜像 healthcheck 通过，但 `curl` 宿主的 `-p 8080` 无响应。
- **原因**：容器内默认监听 `127.0.0.1`，healthcheck 也在容器内打回环，于是"自己跟自己健康"。
- **修复**：容器内设 `ENV NOVA_HOST=0.0.0.0`（官方 Dockerfile 已设），或用 `app.run(host="0.0.0.0", ...)`。细节见 [部署指南](deployment.md)。

### `docker run <image> --workers 4` 参数没生效

- **原因**：镜像用了 `CMD`，`docker run <image> 参数` 会**整体替换** CMD，参数传不到二进制。
- **修复**：镜像用 `ENTRYPOINT ["/app/nova"]`，参数才能作为追加项传入（官方 Dockerfile 已如此）。

### `Mojo` 线程里调用 Python 会挂死（不是报错）

- **症状**：开了 `ssl_concurrent=True` 后服务不是变慢，而是**永远不应答**。
- **原因**：普通路由要构造 `NovaRequest` 与 DI scope，两者都会进 Python；Mojo 线程里碰 Python 是挂死而非报错。所以 `ssl_concurrent=True` 只对「全部路由都是 raw + 无中间件/hook/静态挂载/异常处理器」的 app 放行，其余直接抛错。
- **修复**：按错误提示改用对应的车道；若确实需要 Python 侧处理，用 `ssl_concurrent_python=True`（代价是串行在 GIL 上，不是高性能路径）。见 [慢端点隔离](slow-endpoints.md)。

## 三、多 worker 下的"诡异"行为

### 登录态随机掉、限流配额翻 N 倍、缓存命中率下降

- **症状**：加 `--workers N` 后，会话偶尔失效、限流失准、缓存命中率明显低于单进程。
- **原因**：`SO_REUSEPORT` 按连接哈希分发，同一客户端的两次连接不保证落同一 worker；进程内内存状态在 `N` 个 worker 下只有 `1/N` 视图。
- **修复**：会话/缓存改 Redis 后端；全局限流交给 Redis 或固定单进程；WS 房间用 `WsRoomBus`，跨进程事件用 `CrossProcessBus`/`RedisBus`。完整边界表见 [多 Worker 模型](worker.md)「跨进程状态边界」。

### `GET /metrics` 数字对不上

- **原因**：指标计数器每进程一份，`/metrics` 只反映被轮询到的那个 worker。
- **修复**：抓取侧按实例聚合（Prometheus 多 target / `sum`）。见 [可观测性](observability.md)。

## 四、开发中的常见困惑（非故障）

| 现象 | 原因 | 处理 |
|---|---|---|
| 改了 `main.mojo` 后运行看到编译日志 | Mojo 是编译型语言，`pixi run` 每次重新编译 | 正常，不是报错 |
| `len(password)` 对密码报编码歧义 | Mojo `String` 带 UTF-8 语义 | 数字节用 `len(password.bytes())` |
| `filter_eq` 列名拼错运行时无错、只查不到数据 | 列名是运行时字符串 | 自己核对列名，编译器帮不了 |
| 事务开着时再 `begin()` 报错 | ORM 的有意约束 | 先提交/回滚再开新事务 |
| JSON 里多出的字段被静默忽略 | Schema 刻意的向前兼容 | 需要就显式声明字段，见 [请求体校验](validation.md) |
| 同进程两个 app 的中间件槽互相覆盖 | 用了 `sys._nova_mw_*` 进程级槽 | 跨请求状态放明确的全局注册处，见 [中间件体系](middleware.md) |

## 五、平台限制（不是 bug，别反复排查）

- **Windows 不支持**：依赖 epoll/kqueue、`/proc` 与 POSIX 信号；正式平台是 Linux x86_64（macOS 样例偶测不承诺）。
- **Mojo 无语言级 async/await**：高并发走多 Worker / flare 事件循环 / 异步 ORM 三条路径。
- **gRPC 无 `.proto` 编译器**：protobuf 用手写 wire codec。
- **GPU 推理**：NVIDIA driver ≥ 580 + 显式 `CUDA_VISIBLE_DEVICES`；量化用 `"bfloat16"`。

完整清单见 [支持政策与维护承诺](support.md)「当前已知限制」。

## 相关文档

- [部署指南](deployment.md) — 编译、预检、systemd / Docker / 多 worker
- [安装与起步](getting-started.md) — 正确的安装命令与版本区间
- [支持政策与维护承诺](support.md) — 已知限制与支持窗口
