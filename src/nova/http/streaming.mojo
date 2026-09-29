"""Nova streaming responses — background producers, NDJSON, chunked.

This module completes the streaming story that ``nova.http.sse``
started.  SSE gives you one-shot sync producers
(``nova_sse_stream``) plus a heartbeat-wrapped source; this module
adds:

- ``BackgroundStreamSource`` — a ``ChunkSource`` drained from a Python
  ``queue.Queue``.  The reactor pulls frames lazily; while the queue
  is momentarily empty and the producer thread is still alive the
  source yields a small keep-alive frame instead of an empty chunk
  (the reactor skips empty chunks and would spin on an idle open
  stream).
- ``background_stream_response(producer, content_type, ...)`` — a
  *genuine* background stream: the handler returns immediately and a
  Python daemon thread calls ``producer(put)``; each ``put(bytes)``
  pushes a chunk, and the stream ends when the producer returns.  A
  bounded queue gives simple backpressure (a slow consumer stalls the
  producer on ``put``).
- ``ndjson_response(items)`` — one-shot ``application/x-ndjson``
  (one JSON document per line).
- ``StreamingResponse`` — a small builder unifying NDJSON, chunked
  iterables and background producers.

The ``sync_sse_stream`` helper in ``nova.http.sse`` (renamed from
``background_sse_stream`` in 1.0.0) runs its producer synchronously;
this module's ``background_stream_response`` is the true background
path.

Example — LLM-token streaming with a Python producer thread::

    from nova.http.streaming import background_stream_response

    def handler(req) raises -> Response:
        def producer(put):
            for token in llm_stream(prompt):   # Python generator
                put(token.encode("utf-8"))
        return background_stream_response(producer)

Example — NDJSON event feed::

    from nova.http.streaming import ndjson_response

    def events(req) raises -> Response:
        return ndjson_response(['{"seq":1}', '{"seq":2}'])
"""

from flare.http import Response, stream_response
from flare.http.body import ChunkSource
from flare.http.cancel import Cancel
from std.collections import List
from std.ffi import c_int, external_call
from std.memory import Pointer, stack_allocation
from std.python import Python, PythonObject


# ── Byte helpers ─────────────────────────────────────────────────────────────
#
# ``Python.evaluate`` recompiles its source string on every call (~12–19 µs
# measured on this machine), and ``BackgroundStreamSource.next`` used to pay
# for three or four of them per chunk — plus one Python subscript per byte
# to copy the payload out.  A chunk therefore cost more to *read* than to
# send.  Everything below reaches libpython through ``external_call`` or a
# plain ``PythonObject`` attribute call instead: no source, no parse, no
# compile.


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to a byte list (byte-exact, UTF-8-safe)."""
    var out = List[UInt8](capacity=s.byte_length())
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^


def _zero_slot(slot: Pointer[UInt8, MutUntrackedOrigin]):
    """Zero an 8-byte out-parameter slot in place.

    Slots are stack-allocated *in the caller's frame* and handed down — a
    helper must never return one, since its frame is gone by then.
    """
    for i in range(8):
        slot.unsafe_offset(i).unsafe_write(copy=UInt8(0))


def _read_u64_slot(slot: Pointer[UInt8, MutUntrackedOrigin]) -> UInt64:
    """Read an 8-byte native value back out of a C out-parameter slot."""
    var v: UInt64 = 0
    for i in range(8):
        v |= UInt64(Int(slot.unsafe_offset(i).unsafe_load())) << UInt64(8 * i)
    return v


def _copy_bytes(ptr: UInt64, n: Int) raises -> List[UInt8]:
    """Copy *n* bytes at *ptr* into a ``List[UInt8]`` (verbatim, no recode)."""
    var out = List[UInt8](capacity=n)
    if n <= 0 or ptr == 0:
        return out^
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    var src = Span[UInt8](unsafe_ptr=p, length=n)
    for i in range(n):
        out.append(src[i])
    return out^


def _py_bytes_to_list(item: PythonObject) raises -> List[UInt8]:
    """Convert a Python ``bytes``/``str`` object to a ``List[UInt8]``.

    ``PyBytes_AsStringAndSize`` hands back the buffer CPython already owns,
    so the copy is a straight memcpy.  The old route — a ``len(x)`` lambda
    plus one ``x[i]`` Python subscript per byte — turned a 1 KiB chunk into
    a thousand round trips through the interpreter, which is why reading a
    chunk used to cost more than sending it.

    ``str`` chunks are not an error: they fall back to
    ``PyUnicode_AsUTF8AndSize``, which is how the old ``x[i]`` loop behaved
    for single-byte content.  ``bytearray`` is accepted as well (2026-09-29).
    """
    var buf = stack_allocation[8, UInt8]()
    var size = stack_allocation[8, UInt8]()
    _zero_slot(buf)
    _zero_slot(size)
    if (
        external_call["PyBytes_AsStringAndSize", c_int](
            item,
            buf.unsafe_bitcast[NoneType](),
            size.unsafe_bitcast[NoneType](),
        )
    ) == 0:
        return _copy_bytes(_read_u64_slot(buf), Int(_read_u64_slot(size)))
    _ = external_call["PyErr_Clear", NoneType]()
    # Not ``bytes`` — retry as ``str`` against its UTF-8 buffer, which is how
    # the old ``x[i]`` loop behaved for single-byte content.
    _zero_slot(size)
    var ptr = external_call["PyUnicode_AsUTF8AndSize", UInt64](
        item, size.unsafe_bitcast[NoneType]()
    )
    if ptr != 0:
        return _copy_bytes(ptr, Int(_read_u64_slot(size)))
    _ = external_call["PyErr_Clear", NoneType]()
    # Last: ``bytearray``, the other buffer WSGI apps hand back. ⚠️ Python 3.14
    # exports no ``PyByteArray_AsStringAndSize``, and ``PyByteArray_AsString``
    # does **no type check** — it returns a non-NULL garbage pointer for a
    # ``str`` (and for ``bytes``) as well, which crashes on read. So the type
    # has to be asked first.
    # ⚠️ 类型判断走 Python 层的 ``isinstance`` 而不是 ``PyObject_IsInstance``:
    # 后者在 ``std/ffi/__init__.mojo`` 里已经声明过,这里再声明一次会
    # "existing function with conflicting signature"(而且是编到某些编译单元才红)。
    var builtins = Python.import_module("builtins")
    if Int(py=builtins.isinstance(item, builtins.bytearray)) == 1:
        return _copy_bytes(
            external_call["PyByteArray_AsString", UInt64](item),
            external_call["PyByteArray_Size", Int](item),
        )
    _ = external_call["PyErr_Clear", NoneType]()
    raise Error("streaming: chunk is neither bytes, str nor bytearray")


def _str_to_py_bytes(s: String) raises -> PythonObject:
    """Encode a String as Python ``bytes`` (UTF-8)."""
    # ``PythonObject(s)`` builds the ``str`` with one C call and
    # ``.encode()`` is a plain attribute call — no source compiled.
    return PythonObject(s).encode()


# ── Queue helpers (Python ``queue.Queue``) ───────────────────────────────────


def _new_queue(maxsize: Int) raises -> PythonObject:
    """Create a Python ``queue.Queue`` (``maxsize <= 0`` → unbounded)."""
    var q = Python.import_module("queue")
    return q.Queue(maxsize=Python.int(maxsize))


def _queue_put(q: PythonObject, item: PythonObject) raises:
    """Push an item onto the queue (blocks when full → backpressure)."""
    _ = q.put(item)


def _queue_get_or_none(q: PythonObject, timeout_s: Float64) raises -> PythonObject:
    """Pop an item, or return Python ``None`` when the queue is empty.

    A single consumer pulls from the queue, so the ``qsize()`` guard
    makes ``get(timeout=...)`` effectively non-blocking.

    Both are ordinary attribute calls now — the ``qsize``/``get`` lookup
    is one ``PyObject_GetAttrString`` each, months cheaper than compiling
    the ``get(...) if qsize() > 0 else None`` lambda per chunk.
    """
    if Int(py=Python.int(q.qsize())) == 0:
        return PythonObject(None)
    return q.get(timeout=PythonObject(timeout_s))


def _is_py_none(obj: PythonObject) raises -> Bool:
    """True when *obj* is Python ``None`` (``Py_IsNone``, no source compile)."""
    return Int(external_call["Py_IsNone", c_int](obj)) != 0


def _py_none() raises -> PythonObject:
    """A Python ``None`` object (for absent optional references)."""
    return PythonObject(None)


def _thread_alive(thread: PythonObject) raises -> Bool:
    """True while the producer thread is running."""
    return Int(external_call["Py_IsTrue", c_int](thread.is_alive())) != 0


# ── Background stream source ────────────────────────────────────────────────


struct BackgroundStreamSource(ChunkSource, Movable):
    """A ``ChunkSource`` drained from a Python queue.

    The producer thread pushes byte chunks via ``put``; the stream ends
    once the producer returns (thread no longer alive) AND the queue is
    drained.  While the queue is momentarily empty and the thread is
    still alive, ``next`` returns a small keep-alive frame so the
    reactor keeps the connection open without spinning on empty chunks.
    """

    var _queue: PythonObject
    var _thread: PythonObject
    var _keepalive: String

    def __init__(
        out self,
        queue: PythonObject,
        thread: PythonObject,
        keepalive: String = "\n",
    ):
        self._queue = queue
        self._thread = thread
        self._keepalive = keepalive

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        """Yield the next chunk, a keep-alive frame, or ``None`` (EOS)."""
        if cancel.cancelled():
            return Optional[List[UInt8]]()
        var item = _queue_get_or_none(self._queue, 0.01)
        if not _is_py_none(item):
            return Optional[List[UInt8]](_py_bytes_to_list(item))
        # Queue empty — end of stream iff the producer is done.
        if _is_py_none(self._thread):
            # Eagerly queued iterable (no thread): empty queue means EOS.
            return Optional[List[UInt8]]()
        if not _thread_alive(self._thread):
            # The producer has finished, so no further ``put`` can land.
            # A trailing chunk enqueued between the empty ``get`` above
            # and the thread's exit is therefore still in the queue —
            # drain it before declaring EOS or the final frame (e.g. a
            # GraphQL subscription ``complete``) is silently dropped.
            var last = _queue_get_or_none(self._queue, 0.0)
            if not _is_py_none(last):
                return Optional[List[UInt8]](_py_bytes_to_list(last))
            return Optional[List[UInt8]]()
        return Optional[List[UInt8]](_str_to_bytes(self._keepalive))


# ── Background producer plumbing ─────────────────────────────────────────────


def background_stream_response(
    producer: PythonObject,
    content_type: String = "text/event-stream",
    buffer_size: Int = 256,
    keepalive: String = "\n",
    put_timeout_s: Float64 = 0.0,
) raises -> Response:
    """Stream a response from a Python producer running on a daemon thread.

    ``producer(put)`` is invoked on a Python thread; each ``put(bytes)``
    becomes one chunk on the wire and the stream ends when the producer
    returns.  The handler returns immediately — the response body is
    produced asynchronously with ``Transfer-Encoding: chunked``.

    Args:
        producer: Python callable ``(put) -> None``.
        content_type: Content-Type header (default ``text/event-stream``).
        buffer_size: Bounded queue capacity — a slow consumer stalls the
            producer on ``put`` when the queue is full (backpressure).
        keepalive: Frame emitted while the queue is momentarily empty
            and the producer is still running.
        put_timeout_s: When > 0, each ``put`` blocks at most this many
            seconds and raises ``queue.Full`` on a saturated queue.
            Long-lived producers (e.g. polling subscriptions) use this
            to observe a disconnected consumer and exit instead of
            blocking forever.

    Returns:
        ``Response`` with a streaming (chunked) body.
    """
    var q = _new_queue(buffer_size)
    var threading = Python.import_module("threading")
    # ``functools.partial`` builds the same closures the old Python lambda
    # did, without compiling any source: ``partial(p, put)`` is the
    # zero-argument callable ``Thread`` wants, and ``partial(q.put,
    # timeout=t)`` is the one-argument ``put`` the producer expects.
    var functools = Python.import_module("functools")
    var put = q.put
    if put_timeout_s > 0.0:
        put = functools.partial(put, timeout=PythonObject(put_timeout_s))
    var target = functools.partial(producer, put)
    var t = threading.Thread(target=target, daemon=True)
    _ = t.start()

    var src = BackgroundStreamSource(q, t, keepalive)
    var resp = stream_response[BackgroundStreamSource](src^)
    resp.headers.set("Content-Type", content_type)
    resp.headers.set("Cache-Control", "no-cache")
    resp.headers.set("Connection", "keep-alive")
    return resp^


# ── NDJSON ──────────────────────────────────────────────────────────────────


def ndjson_response(items: List[String]) raises -> Response:
    """Build an ``application/x-ndjson`` response (one JSON doc per line).

    Each item must already be a JSON document (e.g. produced by a JSON
    serializer); a newline is appended after every item so consumers
    can split on line boundaries.

    Args:
        items: JSON document strings, in wire order.

    Returns:
        A buffered ``Response`` with ``Content-Type: application/x-ndjson``.
    """
    var body = List[UInt8]()
    for i in range(len(items)):
        var line_bytes = _str_to_bytes(items[i])
        for j in range(len(line_bytes)):
            body.append(line_bytes[j])
        body.append(UInt8(10))  # \n
    var resp = Response(status=200, body=body^)
    resp.headers.set("Content-Type", "application/x-ndjson")
    resp.headers.set("Cache-Control", "no-cache")
    return resp^


# ── StreamingResponse builder ───────────────────────────────────────────────


struct StreamingResponse:
    """Builder for streaming (chunked) HTTP responses.

    Unifies NDJSON, chunked iterables and background producers under
    one ergonomic surface::

        def handler(req) raises -> Response:
            return StreamingResponse.from_ndjson(['{"n":1}', '{"n":2}'])
    """

    @staticmethod
    def from_iterable(
        chunks: List[String],
        content_type: String = "text/plain",
    ) raises -> Response:
        """Chunked response from a pre-computed list of strings.

        The chunks are queued eagerly and drained by the streaming
        path, so the response uses ``Transfer-Encoding: chunked`` with
        the given content type.
        """
        var q = _new_queue(-1)
        for i in range(len(chunks)):
            _queue_put(q, _str_to_py_bytes(chunks[i]))
        var src = BackgroundStreamSource(q, _py_none(), "\n")
        var resp = stream_response[BackgroundStreamSource](src^)
        resp.headers.set("Content-Type", content_type)
        return resp^

    @staticmethod
    def from_ndjson(items: List[String]) raises -> Response:
        """NDJSON response from a list of JSON document strings."""
        return ndjson_response(items)

    @staticmethod
    def from_background(
        producer: PythonObject,
        content_type: String = "text/event-stream",
        buffer_size: Int = 256,
        keepalive: String = "\n",
    ) raises -> Response:
        """Background-thread stream; see :func:`background_stream_response`."""
        return background_stream_response(
            producer,
            content_type=content_type,
            buffer_size=buffer_size,
            keepalive=keepalive,
        )
