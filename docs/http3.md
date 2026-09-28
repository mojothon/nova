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
- **何时才持 GIL**：「这条管线会不会碰 Python」静态不可判定，所以默认答案是保守的：**可能碰就持**。请求处理前先问 `NovaAppHandler.python_free(method, url)`，只有 Nova 能证明纯 Mojo 的请求才跳过这次握手——即命中 [raw 路由](slow-endpoints.md#2-raw-route) 的请求、**声明过 `python_free=True` 的普通路由**（且应用没装 hook / 静态挂载 / 自定义异常处理器，装的中间件也都承诺了 `python_free`），以及**整个应用都是纯的**（同上三类都没装、装的中间件都承诺过、且没有未做承诺的普通路由）时的一切请求。判定错了的代价是段错误而不是异常，所以任何怀疑都朝「持 GIL」这一侧倒：

  ```mojo
  var app = Nova()
  app.raw_get("/heavy", heavy)        # 纯 Mojo 契约
  # 别调 app.enable_openapi_docs()：托管的 /docs + /openapi.json 是普通路由 ⇒ Python-bound
  app.run(..., http3=True)            # 这条路由在 H3 上不持 GIL
  ```

- **中间件可以为自己担保**（4.2 起）：中间件同样先于 handler 跑，所以它一度会让任何 `python_free=True` 的承诺失效 —— 闭包是看不进去的。现在 `MiddlewareHandler` 带 `python_free` 标记：Nova 自带的八个中间件都打上了（它们的调用链上一处 Python 接触都没有），装了它们不影响上面那三条判定；第三方中间件不打标记就仍按「可能碰 Python」算 —— **沉默不是承诺**，判定错了的代价是段错误。

- **构建要求不变**：`PyGILState_Ensure` 这个符号仍在二进制里被引用（链接期解析），所以**构建含 HTTP/3 的 nova 应用仍必须链接 libpython**（与 `nova.orm.SQLiteFFIDriver` 的 `-lsqlite3` 同模式）：

  ```bash
  mojo build -I src src/main.mojo -o nova \
      -Xlinker -L"<pixi-env>/lib" -Xlinker -lpython3.14
  ```

  `mojo run`/JIT 无法解析外部符号，须 `mojo build`（与 sqlite-ffi 行为一致）。不启用 `http3=True` 的应用不受影响（符号在链接期解析，运行时不执行）。

## 协议矩阵与回落

三条传输各有各的前提，**能不能多路复用取决于最后一跳落在哪一格**：

| 传输 | 前提 | 多路复用 | 现状 |
|------|------|---------|------|
| HTTP/3（QUIC） | UDP（默认 443）未被屏蔽 + TLS | ✅ | `http3=True` 启用；QUIC 强制 TLS |
| HTTP/2 over TLS | TCP + TLS，ALPN 协商 `h2` | ✅ | `ssl_certfile` + `ssl_keyfile` 一给就有；nova 侧 ALPN 通告 `["h2", "http/1.1"]`，握手后按协商结果派发到 `flare.http2.Http2Connection` |
| HTTP/2 cleartext（h2c） | 明文 TCP + 客户端直接发 preface（RFC 9113 §3.4 prior knowledge） | ✅ | 明文端口的 reactor 会做 preface peek，实测 `GET /` 返回 200 |
| HTTP/2 cleartext 升级 | 明文 TCP + `Upgrade: h2c`（RFC 7540 §3.2） | ✅ | **接受**（2026-09-20 实测）：回 `101 Switching Protocols` 并紧跟 SETTINGS 帧，curl 不加 `--http2-prior-knowledge` 也在明文端口说满 HTTP/2。能力在上游 flare（明文服务器是 `nova.http.server` 对 `flare.http.HttpServer` 的一行转发），钉子 `tests/test_wire_protocol.mojo: case_an_h2c_upgrade_is_answered_101` |
| HTTP/1.1 | 任何情况 | ❌ | 兜底 |

**UDP 443 被屏蔽时**（企业网络常见）客户端退回 TCP，此时：

- TLS 终止在 Nova 上 → ALPN 协商 `h2`，**多路复用不丢**，只是失去 H3 的队头阻塞消除与 0-RTT。
- TLS 终止在 LB / 网关上 → 最后一跳是明文：两条 h2c 入口都通（prior knowledge 或 `Upgrade: h2c` 升级握手），多路复用不丢。
- 无论哪种，**H3 不可用不会把应用打回 H1**——前提是最后一跳还能说 h2（明文端口现在两条入口都能）。

自己验一遍（两条命令）：

```bash
# h2 over TLS：ALPN 协商结果 + 响应
curl -sv --http2 https://127.0.0.1:8443/ 2>&1 | grep -i "ALPN\|HTTP/2"

# h2c prior knowledge（明文端口）
curl -sv --http2-prior-knowledge http://127.0.0.1:8000/ 2>&1 | grep -i "HTTP/1.1\|HTTP/2"

# h2c 升级握手（明文端口，客户端只做 Upgrade）
curl -sv --http2 http://127.0.0.1:8000/ 2>&1 | grep -i "101\|HTTP/2"
```

## 客户端验证

测试用 flare 原生 H3 客户端 + REQUIRED CA 校验，覆盖 GET / POST / 404 与 TCP handler 共享断言（`tests/test_h3.mojo`，run_tests.sh 节 65）。
