# HTTP/3 (QUIC) 服务端（`nova.http.http3`）

0.8.0 起，`Nova.run(..., http3=True)` 可在同一 host 上额外启动 UDP/QUIC 监听，与 TCP（HTTP/1.1 + HTTP/2）共享同一套路由 / 中间件 / 异常处理。

## 启用方式

```mojo
from nova import Nova

var app = Nova()
app.get("/", lambda req: text("hello"))

# 启用 HTTP/3：默认与 TCP 同端口，或 http3_port 指定
app.run(host="0.0.0.0", port=8443,
        ssl_certfile="cert.pem", ssl_keyfile="key.pem",
        http3=True)          # UDP 8443
# 或 app.run(..., http3=True, http3_port=9443)
```

注意：QUIC 强制 TLS，因此必须提供 `ssl_certfile` + `ssl_keyfile`（复用 TCP 的 TLS 证书）。

## 实现要点

- H3 反应器跑在后台 pthread 上，循环镜像 flare `serve_http3`（tick → 分发已完成 H3 流 → drain egress → 单调时钟推进计时器）。
- 应用 handler 经 `ArcPointer[NovaAppHandler]` 与 TCP 监听共享（`SharedNovaHandler` 包装器，handler 本身 move-only 不可复制），两条传输共用同一路由 / 中间件 / 异常处理——写一份代码，HTTP/1.1 / HTTP/2 / HTTP/3 同时生效。
- 停止标志为自有堆上 `Atomic[DType.uint8]` cell 而非 flare 私有字段；线程入口永不跨 pthread 边界 raise，停止后 join 并释放堆 cell。
- **Python 线程状态（0.11.1 起，1.0.x 起条件化）**：H3 线程是裸 pthread，没有 Python 线程状态——在上面碰 CPython 是**段错误**。历史起点是构造 `NovaRequest` 时的首个 `Python.dict()`，崩在 CPython 3.14 的 `PyDict_New`（per-thread freelist 读未初始化的线程状态）。规避方式是请求处理期间 `PyGILState_Ensure`/`PyGILState_Release` 手动持 GIL。
- **何时才持 GIL**：「这条管线会不会碰 Python」静态不可判定，所以默认答案是保守的：**可能碰就持**。请求处理前先问 `NovaAppHandler.python_free(method, url)`，只有 Nova 能证明纯 Mojo 的请求才跳过这次握手——即命中 [raw 路由](slow-endpoints.md#2-卸载车道raw-route) 的请求，以及**整个应用只有 raw 路由**（无中间件、无 hook、无静态挂载、无自定义异常处理器）时的一切请求。判定错了的代价是段错误而不是异常，所以任何怀疑都朝「持 GIL」这一侧倒：

  ```mojo
  var app = Nova()
  app.disable_openapi_docs()          # run() 默认挂 /openapi.json + /docs（普通路由 ⇒ Python-bound）
  app.raw_get("/heavy", heavy)        # 纯 Mojo 契约
  app.run(..., http3=True)            # 这条路由在 H3 上不持 GIL
  ```

- **构建要求不变**：`PyGILState_Ensure` 这个符号仍在二进制里被引用（链接期解析），所以**构建含 HTTP/3 的 nova 应用仍必须链接 libpython**（与 `nova.orm.SQLiteFFIDriver` 的 `-lsqlite3` 同模式）：

  ```bash
  mojo build -I src src/main.mojo -o nova \
      -Xlinker -L"<pixi-env>/lib" -Xlinker -lpython3.14
  ```

  `mojo run`/JIT 无法解析外部符号，须 `mojo build`（与 sqlite-ffi 行为一致）。不启用 `http3=True` 的应用不受影响（符号在链接期解析，运行时不执行）。

## 客户端验证

测试用 flare 原生 H3 客户端 + REQUIRED CA 校验，覆盖 GET / POST / 404 与 TCP handler 共享断言（`tests/test_h3.mojo`，run_tests.sh 节 65）。
