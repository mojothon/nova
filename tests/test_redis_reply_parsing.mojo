"""Parser-level test for ``nova.tasks.RedisClient``'s RESP reply reader.

Needs no redis-server: replies are forged byte-for-byte into a
``socketpair`` and read back through ``RedisClient.from_fd``.  That is the
point — a real server will not hand you a truncated bulk string, a bogus
length, or a nested array on demand, and those are exactly the shapes
that decide whether the client fails loudly or misreads the stream.

Why this file exists: the client grew command by command, and the parser
grew with it — "whatever the commands we use happen to return".  That is
how ``SUBSCRIBE`` went unnoticed until Pub/Sub was attempted: RESP2
acknowledges it as ``["subscribe", <channel>, :count]`` with the count as
an *integer*, and the array reader accepted strings only, so pub/sub
could not have worked at all.  Flat-array elements are now flattened;
this file pins that and everything around it.

Assertions:
1. all six RESP2 shapes decode (simple / error / integer / bulk / array / nil)
2. bulk strings are read by declared length, so CR/LF inside is data
3. ``$0`` is an empty string, ``$-1`` is nil — and they differ
4. array elements of every scalar kind flatten to text (the pub/sub case)
5. **nested arrays are rejected, not mis-parsed** — a documented limit
6. malformed input raises instead of desyncing the connection
7. two replies in one stream read back in order (no swallowed bytes)
8. a *declared* length is capped before it is acted on (see
   :func:`test_framing_limits`) — a peer naming 1 TiB used to kill the process
"""

from std.python import Python, PythonObject

from nova.tasks.redis_client import RedisClient, RespValue


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("Nova RESP parsing test FAILED: " + msg)
    print("  ok:", msg)


def _pair() raises -> PythonObject:
    """A socketpair as [client_end, peer_end]; both kept alive below."""
    return Python.import_module("socket").socketpair()


def _send(peer: PythonObject, raw: String) raises:
    """Write *raw* bytes to the peer end (str.encode → bytes)."""
    _ = peer.sendall(PythonObject(raw).encode())


def _feed(raw: String) raises -> RespValue:
    """Forge one reply of *raw* bytes and parse it.

    The pair is held in a list for the whole call: if Python collected the
    sockets first, their fds would close and the read would fail for a
    reason that has nothing to do with parsing.
    """
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _send(pair[1], raw)
    return client._read_reply()


def _feed_raising(raw: String, close_after: Bool = False) raises -> String:
    """Parse *raw* and return the error text; empty string if it parses.

    ``close_after`` hangs up the peer once *raw* is written.  Replies that
    are merely *incomplete* need it: reads here block, so a peer that stays
    open and says nothing more would wait forever instead of failing —
    which is the difference between a test that pins "raises" and a test
    that hangs.  Framing that is already wrong (a non-numeric length, an
    unknown tag) fails before any read and needs no hang-up.
    """
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _send(pair[1], raw)
    if close_after:
        _ = pair[1].close()
    var msg = ""
    try:
        _ = client._read_reply()
    except e:
        msg = String(e)
    return msg


def test_scalar_shapes() raises:
    """Simple / error / integer decode, including the integer's sign."""
    _assert(_feed("+OK\r\n").kind == 0, "simple string → text kind")
    _assert(_feed("+OK\r\n").text == "OK", "simple string keeps its body")
    _assert(_feed("+PONG\r\n").text == "PONG", "PONG decodes")

    var err = _feed_raising("-ERR unknown command\r\n")
    _assert(err != "", "error reply raises")
    _assert(err.find("unknown command") >= 0, "error text carries the message")

    _assert(_feed(":42\r\n").kind == 1, "integer → integer kind")
    _assert(_feed(":42\r\n").integer == 42, "integer value")
    _assert(_feed(":-7\r\n").integer == -7, "negative integer")
    _assert(_feed(":0\r\n").integer == 0, "zero integer")
    _assert(
        _feed(":9223372036854775807\r\n").integer == 9223372036854775807,
        "64-bit integer boundary",
    )


def test_bulk_strings() raises:
    """Bulk strings are length-delimited, so CR/LF inside them is data."""
    _assert(_feed("$3\r\nfoo\r\n").text == "foo", "bulk string")
    _assert(_feed("$0\r\n\r\n").text == "", "$0 is an empty string")
    _assert(not _feed("$0\r\n\r\n").is_null, "$0 is not nil — it is empty")
    _assert(_feed("$-1\r\n").is_null, "$-1 is nil")
    _assert(
        _feed("$4\r\na\r\nb\r\n").text == "a\r\nb",
        "CR/LF inside a bulk string is payload, not framing",
    )
    _assert(
        _feed("$5\r\nété\r\n").text == "été",
        "UTF-8 payload is counted in bytes and survives as-is",
    )


def test_arrays_and_nil() raises:
    """Array framing, including the two empty-ish cases people conflate."""
    var empty = _feed("*0\r\n")
    _assert(empty.kind == 2, "*0 → array kind")
    _assert(len(empty.items) == 0, "*0 has no elements")
    _assert(not empty.is_null, "*0 is an empty array, not nil")

    _assert(_feed("*-1\r\n").is_null, "*-1 is a nil array")

    var flat = _feed("*2\r\n$3\r\nfoo\r\n$3\r\nbar\r\n")
    _assert(flat.kind == 2, "array of bulk strings")
    _assert(len(flat.items) == 2, "two elements")
    _assert(flat.items[0] == "foo", "first element")
    _assert(flat.items[1] == "bar", "second element")

    _assert(
        _feed("*-1\r\n").kind == 0 and _feed("*0\r\n").kind == 2,
        "nil array and empty array stay distinguishable",
    )


def test_flat_array_mixed_element_kinds() raises:
    """Every scalar kind inside an array flattens to text.

    This is the one that bit Pub/Sub: RESP2's SUBSCRIBE acknowledgement is
    ``["subscribe", <channel>, :count]`` — an *integer* in the third slot.
    The reader accepted strings only, so the command that makes pub/sub
    work raised "unsupported nested array element" instead.
    """
    var mixed = _feed("*3\r\n$1\r\na\r\n:5\r\n+ok\r\n")
    _assert(len(mixed.items) == 3, "three elements of three different kinds")
    _assert(mixed.items[0] == "a", "bulk element")
    _assert(mixed.items[1] == "5", "integer element flattened to text")
    _assert(mixed.items[2] == "ok", "simple-string element")

    var sub = _feed("*3\r\n$9\r\nsubscribe\r\n$2\r\nch\r\n:1\r\n")
    _assert(len(sub.items) == 3, "SUBSCRIBE acknowledgement has 3 elements")
    _assert(sub.items[0] == "subscribe", "…kind first")
    _assert(sub.items[1] == "ch", "…channel second")
    _assert(sub.items[2] == "1", "…count third, as text")

    var with_nil = _feed("*3\r\n$1\r\na\r\n:5\r\n$-1\r\n")
    _assert(len(with_nil.items) == 3, "nil element is still an element")
    _assert(with_nil.items[2] == "", "nil inside an array flattens to empty")

    var unsub = _feed("*3\r\n$11\r\nunsubscribe\r\n$2\r\nch\r\n:0\r\n")
    _assert(unsub.items[2] == "0", "UNSUBSCRIBE count also arrives as integer")


def test_nested_arrays_are_rejected() raises:
    """Nested arrays raise instead of being read as garbage.

    A documented limit, not an oversight: every command this client issues
    returns a flat array, and a nested reader would need ``RespValue`` to
    hold children.  The failure mode that matters is *silence* — reading a
    nested reply as flat would desync the connection and mis-attribute the
    bytes of the next command's answer.  Raising keeps that from happening.
    """
    var msg = _feed_raising("*1\r\n*1\r\n$1\r\na\r\n")
    _assert(msg != "", "nested array raises")
    _assert(msg.find("nested") >= 0, "the error says what was wrong")

    # And the connection still parses what it does support afterwards.
    _assert(
        _feed("*1\r\n$1\r\na\r\n").items[0] == "a", "flat arrays still work"
    )


def test_malformed_input_raises() raises:
    """Bad framing raises rather than shifting the stream out of step."""
    _assert(
        _feed_raising("$x\r\nfoo\r\n").find("redis: invalid integer in reply") != -1,
        "non-numeric bulk length names its rule",
    )
    _assert(
        _feed_raising("*x\r\n").find("redis: invalid integer in reply") != -1,
        "non-numeric array count names its rule",
    )
    _assert(
        _feed_raising("*-2\r\n+PONG\r\n").find("redis: invalid array length in reply") != -1,
        "a negative array length names its rule",
    )
    _assert(
        _feed_raising("?weird\r\n").find("redis: unknown reply tag") != -1,
        "unknown reply tag names its rule",
    )
    _assert(
        _feed_raising("+OK\rX").find("redis: malformed CRLF terminator") != -1,
        "a broken line terminator names its rule",
    )
    _assert(
        _feed_raising("$3\r\nfooXY").find("redis: bulk string missing CRLF terminator") != -1,
        "a bulk body terminator names its rule",
    )
    _assert(
        _feed_raising("+OK", True).find(
            "redis: connection unavailable; close and reconnect"
        )
            != -1,
        "a hung-up connection says it is unavailable",
    )
    _assert(
        _feed_raising(":\r\n").find("redis: invalid integer in reply") != -1,
        "an empty integer body names its rule",
    )
    _assert(
        _feed_raising("*1\r\n$1\r\na", True) != "",
        "array cut off mid-element raises",
    )


def test_truncated_stream_raises_not_hangs() raises:
    """A peer that closes mid-reply raises; it does not block the reader.

    Reads are blocking, so this is the one case that could hang a worker
    instead of failing it: the server promises 100 bytes and dies after 3.
    """
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _send(pair[1], "$100\r\nabc")
    _ = pair[1].close()  # hang up mid-payload → recv sees EOF
    var msg = ""
    try:
        _ = client._read_reply()
    except e:
        msg = String(e)
    _assert(
        msg.find("redis: connection unavailable") != -1,
        "a truncated bulk names the hangup rule: " + msg,
    )


def test_two_replies_in_one_stream() raises:
    """Back-to-back replies read in order — no byte is swallowed."""
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _send(pair[1], "+first\r\n+second\r\n")
    _assert(client._read_reply().text == "first", "first reply in order")
    _assert(client._read_reply().text == "second", "second reply in order")

    # Framing survives a bulk payload carrying the terminator inside it.
    _send(
        pair[1],
        "*2\r\n$1\r\na\r\n$4\r\nx\r\ny\r\n+tail\r\n",
    )
    var arr = client._read_reply()
    _assert(len(arr.items) == 2, "array with embedded CRLF has 2 elements")
    _assert(arr.items[1] == "x\r\ny", "embedded CRLF is payload")
    _assert(
        client._read_reply().text == "tail",
        "the reply after it still frames correctly",
    )


def test_numeric_boundaries() raises:
    """Reject missing digits, invalid negative lengths and signed overflow."""
    var malformed: List[String] = [
        ":\r\n",
        ":-\r\n",
        "$\r\n",
        "$-\r\n",
        "*\r\n",
        "*-\r\n",
        "$-2\r\n",
        "*-2\r\n",
        ":9223372036854775808\r\n",
        ":-9223372036854775809\r\n",
        ":18446744073709551616\r\n",
        "$9223372036854775808\r\n",
        "*9223372036854775808\r\n",
    ]
    for raw in malformed:
        var msg = _feed_raising(raw)
        _assert(
            msg.find("invalid integer") >= 0
            or msg.find("redis: integer overflow") >= 0
            or msg.find("redis: invalid bulk length") >= 0
            or msg.find("invalid array length") >= 0,
            "reject numeric framing before payload read: " + raw,
        )
    _assert(
        _feed(":-9223372036854775808\r\n").integer == -9223372036854775808,
        "minimum signed 64-bit integer",
    )


def test_framing_limits() raises:
    """A peer-declared length is a claim, not a budget — cap it first.

    Reproduced before these limits existed, with the peer end of a socketpair
    standing in for a broken/ hostile server:

    - ``$1099511627776`` (1 TiB) went straight to the allocator, and the
      process died inside it — not an ``Error`` a caller could catch, an
      ``ABORT`` that took the whole worker down.
    - ``*1000000000`` left the reader waiting for a billion elements that
      were never going to arrive.
    - a control line with no CRLF grew its buffer for as long as the peer
      cared to write.

    All three are now refused before any allocation or loop starts.

    The line case deliberately leaves the peer **open**: without the cap the
    read blocks instead of raising, so this test hangs rather than passes
    (run_tests.sh's per-test timeout turns that into a failure).  Closing the
    peer instead would make it pass for the wrong reason — EOF raises anyway.
    """
    var bulk = _feed_raising("$1099511627776\r\n")
    _assert(bulk != "", "absurd bulk length raises instead of allocating it")
    _assert(bulk.find("exceeds") >= 0, "the error names the refused length")

    var arr = _feed_raising("*1000000000\r\n")
    _assert(arr != "", "absurd array length raises instead of looping")
    _assert(arr.find("exceeds") >= 0, "…same for arrays")

    # 70 KiB: over the cap, but under the ~208 KiB socketpair send buffer —
    # the peer writes it all before the client reads a byte, so feeding more
    # would deadlock the *test* (single-threaded sendall) rather than trip
    # the limit.
    var long_line = "+"
    for _ in range(70):
        long_line += String("A") * 1024
    var line = _feed_raising(long_line)
    _assert(line != "", "unterminated control line raises")
    _assert(line.find("control line") >= 0, "…says which limit tripped")

    # Tripwires: the caps must not eat replies a real server actually sends.
    _assert(_feed("$5\r\nhello\r\n").text == "hello", "ordinary bulk unaffected")
    _assert(_feed("$0\r\n\r\n").text == "", "empty bulk unaffected")
    var payload = String("x") * 4096
    _assert(
        _feed("$4096\r\n" + payload + "\r\n").text == payload,
        "a 4 KiB bulk still round-trips",
    )
    _assert(
        _feed("*2\r\n$1\r\na\r\n$1\r\nb\r\n").items[1] == "b",
        "ordinary arrays unaffected",
    )


def _check_failed_connection(raw: String, expected_error: String) raises:
    """A failed frame invalidates all wrappers sharing the socket."""
    var held = Python.import_module("builtins")  # 1.2: list 持有不保活 fd,改用 builtins 锚定
    var pair = _pair()
    held._nova_test_pair = pair
    var fd = Int32(Int(py=pair[0].fileno()))
    var client = RedisClient.from_fd(fd)
    var alias_client = RedisClient.from_fd(fd)
    _send(pair[1], raw)
    var msg = ""
    try:
        _ = client._read_reply()
    except e:
        msg = String(e)
    _assert(
        msg.find(expected_error) >= 0, "failed frame reports original error"
    )
    msg = ""
    try:
        _ = alias_client.ping()
    except e:
        msg = String(e)
    _assert(msg.find("connection") >= 0, "alias cannot accept leftover PONG")
    msg = ""
    try:
        _ = RedisClient.from_fd(fd)._read_reply()
    except e:
        msg = String(e)
    _assert(msg.find("connection") >= 0, "new wrapper cannot read stale bytes")
    _assert(
        client.fd() == fd,
        "failed socket retains descriptor until explicit close",
    )
    _ = pair[0].fileno()
    _ = pair[1].fileno()


def test_failed_connection_cannot_reuse_leftovers() raises:
    _assert(
        _feed_raising("*2\r\n*1\r\n+inner\r\n+PONG\r\n").find(
            "redis: unsupported nested array element"
        ) != -1,
        "a nested array names its rule",
    )
    _check_failed_connection("*2\r\n-ERR element\r\n+PONG\r\n", "server error")
    _check_failed_connection("$-2\r\n+PONG\r\n", "invalid bulk length")
    var pair = _pair()
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _assert(
        not client.read_subscription(0), "idle subscription returns timeout"
    )
    _ = pair[1].close()
    var msg = ""
    try:
        _ = client.read_subscription(0)
    except e:
        msg = String(e)
    _assert(msg.find("connection") >= 0, "subscription hangup raises")
    _ = pair[0].fileno()


def test_connect_rejects_invalid_ip_without_fd_leak() raises:
    var os = Python.import_module("os")
    var before = len(os.listdir("/proc/self/fd"))
    for _ in range(32):
        var ip_err = ""
        try:
            _ = RedisClient.connect("not-an-ip", 6399)
        except e:
            ip_err = String(e)
        _assert(ip_err.find("redis: invalid IP address") != -1,
            "the IP rejection names its rule: " + ip_err)
    var after = len(os.listdir("/proc/self/fd"))
    _assert(after <= before + 1, "invalid IP does not leak socket descriptors")


def test_server_error_keeps_complete_stream() raises:
    """A complete top-level server error leaves the next frame usable."""
    var pair = _pair()
    var client = RedisClient.from_fd(Int32(Int(py=pair[0].fileno())))
    _send(pair[1], "-ERR wrong type\r\n+PONG\r\n")
    var msg = ""
    try:
        _ = client._read_reply()
    except e:
        msg = String(e)
    _assert(msg.find("redis server error: ERR") >= 0, "server error reported")
    _assert(client.ping(), "complete top-level error preserves framing")
    _ = pair[0].fileno()
    _ = pair[1].fileno()

    # The request/response path reports server errors the same way.
    var pair2 = _pair()
    var client2 = RedisClient.from_fd(Int32(Int(py=pair2[0].fileno())))
    _send(pair2[1], "-ERR via cmd\r\n+PONG\r\n")
    var cmd_err = ""
    try:
        _ = client2.ping()
    except e:
        cmd_err = String(e)
    _assert(cmd_err.find("redis server error: ERR") != -1,
        "the command path names the server error: " + cmd_err)
    _ = pair2[0].fileno()
    _ = pair2[1].fileno()


def test_overflow_and_bad_lengths() raises:
    """Integer overflow and negative lengths name their rules."""
    _assert(
        _feed_raising(":99999999999999999999999\r\n").find("redis: integer overflow") != -1,
        "an overflowing integer names its rule",
    )
    _assert(
        _feed_raising("$-2\r\n").find("redis: invalid bulk length") != -1,
        "a negative bulk length names its rule",
    )


def _queued_pair(reply: String) raises -> PythonObject:
    """A socket pair whose peer side has already queued *reply*."""
    var held = Python.import_module("builtins")
    var pair = _pair()
    held._nova_test_pair = pair
    _send(pair[1], reply)
    return pair


def test_command_reply_type_errors() raises:
    """Commands that expect one reply kind reject the other kinds."""
    var pair_c = _queued_pair("+OK\r\n")
    var c = RedisClient.from_fd(Int32(Int(py=pair_c[0].fileno())))
    var keys = List[String]()
    var args = List[String]()
    var err = ""
    try:
        _ = c.eval_int("return 1", keys, args)
    except e:
        err = String(e)
    _assert(err.find("redis: EVAL returned a non-integer") != -1,
        "eval_int names its expectation: " + err)

    var pair_c2 = _queued_pair("*1\r\n:5\r\n")
    var c2 = RedisClient.from_fd(Int32(Int(py=pair_c2[0].fileno())))
    err = ""
    try:
        _ = c2.eval_optional_text("return 'x'", List[String](), List[String]())
    except e:
        err = String(e)
    _assert(err.find("redis: EVAL returned a non-string") != -1,
        "eval_optional_text names its expectation: " + err)

    var pair_c3 = _queued_pair("+OK\r\n")
    var c3 = RedisClient.from_fd(Int32(Int(py=pair_c3[0].fileno())))
    err = ""
    try:
        _ = c3.hset("k", "f", "v")
    except e:
        err = String(e)
    _assert(err.find("redis: HSET returned a non-integer") != -1,
        "hset names its expectation: " + err)

    var pair_c4 = _queued_pair("+OK\r\n")
    var c4 = RedisClient.from_fd(Int32(Int(py=pair_c4[0].fileno())))
    err = ""
    try:
        _ = c4.lpush("k", "v")
    except e:
        err = String(e)
    _assert(err.find("redis: LPUSH returned a non-integer") != -1,
        "lpush names its expectation: " + err)

    var pair_c5 = _queued_pair("+OK\r\n")
    var c5 = RedisClient.from_fd(Int32(Int(py=pair_c5[0].fileno())))
    err = ""
    try:
        _ = c5.lrem("k", 1, "v")
    except e:
        err = String(e)
    _assert(err.find("redis: LREM returned a non-integer") != -1,
        "lrem names its expectation: " + err)

    var pair_c6 = _queued_pair("+OK\r\n")
    var c6 = RedisClient.from_fd(Int32(Int(py=pair_c6[0].fileno())))
    err = ""
    try:
        _ = c6.client_id()
    except e:
        err = String(e)
    _assert(err.find("redis: CLIENT ID returned a non-integer") != -1,
        "client_id names its expectation: " + err)

    var pair_c7 = _queued_pair("+OK\r\n")
    var c7 = RedisClient.from_fd(Int32(Int(py=pair_c7[0].fileno())))
    err = ""
    try:
        _ = c7.publish("ch", "m")
    except e:
        err = String(e)
    _assert(err.find("redis: PUBLISH returned a non-integer") != -1,
        "publish names its expectation: " + err)

    var pair_c8 = _queued_pair("+OK\r\n")
    var c8 = RedisClient.from_fd(Int32(Int(py=pair_c8[0].fileno())))
    err = ""
    try:
        _ = c8.exists("k")
    except e:
        err = String(e)
    _assert(err.find("redis: EXISTS returned a non-integer") != -1,
        "exists names its expectation: " + err)

    var pair_c9 = _queued_pair("+OK\r\n")
    var c9 = RedisClient.from_fd(Int32(Int(py=pair_c9[0].fileno())))
    err = ""
    try:
        _ = c9.llen("k")
    except e:
        err = String(e)
    _assert(err.find("redis: LLEN returned a non-integer") != -1,
        "llen names its expectation: " + err)

    var pair_c10 = _queued_pair("+OK\r\n")
    var c10 = RedisClient.from_fd(Int32(Int(py=pair_c10[0].fileno())))
    err = ""
    try:
        var ls = c10.lrange("k", 0, -1)
    except e:
        err = String(e)
    _assert(err.find("redis: LRANGE returned a non-array") != -1,
        "lrange names its expectation: " + err)

    var pair_c11 = _queued_pair("+OK\r\n")
    var c11 = RedisClient.from_fd(Int32(Int(py=pair_c11[0].fileno())))
    err = ""
    try:
        _ = c11.keys("*")
    except e:
        err = String(e)
    _assert(err.find("redis: KEYS returned a non-array") != -1,
        "keys names its expectation: " + err)

    var pair_c12 = _queued_pair("+OK\r\n")
    var c12 = RedisClient.from_fd(Int32(Int(py=pair_c12[0].fileno())))
    err = ""
    try:
        _ = c12.subscriber_count("ch")
    except e:
        err = String(e)
    _assert(err.find("redis: unexpected PUBSUB NUMSUB") != -1,
        "subscriber_count names its expectation: " + err)


def test_more_command_and_pubsub_errors() raises:
    """HDEL/BRPOP/BRPOPLPUSH and pub/sub paths name their expectations."""
    var p1 = _queued_pair("+OK\r\n")
    var c1 = RedisClient.from_fd(Int32(Int(py=p1[0].fileno())))
    var err = ""
    try:
        _ = c1.hdel("k", "f")
    except e:
        err = String(e)
    _assert(err.find("redis: HDEL returned a non-integer") != -1,
        "hdel names its expectation: " + err)

    var p2 = _queued_pair("+OK\r\n")
    var c2 = RedisClient.from_fd(Int32(Int(py=p2[0].fileno())))
    err = ""
    try:
        _ = c2.brpop("k")
    except e:
        err = String(e)
    _assert(err.find("redis: unexpected BRPOP reply") != -1,
        "brpop names its expectation: " + err)

    var p3 = _queued_pair(":5\r\n")
    var c3 = RedisClient.from_fd(Int32(Int(py=p3[0].fileno())))
    err = ""
    try:
        _ = c3.brpoplpush("src", "dst")
    except e:
        err = String(e)
    _assert(err.find("redis: unexpected BRPOPLPUSH reply") != -1,
        "brpoplpush names its expectation: " + err)

    var p4 = _queued_pair("+OK\r\n")
    var c4 = RedisClient.from_fd(Int32(Int(py=p4[0].fileno())))
    err = ""
    try:
        _ = c4.subscribe("ch")
    except e:
        err = String(e)
    _assert(err.find("redis: unexpected SUBSCRIBE acknowledgement") != -1,
        "subscribe names its expectation: " + err)

    var p5 = _queued_pair("+OK\r\n")
    var c5 = RedisClient.from_fd(Int32(Int(py=p5[0].fileno())))
    err = ""
    try:
        _ = c5.unsubscribe("ch")
    except e:
        err = String(e)
    _assert(err.find("redis: unexpected UNSUBSCRIBE acknowledgement") != -1,
        "unsubscribe names its expectation: " + err)

    # read_subscription: scalar reply, empty push, unknown push kind.
    var p6 = _queued_pair("+OK\r\n")
    var c6 = RedisClient.from_fd(Int32(Int(py=p6[0].fileno())))
    err = ""
    try:
        _ = c6.read_subscription(0)
    except e:
        err = String(e)
    _assert(err.find("redis: expected a pub/sub push, got a scalar reply") != -1,
        "a scalar push names the shape rule: " + err)

    var p7 = _queued_pair("*0\r\n")
    var c7 = RedisClient.from_fd(Int32(Int(py=p7[0].fileno())))
    err = ""
    try:
        _ = c7.read_subscription(0)
    except e:
        err = String(e)
    _assert(err.find("redis: empty pub/sub push") != -1,
        "an empty push names the shape rule: " + err)

    var p8 = _queued_pair("*3\r\n$5\r\npong!\r\n$2\r\nch\r\n:1\r\n")
    var c8 = RedisClient.from_fd(Int32(Int(py=p8[0].fileno())))
    err = ""
    try:
        _ = c8.read_subscription(0)
    except e:
        err = String(e)
    _assert(err.find("redis: unhandled pub/sub push") != -1,
        "an unknown push kind names the rule: " + err)

    # The three recognised push shapes report their exact kind strings.
    var p9 = _queued_pair(
        "*3\r\n$7\r\nmessage\r\n$2\r\nch\r\n$1\r\nx\r\n"
    )
    var c9 = RedisClient.from_fd(Int32(Int(py=p9[0].fileno())))
    var m9 = c9.read_subscription(0)
    _assert(m9.value().kind == "message", "message pushes carry the message kind")
    _assert(m9.value().channel == "ch", "message pushes carry the channel")
    _assert(m9.value().body == "x", "message pushes carry the body")

    var p10 = _queued_pair(
        "*3\r\n$9\r\nsubscribe\r\n$2\r\nch\r\n:1\r\n"
    )
    var c10 = RedisClient.from_fd(Int32(Int(py=p10[0].fileno())))
    var m10 = c10.read_subscription(0)
    _assert(m10.value().kind == "subscribe", "subscribe acks carry the kind")
    _assert(Int(m10.value().count) == 1, "subscribe acks carry the count")

    var p11 = _queued_pair(
        "*3\r\n$11\r\nunsubscribe\r\n$2\r\nch\r\n:0\r\n"
    )
    var c11 = RedisClient.from_fd(Int32(Int(py=p11[0].fileno())))
    var m11 = c11.read_subscription(0)
    _assert(m11.value().kind == "unsubscribe", "unsubscribe acks carry the kind")


def main() raises:
    test_more_command_and_pubsub_errors()
    test_overflow_and_bad_lengths()
    test_command_reply_type_errors()
    test_framing_limits()
    test_connect_rejects_invalid_ip_without_fd_leak()
    test_failed_connection_cannot_reuse_leftovers()
    test_server_error_keeps_complete_stream()
    test_numeric_boundaries()
    test_scalar_shapes()
    test_bulk_strings()
    test_arrays_and_nil()
    test_flat_array_mixed_element_kinds()
    test_nested_arrays_are_rejected()
    test_malformed_input_raises()
    test_truncated_stream_raises_not_hangs()
    test_two_replies_in_one_stream()

    print("RESP 解析测试全部通过")
