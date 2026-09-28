"""``nova.grpc`` — framework-level gRPC window over Flare's stack.

**Why this module exists (PLAN §三 生态边界 — 2026-09-07 回吸).**
Flare ships a complete gRPC implementation — unary, server-streaming,
client-streaming, and bidirectional calls over its HTTP/2 reactor, plus
length-prefix-message framing, proto3 wire codecs, metadata, status,
interceptors, the standard ``grpc.health.v1.Health`` service and the
``grpc.reflection.v1alpha`` protocol.  For a long time that stack was
*ecosystem-side*: ``src/nova`` had no ``grpc`` module and no docs, so an
app that wanted gRPC had to wrap Flare itself.  ``nova.grpc`` closes
that seam: it is the single window onto ``flare.grpc`` (same rule as
``nova.http`` — application code never imports ``flare.*`` directly)
and it makes the multi-service / multi-method composition story
concrete, which Flare's per-method ``GrpcUnary`` trait leaves to the
caller.

**Server model.**  One :class:`flare.grpc.GrpcService[H]` mounts one
``GrpcUnary`` handler onto a Flare ``HttpServer``.  The handler sees
every H2 request whose ``:path`` is ``/<pkg.Service>/<Method>`` via
:class:`GrpcCallContext`; a single handler can therefore dispatch many
methods.  Compose standard services as fields of one handler struct and
switch on ``ctx.path``:

```mojo
from nova.grpc import (
    GrpcUnary, GrpcCallContext, GrpcUnaryReply, GrpcService,
    GrpcStatus, GRPC_STATUS_UNIMPLEMENTED,
    HealthService, HEALTH_SERVING,
)
from nova.http import HttpServer
from flare.net import SocketAddr

struct EchoHandler(Copyable, GrpcUnary, Movable):
    fn serve_unary(
        mut self, ctx: GrpcCallContext, req: Span[UInt8, _]
    ) raises -> GrpcUnaryReply:
        # decode req -> reply bytes; ok() / err() factories fill the status
        return GrpcUnaryReply.ok(reply_bytes)

struct DemoServices(Copyable, GrpcUnary, Movable):
    var echo: EchoHandler          # /nova.demo.Echo/Echo
    var health: HealthService      # /grpc.health.v1.Health/Check (+Watch)

    fn serve_unary(
        mut self, ctx: GrpcCallContext, req: Span[UInt8, _]
    ) raises -> GrpcUnaryReply:
        if ctx.path == "/nova.demo.Echo/Echo":
            return self.echo.serve_unary(ctx, req)
        if ctx.path == "/grpc.health.v1.Health/Check":
            return self.health.serve_unary(ctx, req)
        return GrpcUnaryReply.err(
            GrpcStatus.err(GRPC_STATUS_UNIMPLEMENTED,
                           "no such method " + ctx.path)
        )

def main() raises:
    var srv = HttpServer.bind(SocketAddr.parse("127.0.0.1:50051"))
    srv.serve(GrpcService(DemoServices(echo=EchoHandler(),
                                       health=HealthService())))
```

Flare's server-streaming / client-streaming / bidi handlers follow the
same composition pattern (``GrpcStreamingService[H]``, etc.).

**Client model.**  One :class:`GrpcClient` per server, unary calls via
``call("/pkg.Service/Method", bytes)``; streaming calls return
:class:`GrpcServerStream` / :class:`GrpcBidiStream` handles.

```mojo
from nova.grpc import GrpcClient

def main() raises:
    var ch = GrpcClient("http://127.0.0.1:50051")   # h2c cleartext
    var r = ch.call("/nova.demo.Echo/Echo", req_bytes)
    if r.is_ok():
        print("echo:", String(r.message))
```

**proto3 without codegen.**  gRPC payloads are protobuf messages and
this project has no ``.proto`` compiler; messages are hand-written with
:class:`ProtoWriter` / :class:`ProtoReader` (always-emit low-level
writers — apply the proto3 default-skip policy yourself, as
``flare.grpc.health`` does).  Example:

```mojo
from nova.grpc import ProtoWriter, ProtoReader, WIRE_LEN

fn encode_req(msg: String) raises -> List[UInt8]:
    var w = ProtoWriter()
    w.write_string(1, msg)          # field 1 = string message
    return w.take()

fn decode_reply(buf: Span[UInt8, _]) raises -> String:
    var r = ProtoReader(buf)
    while r.has_more():
        var t = r.read_tag()
        if t[0] == 1 and t[1] == WIRE_LEN:
            return r.read_string()
        r.skip(t[1])
    return String("")
```

Wire-level pieces (framing, compression flags) and the protocol
reflector remain available through this window for advanced use.

All names below are re-exported from ``flare.grpc``; see Flare's
module docs for the authoritative semantics of each.
"""

# Unary client + streaming handles (flare.grpc.client / .streaming).
from flare.grpc import (
    GrpcCallResult,
    GrpcClient,
    GrpcBidiStream,
    GrpcServerStream,
)

# proto3 wire codec (flare.grpc.proto).
from flare.grpc import (
    ProtoReader,
    ProtoWriter,
    WIRE_VARINT,
    WIRE_I64,
    WIRE_LEN,
    WIRE_I32,
)

# Interceptors (flare.grpc.interceptor).
from flare.grpc import (
    GrpcInterceptor,
    Intercepted,
)

# Server reflection (flare.grpc.reflection).
from flare.grpc import (
    ReflectionBidiHandler,
    ReflectionRequest,
    ReflectionService,
    REFLECT_FILE_BY_FILENAME,
    REFLECT_FILE_CONTAINING_SYMBOL,
    REFLECT_FILE_DESCRIPTOR_RESPONSE,
    REFLECT_LIST_SERVICES,
)

# Standard grpc.health.v1.Health (flare.grpc.health).
from flare.grpc import (
    HealthService,
    HealthWatchHandler,
    HEALTH_UNKNOWN,
    HEALTH_SERVING,
    HEALTH_NOT_SERVING,
    HEALTH_SERVICE_UNKNOWN,
    decode_health_request,
    encode_health_response,
)

# LPM framing (flare.grpc.framing).
from flare.grpc import (
    GRPC_COMPRESSION_NONE,
    GRPC_COMPRESSION_COMPRESSED,
    GrpcCompressionFlag,
    GrpcMessage,
    GrpcDecodeResult,
    decode_grpc_message,
    encode_grpc_message,
)

# Metadata (flare.grpc.metadata).
from flare.grpc import (
    GrpcMetadata,
    GrpcMetadataEntry,
)

# Unary server adapter (flare.grpc.server).
from flare.grpc import (
    GrpcCallContext,
    GrpcCallOutcome,
    GrpcRequestHeaders,
    GrpcService,
    GrpcUnary,
    GrpcUnaryReply,
    emit_trailing_headers_status,
    encode_unary_response,
    parse_request_headers,
    run_unary_call,
    stitch_request_data,
)

# Server-streaming / client-streaming / bidi service adapters.
from flare.grpc import (
    GrpcServerStreaming,
    GrpcServerStreamReply,
    GrpcStreamingService,
    run_server_streaming_call,
    GrpcBidiService,
    GrpcBidiStreaming,
    GrpcClientStreaming,
    GrpcClientStreamingService,
    decode_request_messages,
)

# Status codes + carrier (flare.grpc.status).
from flare.grpc import (
    GRPC_STATUS_OK,
    GRPC_STATUS_CANCELLED,
    GRPC_STATUS_UNKNOWN,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_DEADLINE_EXCEEDED,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_ABORTED,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_UNIMPLEMENTED,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_DATA_LOSS,
    GRPC_STATUS_UNAUTHENTICATED,
    GrpcStatus,
)
