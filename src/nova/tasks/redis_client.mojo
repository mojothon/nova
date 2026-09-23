"""Pure-Mojo RESP (REdis Serialization Protocol) client over libc sockets.

A minimal, dependency-free Redis client used by ``nova.tasks.broker`` for the
distributed task queue: connect over TCP, encode commands as RESP arrays and
decode replies (simple strings, integers, bulk strings, arrays, nil).

Everything below is plain Mojo FFI — the socket calls go straight to libc
(``socket``/``connect``/``send``/``recv``/``close``/``inet_pton``/``htons``),
so the request/response loop never enters the Python interpreter.

Quick start::

    from nova.tasks.redis_client import RedisClient

    var r = RedisClient.connect("127.0.0.1", 6379)
    r.set("k", "v")
    var v = r.get("k")      # Optional[String]
    r.lpush("q", "msg-1")
    var m = r.brpop("q", 0) # Optional[String] — waits forever
"""

from std.ffi import (
    CStringSlice,
    c_int,
    c_size_t,
    c_ssize_t,
    c_uint,
    c_ushort,
    external_call,
)
from std.memory import Pointer, stack_allocation
from std.collections import List


# ── libc / socket constants (Linux) ───────────────────────────────────────

comptime _AF_INET: c_int = 2
comptime _SOCK_STREAM: c_int = 1
comptime _IPPROTO_TCP: c_int = 6
comptime _MSG_NOSIGNAL: c_int = 0x4000  # suppress SIGPIPE on send()

comptime _K_PLUS: Byte = Byte(43)   # b'+'  simple string
comptime _K_MINUS: Byte = Byte(45)  # b'-'  error
comptime _K_COLON: Byte = Byte(58)  # b':'  integer
comptime _K_DOLLAR: Byte = Byte(36)  # b'$'  bulk string
comptime _K_STAR: Byte = Byte(42)   # b'*'  array
comptime _K_CR: Byte = Byte(13)     # b'\r'
comptime _K_LF: Byte = Byte(10)     # b'\n'


# ── libc FFI ──────────────────────────────────────────────────────────────

def _socket(domain: c_int, kind: c_int, protocol: c_int) -> c_int:
    return external_call["socket", c_int](domain, kind, protocol)


def _connect(fd: c_int, addr: Pointer[UInt8, _], addrlen: c_uint) -> c_int:
    return external_call["connect", c_int](fd, addr, addrlen)


def _send(fd: c_int, buf: Pointer[Byte, _], n: c_size_t, flags: c_int) -> c_ssize_t:
    return external_call["send", c_ssize_t](fd, buf, n, flags)


def _recv(fd: c_int, buf: Pointer[Byte, _], n: c_size_t, flags: c_int) -> c_ssize_t:
    return external_call["recv", c_ssize_t](fd, buf, n, flags)


def _close(fd: c_int) -> c_int:
    return external_call["close", c_int](fd)


def _inet_pton(family: c_int, src: CStringSlice, dst: Pointer[UInt8, _]) -> c_int:
    return external_call["inet_pton", c_int](family, src, dst)


def _htons(v: c_ushort) -> c_ushort:
    return external_call["htons", c_ushort](v)


def _bytes_to_string(buf: List[Byte]) -> String:
    """Build a String by copying raw bytes into an uninitialized buffer."""
    var n = len(buf)
    var s = String(unsafe_uninit_length=n)
    var p = s.unsafe_ptr_mut()
    for i in range(n):
        p.unsafe_store(i, buf[i])
    return s


def _make_sockaddr(var ip: String, port: Int) raises -> List[UInt8]:
    """Build a 16-byte ``sockaddr_in`` (AF_INET) buffer."""
    var buf = List[UInt8]()
    buf.resize(16, UInt8(0))
    buf[0] = UInt8(2)  # sin_family = AF_INET (little-endian uint16)
    buf[1] = UInt8(0)
    var hp = _htons(c_ushort(port))
    buf[2] = UInt8(Int(hp) & 0xFF)
    buf[3] = UInt8((Int(hp) >> 8) & 0xFF)
    var dst = buf.unsafe_ptr().unsafe_offset(4)
    var rc = _inet_pton(_AF_INET, ip.as_c_string_slice(), dst)
    if Int(rc) != 1:
        raise Error("redis: invalid IP address: " + ip)
    return buf^


# ── RESP reply value ──────────────────────────────────────────────────────

struct RespValue(Movable):
    """A decoded RESP reply.

    ``kind`` is 0 (text: simple/bulk string), 1 (integer) or 2 (array of
    text elements).  ``is_null`` marks RESP nil (``$-1`` / ``*-1``).
    """

    var is_null: Bool
    var kind: Int
    var text: String
    var integer: Int
    var items: List[String]

    def __init__(out self, kind: Int, var text: String):
        self.is_null = False
        self.kind = kind
        self.text = text^
        self.integer = 0
        self.items = List[String]()

    def __init__(out self, integer: Int):
        self.is_null = False
        self.kind = 1
        self.text = String()
        self.integer = integer
        self.items = List[String]()

    def __init__(out self, var items: List[String]):
        self.is_null = False
        self.kind = 2
        self.text = String()
        self.integer = 0
        self.items = items^

    def __init__(out self, *, null: Bool):
        self.is_null = True
        self.kind = 0
        self.text = String()
        self.integer = 0
        self.items = List[String]()


# ── RESP client ───────────────────────────────────────────────────────────

struct RedisClient(Movable):
    """A blocking, connection-oriented Redis client speaking RESP.

    The client owns its socket but does *not* close it automatically: Mojo's
    move semantics make automatic close-on-destroy unsafe (the source of a
    move can outlive the destination, causing a double close).  Call
    :meth:`close` explicitly to release the connection.
    """

    var _fd: c_int

    def __init__(out self):
        self._fd = c_int(-1)

    def __init__(out self, *, deinit move: Self):
        self._fd = move._fd

    @staticmethod
    def from_fd(fd: c_int) -> Self:
        """Wrap an already-open socket descriptor.

        Used to share one Redis connection across many middleware
        invocations (the fd is parked on ``sys`` and reused).  The
        wrapped fd is released with an explicit :meth:`close`.
        """
        var c = Self()
        c._fd = fd
        return c^

    def fd(self) -> c_int:
        """The underlying socket descriptor (``-1`` once closed)."""
        return self._fd

    @staticmethod
    def connect(host: String = "127.0.0.1", port: Int = 6379) raises -> Self:
        """Open a TCP connection to a Redis server."""
        var fd = _socket(_AF_INET, _SOCK_STREAM, _IPPROTO_TCP)
        if Int(fd) < 0:
            raise Error("redis: socket() failed")
        var addr = _make_sockaddr(host, port)
        var rc = _connect(fd, addr.unsafe_ptr(), c_uint(16))
        if Int(rc) != 0:
            _ = _close(fd)
            raise Error("redis: connect(" + host + ":" + String(port) + ") failed")
        var c = Self()
        c._fd = fd
        return c^

    def close(mut self):
        """Release the socket.

        Covenant: idempotent (the fd sentinel ``-1`` marks an
        already-closed client) and never raises.
        """
        if Int(self._fd) >= 0:
            _ = _close(self._fd)
            self._fd = c_int(-1)

    # ── low-level I/O ────────────────────────────────────────────────────

    def _recv_byte(self) raises -> Byte:
        var buf = stack_allocation[1, Byte]()
        var n = _recv(self._fd, buf, c_size_t(1), 0)
        if Int(n) != 1:
            raise Error("redis: connection closed while reading")
        return buf.unsafe_load()

    def _read_exact(self, n: Int) raises -> String:
        if n == 0:
            return String()
        var buf = List[Byte]()
        buf.resize(n, Byte(0))
        var got = 0
        while got < n:
            var r = _recv(
                self._fd, buf.unsafe_ptr().unsafe_offset(got), c_size_t(n - got), 0
            )
            if Int(r) <= 0:
                raise Error(
                    "redis: connection lost while reading ("
                    + String(got) + "/" + String(n) + " bytes)"
                )
            got += Int(r)
        return _bytes_to_string(buf)

    def _read_line(self) raises -> String:
        """Read bytes up to (not including) CRLF."""
        var buf = List[Byte]()
        while True:
            var b = self._recv_byte()
            if b == _K_CR:
                var b2 = self._recv_byte()
                if b2 != _K_LF:
                    raise Error("redis: malformed CRLF terminator")
                break
            buf.append(b)
        return _bytes_to_string(buf)

    def _send_all(self, data: String) raises:
        var total = data.byte_length()
        if total == 0:
            return
        var ptr = data.unsafe_ptr()
        var sent = 0
        while sent < total:
            var n = _send(
                self._fd, ptr.unsafe_offset(sent), c_size_t(total - sent), _MSG_NOSIGNAL
            )
            if Int(n) <= 0:
                raise Error("redis: send failed (connection closed?)")
            sent += Int(n)

    def _parse_int(self, s: String) raises -> Int:
        var neg = False
        var start = 0
        if s.byte_length() > 0 and s.unsafe_ptr().unsafe_load() == _K_MINUS:
            neg = True
            start = 1
        var v = 0
        var p = s.unsafe_ptr()
        for i in range(start, s.byte_length()):
            var ch = p.unsafe_load(i)
            if ch < Byte(48) or ch > Byte(57):
                raise Error("redis: invalid integer in reply: '" + s + "'")
            v = v * 10 + Int(ch) - 48
        return -v if neg else v

    def _read_reply(self) raises -> RespValue:
        var line = self._read_line()
        if line.byte_length() == 0:
            raise Error("redis: empty reply (connection closed)")
        var tag = line.unsafe_ptr().unsafe_load()
        if tag == _K_PLUS:
            return RespValue(0, String(line[byte=1:]))
        if tag == _K_MINUS:
            raise Error("redis server error: " + String(line[byte=1:]))
        if tag == _K_COLON:
            return RespValue(self._parse_int(String(line[byte=1:])))
        if tag == _K_DOLLAR:
            return self._read_bulk(String(line[byte=1:]))
        if tag == _K_STAR:
            return self._read_array(String(line[byte=1:]))
        raise Error("redis: unknown reply tag '" + String(line) + "'")

    def _read_bulk(self, nstr: String) raises -> RespValue:
        var n = self._parse_int(nstr)
        if n < 0:  # $-1 → nil
            return RespValue(null=True)
        var body = self._read_exact(n)
        var crlf = self._read_exact(2)
        if crlf != "\r\n":
            raise Error("redis: bulk string missing CRLF terminator")
        return RespValue(0, body)

    def _read_array(self, nstr: String) raises -> RespValue:
        var n = self._parse_int(nstr)
        if n < 0:  # *-1 → nil array
            return RespValue(null=True)
        var items = List[String]()
        for _ in range(n):
            var elem = self._read_reply()
            if elem.is_null:
                items.append(String())
            elif elem.kind == 0:
                items.append(elem.text)
            else:
                raise Error("redis: unsupported nested array element")
        return RespValue(items^)

    def _encode(self, args: List[String]) raises -> String:
        var out = String("*") + String(len(args)) + "\r\n"
        for i in range(len(args)):
            var a = args[i]
            out += "$" + String(a.byte_length()) + "\r\n"
            out += a
            out += "\r\n"
        return out

    def _cmd(self, args: List[String]) raises -> RespValue:
        var req = self._encode(args)
        self._send_all(req)
        return self._read_reply()

    # ── commands ─────────────────────────────────────────────────────────

    def ping(self) raises -> Bool:
        """Round-trip health check; True on ``+PONG``."""
        var args = List[String]()
        args.append("PING")
        var r = self._cmd(args)
        return r.kind == 0 and r.text == "PONG"

    def set(
        self, key: String, value: String, ttl_sec: Int = -1
    ) raises -> Bool:
        """Set a key; True on ``+OK``.

        With ``ttl_sec >= 0`` the key expires after that many seconds
        (``SET key value EX n``).
        """
        var args = List[String]()
        args.append("SET")
        args.append(key)
        args.append(value)
        if ttl_sec >= 0:
            args.append("EX")
            args.append(String(ttl_sec))
        var r = self._cmd(args)
        return r.kind == 0 and r.text == "OK"

    def get(self, key: String) raises -> Optional[String]:
        """Read a key; None when missing."""
        var args = List[String]()
        args.append("GET")
        args.append(key)
        var r = self._cmd(args)
        if r.is_null:
            return None
        if r.kind == 0:
            return r.text
        return None

    def hset(self, key: String, field: String, value: String) raises -> Int:
        """Set one hash field; returns the number of *newly added* fields.

        Used by the reliable queue (V2-17) to store ``id -> envelope`` and
        ``id -> lease deadline`` maps.  ``HSET`` is preferred over ``HSETNX``
        here so re-recording a lease overwrites the previous deadline.
        """
        var args = List[String]()
        args.append("HSET")
        args.append(key)
        args.append(field)
        args.append(value)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: HSET returned a non-integer reply")
        return r.integer

    def hget(self, key: String, field: String) raises -> Optional[String]:
        """Read one hash field; None when the field or key is missing."""
        var args = List[String]()
        args.append("HGET")
        args.append(key)
        args.append(field)
        var r = self._cmd(args)
        if r.is_null:
            return None
        if r.kind == 0:
            return r.text
        return None

    def hdel(self, key: String, field: String) raises -> Int:
        """Delete one hash field; returns the number of fields removed."""
        var args = List[String]()
        args.append("HDEL")
        args.append(key)
        args.append(field)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: HDEL returned a non-integer reply")
        return r.integer

    def lpush(self, key: String, value: String) raises -> Int:
        """Left-push a value; returns the new list length."""
        var args = List[String]()
        args.append("LPUSH")
        args.append(key)
        args.append(value)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: LPUSH returned a non-integer reply")
        return r.integer

    def brpop(self, key: String, timeout_sec: Int = 0) raises -> Optional[String]:
        """Blocking right-pop from a list.

        Returns the value (the popped list element), or None when the
        timeout elapses with no item available.  ``timeout_sec=0`` waits
        forever.
        """
        var args = List[String]()
        args.append("BRPOP")
        args.append(key)
        args.append(String(timeout_sec))
        var r = self._cmd(args)
        if r.is_null:
            return None
        if r.kind == 2 and len(r.items) >= 2:
            return r.items[1]
        raise Error("redis: unexpected BRPOP reply")

    def brpoplpush(
        self, source: String, destination: String, timeout_sec: Int = 0
    ) raises -> Optional[String]:
        """Atomically pop from ``source`` and push onto ``destination``.

        Unlike :meth:`brpop`, the value survives the pop — it reappears on
        ``destination`` even if the caller dies immediately afterwards.
        That is what makes the reliable queue possible: losing “the pop
        happened” without losing the message is exactly the window that
        plain ``BRPOP`` cannot close.  Returns None on timeout.

        ``BLMOVE`` supersedes this in Redis 6.2+; ``BRPOPLPUSH`` is used
        because it exists everywhere the older ones do.
        """
        var args = List[String]()
        args.append("BRPOPLPUSH")
        args.append(source)
        args.append(destination)
        args.append(String(timeout_sec))
        var r = self._cmd(args)
        if r.is_null:
            return None
        if r.kind == 0:
            return r.text
        raise Error("redis: unexpected BRPOPLPUSH reply")

    def lrem(self, key: String, count: Int, value: String) raises -> Int:
        """Remove matching elements; returns the number removed."""
        var args = List[String]()
        args.append("LREM")
        args.append(key)
        args.append(String(count))
        args.append(value)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: LREM returned a non-integer reply")
        return r.integer

    def delete(self, key: String) raises -> Bool:
        """Delete a key; True when a key was actually removed."""
        var args = List[String]()
        args.append("DEL")
        args.append(key)
        var r = self._cmd(args)
        return r.kind == 1 and r.integer > 0

    def exists(self, key: String) raises -> Int:
        """Number of existing keys among the given key (0 or 1)."""
        var args = List[String]()
        args.append("EXISTS")
        args.append(key)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: EXISTS returned a non-integer reply")
        return r.integer

    def llen(self, key: String) raises -> Int:
        """List length; 0 when the key does not exist."""
        var args = List[String]()
        args.append("LLEN")
        args.append(key)
        var r = self._cmd(args)
        if r.kind != 1:
            raise Error("redis: LLEN returned a non-integer reply")
        return r.integer

    def lrange(self, key: String, start: Int, stop: Int) raises -> List[String]:
        """Return the list slice ``[start, stop]`` (inclusive, 0-based)."""
        var args = List[String]()
        args.append("LRANGE")
        args.append(key)
        args.append(String(start))
        args.append(String(stop))
        var r = self._cmd(args)
        if r.kind != 2:
            raise Error("redis: LRANGE returned a non-array reply")
        return r.items.copy()

    def keys(self, pattern: String) raises -> List[String]:
        """Return all keys matching a glob ``pattern`` (e.g. ``nova:cache:*``).

        Used by the response-cache backend for prefix invalidation and
        size accounting; avoid on huge key spaces in production.
        """
        var args = List[String]()
        args.append("KEYS")
        args.append(pattern)
        var r = self._cmd(args)
        if r.kind != 2:
            raise Error("redis: KEYS returned a non-array reply")
        return r.items.copy()

    def flushall(self) raises -> Bool:
        """Flush every database on the server (testing helper)."""
        var args = List[String]()
        args.append("FLUSHALL")
        var r = self._cmd(args)
        return r.kind == 0 and r.text == "OK"
