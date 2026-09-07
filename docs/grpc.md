# gRPC（`nova.grpc`）

Nova 的 gRPC 能力来自 Flare 的完整实现（unary / 服务端流 / 客户端流 / 双向流，
基于 HTTP/2 reactor），它长期停留在「生态边界」：`nova` 内没有 `grpc` 模块、没有
文档，想用 gRPC 的应用必须自己包一层 `flare.grpc`。`nova.grpc` 把这个缺口收回内核
（PLAN §三 生态边界，2026-09-07）：它是 `flare.grpc` 的**单一窗口**——与
`nova.http` 同规则，应用代码不应直接 import `flare.*`——并把多方法 / 多服务组合的
官方姿势固定下来。

当前没有 `.proto` 编译器，protobuf 消息用手写 wire codec 表达
（`ProtoWriter` / `ProtoReader`，见下）；wire 层之外的标准件——trailer 状态、
metadata、interceptor、`grpc.health.v1.Health`、`grpc.reflection.v1alpha`——开箱即用。

## 快速开始：服务端

Flare 的服务模型是一个 handler 看到每个请求的 `:path`（`/<pkg.Service>/<Method>`），
因此**一个 handler 可以服务任意多个方法**。标准做法是写一个组合 handler：每个服务
（应用服务或标准服务）是一个普通字段，`serve_unary` 按 `ctx.path` 转发：

```mojo
from nova.grpc import (
    GrpcCallContext, GrpcUnary, GrpcUnaryReply, GrpcService,
    GrpcStatus, GRPC_STATUS_UNIMPLEMENTED,
    HealthService, HEALTH_SERVING,
)
from nova.http import HttpServer
from flare.net import SocketAddr

struct EchoHandler(Copyable, GrpcUnary, Movable):
    """/nova.demo.Echo/Echo —— 回显请求里的 message。"""
    def __init__(out self):
        pass
    def serve_unary(mut self, ctx: GrpcCallContext,
                    request_bytes: Span[UInt8, _]) raises -> GrpcUnaryReply:
        var message = decode_echo(request_bytes)
        var w = ProtoWriter()
        w.write_string(1, "echo:" + message)
        return GrpcUnaryReply.ok(w.take())

struct DemoServices(Copyable, GrpcUnary, Movable):
    var echo: EchoHandler          # 应用服务
    var health: HealthService      # 标准 grpc.health.v1.Health

    def __init__(out self, echo: EchoHandler, health: HealthService):
        self.echo = echo.copy()
        self.health = health.copy()

    def serve_unary(mut self, ctx: GrpcCallContext,
                    request_bytes: Span[UInt8, _]) raises -> GrpcUnaryReply:
        if ctx.path == "/nova.demo.Echo/Echo":
            return self.echo.serve_unary(ctx, request_bytes)
        if ctx.path == "/grpc.health.v1.Health/Check":
            return self.health.serve_unary(ctx, request_bytes)
        return GrpcUnaryReply.err(GrpcStatus.err(
            GRPC_STATUS_UNIMPLEMENTED, "no such method " + ctx.path))

def main() raises:
    var health = HealthService()
    health.set_status("", HEALTH_SERVING)     # 整体状态 = SERVING
    var service = GrpcService(
        DemoServices(echo=EchoHandler(), health=health))
    var srv = HttpServer.bind(SocketAddr.parse("127.0.0.1:50051"))
    srv.serve(service^)                        # 阻塞,独立 gRPC 端口
```

组合服务走字段引用，标准服务（`HealthService`、`ReflectionService`）与业务服务一视
同仁——这就是一个端口上多个 `pkg.Service` 的组合方式。服务端流 / 客户端流 / 双向流
handler（`GrpcStreamingService` / `GrpcClientStreamingService` 等）的组合模式相同。

## 快速开始：客户端

```mojo
from nova.grpc import GrpcClient, GrpcMetadata

def main() raises:
    var ch = GrpcClient("http://127.0.0.1:50051")   # h2c 明文
    var meta = GrpcMetadata()
    meta.append_text("x-request-id", "req-42")
    var r = ch.call("/nova.demo.Echo/Echo",
                    encode_echo("hello"), metadata=meta)
    if r.is_ok():
        print("echo:", decode_echo(r.message))
    else:
        print("status", r.status.code, r.status.message)
```

unary 调用的状态码（grpc-status）经 **trailer** 传输；Flare 的 H2 客户端把 trailing
HEADERS 并入 `r.headers`，所以 trailer metadata 与普通响应头一样可读。四种流式调用
返回 `GrpcServerStream` / `GrpcBidiStream` 句柄。

## 手写 proto3 消息

消息编码遵循 proto3 wire format（varint / 定长 / 长度前缀三种 wire type）。低层
writer 总是写出字段（不做 proto3 默认值省略），需要默认值策略时在消息编解码里自行
跳过——`flare.grpc.health` 即按此约定书写：

```mojo
from nova.grpc import ProtoWriter, ProtoReader, WIRE_LEN

def encode_echo(message: String) raises -> List[UInt8]:
    var w = ProtoWriter()
    w.write_string(1, message)          # field 1 = string message
    return w.take()

def decode_echo(buf: Span[UInt8, _]) raises -> String:
    var r = ProtoReader(buf)
    while r.has_more():
        var t = r.read_tag()
        if t[0] == 1 and t[1] == WIRE_LEN:
            return r.read_string()
        r.skip(t[1])                    # 未知字段跳过(proto3 前向兼容)
    return String("")
```

`int64` / `enum` 用 `write_int64` / `read_int64`、`write_enum` / `read_enum`，
浮点与定长类型见 `flare.grpc.proto` 的文档。

## 回归网

这是 gRPC 生态的第一个真实回归网：`tests/grpc_echo_server.mojo`（组合 handler，
含标准 health service）与 `tests/test_grpc.mojo`（真实 h2c 环回客户端）覆盖 unary
往返、trailer metadata、initial→trailing 透传、健康检查 SERVING /
SERVICE_UNKNOWN、未知方法 UNIMPLEMENTED，由 `tests/run_tests.sh` §79 编排
（`pixi run mojo run` 可独立复现）。

## 备注

- gRPC 使用独立端口/独立 `HttpServer` 是官方常见实践；与 Nova HTTP 应用并存时，
  两者各自 `bind` 即可。
- `nova.grpc` 的全部名字是 `flare.grpc` 的 re-export；wire 层细节的权威语义见
  Flare 模块文档。
