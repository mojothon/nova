"""Pull-driven SSE sources for true (typewriter) streaming.

``OpenAISseSource`` hands the server reactor one SSE frame per writable
edge. Each ``next()`` call synchronously pulls the next frame from an
incremental upstream download (``HttpClient.post_streaming`` — TLS,
HTTP/1.1, bounded by ``SO_RCVTIMEO``), so content deltas reach the
client as the model produces them instead of in one burst after the
reply is complete.

Frame boundaries (a blank line, ``\\n\\n`` or ``\\r\\n\\r\\n``) are
detected on the fly; a frame may span multiple upstream chunks and
several frames may arrive inside a single chunk. At end-of-stream any
trailing bytes without a final blank line are flushed verbatim.

The source is generic over the transport (:trait:`flare.io.buf_reader.
Readable`) so both the TLS download (``post_streaming``) and the
cleartext download (``post_streaming_clear``) share the same framing.
"""

from std.collections import Optional

from nova.http import Cancel, ChunkSource, HttpDownload
from flare.io.buf_reader import Readable
from flare.http._client.client_stream import ClientStream  # TODO(flare 0.4.2): 改从 flare.http 公开导入

# Buffered-but-unconsumed bytes tolerated before compacting the tail.
comptime _MAX_PENDING: Int = 65_536


struct OpenAISseSource[R: Readable = ClientStream](ChunkSource, Movable):
    """Reactor-pulled SSE source over an incremental upstream download.

    Attributes:
        dl: The open upstream download positioned at the first body byte.
        pending: Bytes read from ``dl`` but not yet framed.
        pos: Cursor into ``pending`` marking consumed bytes.
        eof: ``dl`` reported end-of-stream.
    """

    var dl: HttpDownload[Self.R]
    var pending: List[UInt8]
    var pos: Int
    var eof: Bool

    def __init__(out self, var dl: HttpDownload[Self.R]):
        self.dl = dl^
        self.pending = List[UInt8]()
        self.pos = 0
        self.eof = False

    def _next_frame(mut self) -> Tuple[List[UInt8], Bool]:
        """Extract the next complete SSE frame (terminated by a blank line).

        Returns the frame (including its trailing blank line) and
        whether one was found.  Blank lines may use ``\\n\\n`` (LF) or
        ``\\r\\n\\r\\n`` (CRLF) — OpenAI sends LF, Anthropic CRLF.
        """
        var n = len(self.pending)
        var i = self.pos
        while i + 1 < n:
            if self.pending[i] == 0x0A:
                if self.pending[i + 1] == 0x0A:
                    var end = i + 2
                    var frame = List[UInt8](capacity=end - self.pos)
                    for k in range(self.pos, end):
                        frame.append(self.pending[k])
                    self.pos = end
                    return frame^, True
                if (
                    self.pending[i + 1] == 0x0D
                    and i + 2 < n
                    and self.pending[i + 2] == 0x0A
                ):
                    var end2 = i + 3
                    var frame2 = List[UInt8](capacity=end2 - self.pos)
                    for k in range(self.pos, end2):
                        frame2.append(self.pending[k])
                    self.pos = end2
                    return frame2^, True
            i += 1
        return List[UInt8](), False

    def _compact(mut self):
        """Drop already-consumed bytes once the buffered tail grows large."""
        if self.pos > _MAX_PENDING:
            var n = len(self.pending)
            var rest = List[UInt8](capacity=n - self.pos)
            for k in range(self.pos, n):
                rest.append(self.pending[k])
            self.pending = rest^
            self.pos = 0

    def next(mut self, cancel: Cancel) raises -> Optional[List[UInt8]]:
        """Yield the next SSE frame, or ``None`` at end-of-stream."""
        if cancel.cancelled():
            return Optional[List[UInt8]]()
        while True:
            var res = self._next_frame()
            var frame = res[0].copy()
            var found = res[1]
            if found:
                return Optional[List[UInt8]](frame^)
            if self.eof:
                # Flush trailing bytes that never got a final blank line.
                if self.pos < len(self.pending):
                    var n = len(self.pending)
                    var last = List[UInt8](capacity=n - self.pos)
                    for k in range(self.pos, n):
                        last.append(self.pending[k])
                    self.pending.clear()
                    self.pos = 0
                    return Optional[List[UInt8]](last^)
                return Optional[List[UInt8]]()
            var chunk = self.dl.read_chunk()
            if len(chunk) == 0:
                self.eof = True
            else:
                for b in chunk:
                    self.pending.append(b)
                self._compact()
