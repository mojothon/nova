"""Zero-Deprecation-Warning gate probe.

Mojo 惰性实例化意味着:未被任何测试/应用代码引用的方法体不会被类型检查,
弃用警告只有在方法体被实例化时才触发。2026-08-20 实测发现
``tests/`` 与 ``src/nova`` 对 ``flare.udp``、``flare.quic``、``json.gpu``、
``json.iterator`` 等底层模块零引用——``flare/udp/batch.mojo`` 的 3 处
``Pointer.__add__`` 弃用残留因此未被 ``scripts/zero_warning_gate.sh``
拦截(precompile 只做类型检查,不实例化方法体)。

本文件由 ``scripts/zero_warning_gate.sh`` 编译(gate 探针,只编译不运行),
强制实例化上述盲区模块的方法体。新增底层模块或发现新的零引用模块时,
在这里补一个 ``_touch_*`` 锚点。
"""

from std.collections import List
from std.ffi import c_int

# flare.udp.batch —— Linux 批处理 UDP(recvmmsg/sendmmsg/GSO)
from flare.udp.batch import (
    BatchReceiver,
    UdpBatchUnsupported,
    send_batch,
    send_segmented,
    udp_batch_supported,
)
# flare.udp.socket
from flare.udp.socket import UdpSocket, DatagramTooLarge
# flare.net —— 地址与底层 socket
from flare.net import IpAddr, SocketAddr
from flare.net.socket import RawSocket
# json.streaming —— NDJSON / JSON 数组流式解析
from json.streaming import StreamingParser, ArrayStreamingParser
# json.gpu —— GPU 括号匹配与 kernel 顶层函数
from json.gpu.bracket_match import is_open, is_close, brackets_match
from json.gpu.kernels import popcount_fast


def _touch_udp_batch() raises:
    """实例化 ``BatchReceiver`` 全方法体 + ``send_batch`` / ``send_segmented``。"""
    var rx = BatchReceiver(capacity=8, max_payload=1500)
    _ = udp_batch_supported()
    _ = rx.recv(0)
    _ = rx.count()
    _ = rx.message(0)
    _ = rx.sender(0)
    var payloads = List[List[UInt8]]()
    payloads.append(List[UInt8]())
    var addrs = List[SocketAddr]()
    addrs.append(SocketAddr(IpAddr("127.0.0.1", False), UInt16(8080)))
    _ = send_batch(0, payloads, addrs)
    _ = send_segmented(0, addrs[0], rx.message(0), 1200)


def _touch_udp_socket() raises:
    """实例化 ``UdpSocket`` 关键方法体。"""
    var s = UdpSocket.bind(SocketAddr(IpAddr("127.0.0.1", False), UInt16(8080)))
    _ = s.local_addr()
    _ = s.fd()
    s.set_recv_buffer(4096)
    s.set_send_buffer(4096)


def _touch_net_socket() raises:
    """实例化 ``RawSocket`` 关键方法体(AF_INET/SOCK_DGRAM,仅编译探针)。"""
    var rs = RawSocket(c_int(2), c_int(2))
    rs.set_reuse_addr(True)
    rs.set_reuse_port(True)
    rs.set_nonblocking(True)
    _ = rs.local_addr()
    _ = rs.peer_addr()


def _touch_json_streaming() raises:
    """实例化 NDJSON / JSON 数组流式解析器方法体。"""
    var sp = StreamingParser("/nonexistent/ndjson.json")
    sp.close()
    var ap = ArrayStreamingParser("/nonexistent/array.json")
    ap.close()


def _touch_json_gpu():
    """实例化 json.gpu 顶层函数(纯函数,无副作用)。"""
    _ = is_open(91)
    _ = is_close(93)
    _ = brackets_match(91, 93)
    _ = popcount_fast(7)


def main() raises:
    _touch_udp_batch()
    _touch_udp_socket()
    _touch_net_socket()
    _touch_json_streaming()
    _touch_json_gpu()
