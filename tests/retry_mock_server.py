"""Flaky HTTP endpoint for the outbound-client tests.

Prints the listening port on stdout (first line) and then serves:

* ``/flaky``     — 503 for the first two requests, 200 ``ok`` after that
* ``/always503`` — 503 forever
* ``/count``     — how many ``/flaky`` / ``/always503`` requests were served
* ``/reset``     — zero the counter

Every response also carries two counters, because "was the connection
reused?" has to be answered by the *server* — a client-side guess cannot
tell a reused socket from a fresh one that was opened a moment earlier:

* ``X-Req-On-Conn`` — how many requests **this** connection has served so
  far.  ``2`` means the caller's second request rode the first one's
  socket; ``1`` means a fresh connection.
* ``X-Conns`` — how many connections the server has accepted in total.
  Kept only as a sanity figure: a keep-alive pool also opens idle sockets
  of its own, so this number moving does **not** mean nothing was reused.

Kept in Python (``http.server``) because the point of the test is the
*caller's* retry behaviour, not the server's: what matters is that the
server can be made to fail a known number of times.
"""

import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog

COUNTED = {"n": 0}
CONNS = {"n": 0}
PER_CONN = {}


class CountingServer(ThreadingHTTPServer):
    """HTTP/1.1 keep-alive server that counts connections and per-conn use."""

    def get_request(self):
        sock, addr = super().get_request()
        CONNS["n"] += 1
        PER_CONN[sock] = 0
        return sock, addr


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, status, body="", extra=None):
        payload = body.encode()
        n = PER_CONN.get(self.connection, 0) + 1
        PER_CONN[self.connection] = n
        self.send_response(status)
        self.send_header("X-Req-On-Conn", str(n))
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("X-Conns", str(CONNS["n"]))
        if extra:
            for name, value in extra.items():
                self.send_header(name, value)
        self.end_headers()
        self.wfile.write(payload)

    def _counted(self):
        COUNTED["n"] += 1

    def do_HEAD(self):
        # HEAD 与 GET 同头不同体——407 轮无体状态钉子:客户端
        # 必须只读头块,残留体字节会污染复用连接的下一条响应。
        n = PER_CONN.get(self.connection, 0) + 1
        PER_CONN[self.connection] = n
        self.send_response(200)
        self.send_header("X-Req-On-Conn", str(n))
        self.send_header("X-Conns", str(CONNS["n"]))
        self.send_header("Content-Length", "1")
        self.end_headers()

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/count":
            self._send(200, str(COUNTED["n"]))
            return
        if path == "/reset":
            COUNTED["n"] = 0
            self._send(200, "reset")
            return
        if path == "/conns":
            self._send(200, str(CONNS["n"]))
            return
        self._counted()
        if path == "/flaky":
            if COUNTED["n"] <= 2:
                self._send(503, "unavailable")
            else:
                self._send(200, "ok")
            return
        if path == "/always503":
            self._send(503, "unavailable")
            return
        if path == "/chunked":
            # chunked 编码响应(无 Content-Length)——KeepAliveConn 的
            # chunked 解析路径(terminal 0 块探测 + 尺寸重组)。
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("X-Conns", str(CONNS["n"]))
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for part in (b"chunk-a ", b"chunk-b"):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
            self.wfile.write(b"0\r\n\r\n")
            return
        if path == "/eofclose":
            # 无 Content-Length + Connection: close —— KeepAliveConn 的
            # EOF 定界路径,响应后连接作废(下一次请求重拨)。
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("X-Conns", str(CONNS["n"]))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"eof-body")
            self.close_connection = True
            return
        if path == "/echo":
            # 回显探针头与请求体——KeepAliveConn 的 per_request 头
            # 替换/删除语义与 POST body wire 的钉子。
            probe = self.headers.get("X-Probe", "")
            n = int(self.headers.get("Content-Length", 0) or 0)
            body = self.rfile.read(n).decode() if n else ""
            self._send(200, probe + "|" + body)
            return
        # 重定向端点在读取请求体之前必须把 body 排干(若有),否则
        # 残留字节会在下一条复用连接的请求行前出现,BaseHTTP
        # RequestHandler 解析失败回 HTML 错误页。
        n_body = int(self.headers.get("Content-Length", 0) or 0)
        if n_body:
            self.rfile.read(n_body)
        if path == "/gzip":
            # gzip 压缩响应——405 轮客户端透明解压的钉子;只在客户端
            # 声明 Accept-Encoding: gzip 时才压缩。
            n_body = int(self.headers.get("Content-Length", 0) or 0)
            if n_body:
                self.rfile.read(n_body)
            import gzip as _gzip
            payload = _gzip.compress(b"gzipped-body-content")
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("X-Conns", str(CONNS["n"]))
            self.send_header("Content-Encoding", "gzip")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if path == "/upgrade":
            # 101 Switching Protocols——终结 HTTP 交换,连接不复用;
            # 客户端若把 101 当中间响应跳过,升级套接字就丢了。
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.wfile.write(
                b"HTTP/1.1 101 Switching Protocols\r\n"
                + b"Upgrade: websocket\r\n"
                + b"X-Req-On-Conn: " + str(n).encode() + b"\r\n"
                + b"Connection: Upgrade\r\n\r\n"
            )
            self.close_connection = True
            return
        if path == "/interim-100":
            # 409 轮:先发 100 Continue 再发最终 200——客户端必须丢弃
            # 中间响应,否则真响应滞留连接,后续请求全部错位。
            n_body = int(self.headers.get("Content-Length", 0) or 0)
            if n_body:
                self.rfile.read(n_body)
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.wfile.write(
                b"HTTP/1.1 100 Continue\r\nX-Hint: interim\r\n\r\n"
            )
            payload = b"final-body"
            self.wfile.write(
                b"HTTP/1.1 200 OK\r\n"
                + b"X-Req-On-Conn: " + str(n).encode() + b"\r\n"
                + b"Content-Type: text/plain\r\n"
                + b"Content-Length: " + str(len(payload)).encode() + b"\r\n"
                + b"\r\n" + payload
            )
            return
        if path == "/interim-103":
            # 103 Early Hints 同理(多枚中间响应)。
            n_body = int(self.headers.get("Content-Length", 0) or 0)
            if n_body:
                self.rfile.read(n_body)
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.wfile.write(
                b"HTTP/1.1 103 Early Hints\r\nLink: </style.css>\r\n\r\n"
            )
            self.wfile.write(
                b"HTTP/1.1 103 Early Hints\r\nLink: </app.js>\r\n\r\n"
            )
            payload = b"after-hints"
            self.wfile.write(
                b"HTTP/1.1 200 OK\r\n"
                + b"X-Req-On-Conn: " + str(n).encode() + b"\r\n"
                + b"Content-Length: " + str(len(payload)).encode() + b"\r\n"
                + b"\r\n" + payload
            )
            return
        if path == "/multi-cookie":
            # 408 轮:多个同名响应头必须全部保留(登录场景多 Set-Cookie,
            # set 只留最后一个 → 丢 cookie)。
            payload = b"ok"
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("Set-Cookie", "session=abc123; Path=/; HttpOnly")
            self.send_header("Set-Cookie", "theme=dark; Path=/")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if path == "/not-modified":
            # 304——Content-Length 描述的是选定表现,不是本消息体;
            # 客户端必须读完头就停,否则会吃掉连接上的下一条响应。
            n304 = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n304
            self.send_response(304)
            self.send_header("X-Req-On-Conn", str(n304))
            self.send_header("ETag", "\"v1\"")
            self.send_header("Content-Length", "1234")
            self.end_headers()
            return
        if path == "/no-content":
            # 204——同理无 body;不带任何 framing 头,客户端读头即停。
            n204 = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n204
            self.send_response(204)
            self.send_header("X-Req-On-Conn", str(n204))
            self.end_headers()
            return
        if path == "/deflate":
            # deflate(zlib 格式)压缩响应——406 轮三编码解压的钉子。
            n_body = int(self.headers.get("Content-Length", 0) or 0)
            if n_body:
                self.rfile.read(n_body)
            import zlib as _zlib
            payload = _zlib.compress(b"deflated-body-content")
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("Content-Encoding", "deflate")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if path == "/br":
            # brotli 压缩响应——依赖 libbrotli,环境缺失时 501 让
            # 测试跳过(CI 的 pixi env 默认带 brotli)。
            n_body = int(self.headers.get("Content-Length", 0) or 0)
            if n_body:
                self.rfile.read(n_body)
            try:
                import brotli as _brotli
            except ImportError:
                self._send(501, "brotli unavailable")
                return
            payload = _brotli.compress(b"brotli-body-content")
            n = PER_CONN.get(self.connection, 0) + 1
            PER_CONN[self.connection] = n
            self.send_response(200)
            self.send_header("X-Req-On-Conn", str(n))
            self.send_header("Content-Encoding", "br")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if path == "/redir-count":
            self.send_response(302)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", "/count")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redir-303":
            self.send_response(303)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", "/echo")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redir-307":
            self.send_response(307)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", "/echo")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redir-self":
            # 自指重定向——跟随到 cfg.max_redirects 上限后原样返回。
            self.send_response(302)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", "/redir-self")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redir-rel":
            # 无斜杠相对 Location——按 base + "/" + loc 解析。
            self.send_response(302)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", "count")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/redir-abs":
            # 绝对 Location(同 origin)——换 URL 继续,同连接复用。
            self.send_response(302)
            self.send_header("X-Req-On-Conn", str(PER_CONN.get(self.connection, 0) + 1))
            self.send_header("Location", self.headers.get("Host", "") and "http://" + self.headers.get("Host", "") + "/count" or "/count")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self._send(404, "no such route")

    do_POST = do_GET


def main():
    start_parent_watchdog()
    srv = CountingServer(("127.0.0.1", 0), Handler)
    print(srv.server_address[1], flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    sys.exit(main())
