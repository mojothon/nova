"""Nova gRPC echo server — end-to-end fixture for the ``nova.grpc`` window.

Brings up a standalone h2c gRPC server (Flare ``HttpServer`` + a
composite :trait:`GrpcUnary` handler) exercising the two integration
facts that make the ecosystem boundary closure useful:

- multi-method dispatch from ONE handler via ``ctx.path``
  (``/nova.demo.Echo/Echo`` plus the standard
  ``/grpc.health.v1.Health/Check``); unknown paths reply UNIMPLEMENTED;
- the standard ``grpc.health.v1.Health`` service mounted as a plain
  field of the composite handler.

Echo proto (hand-written codec, no ``.proto`` compiler):

    message EchoRequest { string message = 1; int64 n = 2; }
    message EchoReply   { string message = 1; int64 n = 2; }

Echo semantics: reply carries ``echo:<message>`` and ``n + 1``; the
caller's ``x-request-id`` initial metadata (when present) is echoed
back as the ``x-echo-rid`` trailing metadata; ``x-echo-trailer: seen``
is always attached, so clients can assert trailer round-trips.

Run (tests/run_tests.sh §79 starts it in the background):

    NOVA_TEST_GRPC_PORT=50053 pixi run mojo run -I src \
        tests/grpc_echo_server.mojo
"""

from nova.grpc import (
    GRPC_STATUS_UNIMPLEMENTED,
    HEALTH_SERVING,
    GrpcCallContext,
    GrpcMetadata,
    GrpcService,
    GrpcStatus,
    GrpcUnary,
    GrpcUnaryReply,
    HealthService,
    ProtoReader,
    ProtoWriter,
    WIRE_LEN,
    WIRE_VARINT,
)
from nova.http import HttpServer
from flare.net import SocketAddr

from std.collections import List, Optional, Span
from std.python import Python

comptime ECHO_PATH: String = "/nova.demo.Echo/Echo"
comptime HEALTH_CHECK_PATH: String = "/grpc.health.v1.Health/Check"


# ── Echo proto codec (EchoRequest / EchoReply share the wire shape) ─────


def encode_echo(message: String, n: Int64) raises -> List[UInt8]:
    """Serialize ``message`` (field 1) + ``n`` (field 2)."""
    var w = ProtoWriter()
    w.write_string(1, message)
    w.write_int64(2, n)
    return w.take()


def decode_echo(buf: Span[UInt8, _]) raises -> Tuple[String, Int64]:
    """Parse an Echo message; missing fields decode to their proto3
    defaults (``""`` / ``0``)."""
    var r = ProtoReader(buf)
    var message = String("")
    var n = Int64(0)
    while r.has_more():
        var t = r.read_tag()
        if t[0] == 1 and t[1] == WIRE_LEN:
            message = r.read_string()
        elif t[0] == 2 and t[1] == WIRE_VARINT:
            n = r.read_int64()
        else:
            r.skip(t[1])
    return Tuple[String, Int64](message^, n)


# ── Handlers ────────────────────────────────────────────────────────────


struct EchoHandler(Copyable, GrpcUnary, Movable):
    """``nova.demo.Echo/Echo`` unary handler."""

    def __init__(out self):
        pass

    def serve_unary(
        mut self,
        ctx: GrpcCallContext,
        request_bytes: Span[UInt8, _],
    ) raises -> GrpcUnaryReply:
        var d = decode_echo(request_bytes)
        var message = d[0]
        var n = d[1]
        var w = ProtoWriter()
        w.write_string(1, "echo:" + message)
        w.write_int64(2, n + Int64(1))
        var meta = GrpcMetadata()
        meta.append_text("x-echo-trailer", "seen")
        var rid = ctx.initial_metadata.get_text("x-request-id")
        if Bool(rid):
            meta.append_text("x-echo-rid", rid.value())
        return GrpcUnaryReply.ok(w.take(), meta^)


struct DemoServices(Copyable, GrpcUnary, Movable):
    """Composite server: one handler, two services, explicit dispatch.

    This is the composition story ``nova.grpc`` documents: each standard
    or app service is a plain (Copyable) field; ``serve_unary`` routes on
    ``ctx.path`` and forwards.  Mounted via ``GrpcService(DemoServices)``.
    """

    var echo: EchoHandler
    var health: HealthService

    def __init__(out self, echo: EchoHandler, health: HealthService):
        self.echo = echo.copy()
        self.health = health.copy()

    def serve_unary(
        mut self,
        ctx: GrpcCallContext,
        request_bytes: Span[UInt8, _],
    ) raises -> GrpcUnaryReply:
        if ctx.path == ECHO_PATH:
            return self.echo.serve_unary(ctx, request_bytes)
        if ctx.path == HEALTH_CHECK_PATH:
            return self.health.serve_unary(ctx, request_bytes)
        return GrpcUnaryReply.err(
            GrpcStatus.err(
                GRPC_STATUS_UNIMPLEMENTED,
                "no such method " + ctx.path,
            )
        )


# ── main ────────────────────────────────────────────────────────────────


def main() raises:
    var py_os = Python.import_module("os")
    var port = String(py_os.environ.get("NOVA_TEST_GRPC_PORT", "50053"))

    var health = HealthService()
    health.set_status("", HEALTH_SERVING)

    var demo = DemoServices(echo=EchoHandler(), health=health^)
    var service = GrpcService(demo^)

    var addr = SocketAddr.parse("127.0.0.1:" + port)
    var srv = HttpServer.bind(addr)
    print("nova.grpc echo server listening on " + String(port))
    srv.serve(service^)
