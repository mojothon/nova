"""Nova gRPC client suite — exercises the ``nova.grpc`` window end to end.

Runs against ``tests/grpc_echo_server.mojo`` (started by
``tests/run_tests.sh`` §79 on ``127.0.0.1:$NOVA_TEST_GRPC_PORT``,
default 50053).  Real h2c traffic over loopback — the first regression
net ever built on top of Flare's gRPC stack, which had no tests of its
own before the ecosystem-boundary pull-back.

Covers: unary round-trip (message + int64), trailer metadata, initial →
trailing metadata passthrough, the standard health service (SERVING /
SERVICE_UNKNOWN), and the UNIMPLEMENTED policy for unknown methods.
"""

from nova.grpc import (
    GRPC_STATUS_UNIMPLEMENTED,
    HEALTH_SERVING,
    HEALTH_SERVICE_UNKNOWN,
    HEALTH_UNKNOWN,
    GrpcClient,
    GrpcMetadata,
    ProtoReader,
    ProtoWriter,
    WIRE_LEN,
    WIRE_VARINT,
)
from nova.testing.check import check

from std.collections import List, Span
from std.python import Python

comptime ECHO_PATH: String = "/nova.demo.Echo/Echo"
comptime HEALTH_CHECK_PATH: String = "/grpc.health.v1.Health/Check"


# ── Echo proto codec (mirror of grpc_echo_server.mojo) ──────────────────


def encode_echo(message: String, n: Int64) raises -> List[UInt8]:
    var w = ProtoWriter()
    w.write_string(1, message)
    w.write_int64(2, n)
    return w.take()


def decode_echo(buf: Span[UInt8, _]) raises -> Tuple[String, Int64]:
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


def decode_health_status(buf: Span[UInt8, _]) raises -> Int:
    """Decode a ``HealthCheckResponse`` — the ServingStatus enum value
    (field 1).  Missing field decodes to UNKNOWN (proto3 default)."""
    var r = ProtoReader(buf)
    while r.has_more():
        var t = r.read_tag()
        if t[0] == 1 and t[1] == WIRE_VARINT:
            return r.read_enum()
        r.skip(t[1])
    return HEALTH_UNKNOWN


# ── main ────────────────────────────────────────────────────────────────


def main() raises:
    print("=== Nova gRPC client tests (nova.grpc) ===")

    var py_os = Python.import_module("os")
    var py_time = Python.import_module("time")
    var port = String(py_os.environ.get("NOVA_TEST_GRPC_PORT", "50053"))
    var base = "http://127.0.0.1:" + port

    # Readiness: §79 starts the server right before this test; the JIT
    # compile of the server can outlast this suite's first connect.
    var ready = False
    for _ in range(80):
        try:
            var ch0 = GrpcClient(base)
            var probe = ch0.call(
                ECHO_PATH, Span[UInt8, _](encode_echo("probe", Int64(0)))
            )
            ready = True
            break
        except:
            py_time.sleep(0.25)
    check(ready, "gRPC server reachable at " + base)
    print("PASS: server reachable")
    var passed = 1

    # 1) Unary round-trip: message prefixed server-side, seed incremented.
    var ch = GrpcClient(base)
    var r1 = ch.call(
        ECHO_PATH, Span[UInt8, _](encode_echo("hello", Int64(7)))
    )
    check(r1.is_ok(), "echo reply carries grpc-status OK")
    var d = decode_echo(Span[UInt8, _](r1.message))
    check(d[0] == String("echo:hello"), "echo body round-trips the message")
    check(d[1] == Int64(8), "echo body carries n + 1")
    print("PASS: unary round-trip (message + int64)")
    passed += 1

    # 2) Trailer metadata is readable on the client (grpc-status lives in
    #    trailers; flare H2 merges them into the response header set).
    var trailer = r1.headers.get("x-echo-trailer")
    check(trailer == String("seen"), "trailer metadata round-trips")
    print("PASS: trailer metadata")
    passed += 1

    # 3) Initial → trailing metadata passthrough (x-request-id echo).
    var m = GrpcMetadata()
    m.append_text("x-request-id", "req-42")
    var r3 = ch.call(
        ECHO_PATH,
        Span[UInt8, _](encode_echo("meta", Int64(0))),
        metadata=m,
    )
    check(r3.is_ok(), "echo with initial metadata succeeds")
    var rid = r3.headers.get("x-echo-rid")
    check(rid == String("req-42"), "initial metadata echoed as trailer")
    print("PASS: initial -> trailing metadata passthrough")
    passed += 1

    # 4) Standard health service: empty name = overall server status.
    var r4 = ch.call(
        HEALTH_CHECK_PATH, Span[UInt8, _](List[UInt8]())
    )
    check(r4.is_ok(), "health Check("") is OK")
    var hs = decode_health_status(Span[UInt8, _](r4.message))
    check(hs == HEALTH_SERVING, "overall status is SERVING")
    print("PASS: health Check(overall) = SERVING")
    passed += 1

    # 5) Health service: unregistered name -> SERVICE_UNKNOWN.
    var w5 = ProtoWriter()
    w5.write_string(1, "does.not.exist")
    var r5 = ch.call(
        HEALTH_CHECK_PATH, Span[UInt8, _](w5.take())
    )
    check(r5.is_ok(), "health Check(unknown) is OK at transport level")
    var hs2 = decode_health_status(Span[UInt8, _](r5.message))
    check(hs2 == HEALTH_SERVICE_UNKNOWN, "unknown service is SERVICE_UNKNOWN")
    print("PASS: health Check(unknown) = SERVICE_UNKNOWN")
    passed += 1

    # 6) Unknown method -> UNIMPLEMENTED (composite handler's own policy).
    var r6 = ch.call(
        "/nova.demo.Echo/NoSuch", Span[UInt8, _](List[UInt8]())
    )
    check(not r6.is_ok(), "unknown method is not OK")
    check(
        r6.status.code == GRPC_STATUS_UNIMPLEMENTED,
        "unknown method carries grpc-status UNIMPLEMENTED",
    )
    print("PASS: unknown method -> UNIMPLEMENTED")
    passed += 1

    print(String(passed) + "/7 checks passed")
