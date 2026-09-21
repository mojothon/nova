"""
Blowfish block cipher — the EksBlowfish core that bcrypt is built on.

A straight port of OpenBSD's ``blf.c`` (Niels Provos, 1997) to Mojo,
kept deliberately close to the original so it can be checked against it
line by line: a 16-round Feistel network over an 18-word P-array and
four 256-word S-boxes, with the two key-expansion passes bcrypt adds
(:func:`expandstate` and :func:`expand0state`).

The initial P/S tables live in :mod:`nova.security.blowfish_tables`.
"""

from std.collections import List

from nova.security.blowfish_tables import (
    p_init,
    s0_init,
    s1_init,
    s2_init,
    s3_init,
)


struct Blowfish(Movable):
    """Blowfish state: an 18-word P-array plus four 256-word S-boxes.

    ``j`` is the ``BLF_J`` byte cursor of ``stream2word``.  In C it is a
    file-scope global; carrying it on the state makes the cipher
    re-entrant, which matters as soon as two hashes could ever be
    derived in overlapping calls.
    """

    var p: List[UInt32]
    """The 18 subkey words (P-array)."""

    var s: List[List[UInt32]]
    """The four 256-word S-boxes, indexed ``s[box][word]``."""

    var j: Int
    """Byte cursor for :func:`_stream2word`."""

    def __init__(out self):
        """Load the standard initial state (the π tables)."""
        self.p = p_init()
        var boxes = List[List[UInt32]]()
        boxes.append(s0_init())
        boxes.append(s1_init())
        boxes.append(s2_init())
        boxes.append(s3_init())
        self.s = boxes^
        self.j = 0

    def _f(self, w: UInt32) -> UInt32:
        """The round function: ``((S0[b3] + S1[b2]) ^ S2[b1]) + S3[b0]``.

        *w* is one 32-bit half-block; ``b0 … b3`` are its bytes from
        least to most significant — the little-endian byte view the C
        code reaches through a ``uint8_t`` alias.
        """
        var b0 = Int(w & 0xFF)
        var b1 = Int((w >> 8) & 0xFF)
        var b2 = Int((w >> 16) & 0xFF)
        var b3 = Int((w >> 24) & 0xFF)
        return (
            (self.s[0][b3] + self.s[1][b2]) ^ self.s[2][b1]
        ) + self.s[3][b0]

    def _encipher(mut self, mut d: List[UInt32], off: Int):
        """Encrypt the two-word block at *off* (16-round Feistel, in place).

        The halves are updated in a fixed order — right with the current
        left, then left with the just-updated right — so the two
        assignments are not interchangeable.
        """
        d[off] ^= self.p[0]
        var i = 1
        while i < 16:
            d[off + 1] ^= self._f(d[off]) ^ self.p[i]
            d[off] ^= self._f(d[off + 1]) ^ self.p[i + 1]
            i += 2
        var t = d[off]
        d[off] = d[off + 1] ^ self.p[17]
        d[off + 1] = t

    def _stream2word(mut self, data: List[UInt8]) -> UInt32:
        """Next four bytes of *data* as a big-endian word, wrapping at the end.

        Short keys are cycled: the cursor restarts at 0 once it walks
        off *data*, which is what lets a 64-byte digest expand an
        18-word P-array.
        """
        var temp: UInt32 = 0
        for _ in range(4):
            if self.j >= len(data):
                self.j = 0
            temp = (temp << 8) | UInt32(data[self.j])
            self.j += 1
        return temp

    def expand0state(mut self, key: List[UInt8]):
        """EksBlowfish expansion with an all-zero data stream (``expand0state``).

        Every P and S word is replaced by successively encrypting a
        running two-word block seeded with zeros; the key only steers
        the XOR into the P-array up front.
        """
        self.j = 0
        # Word first, then assign: taking ``self.p[i]`` as a reference and
        # calling a mutating method in the same expression would invalidate it.
        for i in range(18):
            var w = self._stream2word(key)
            self.p[i] = self.p[i] ^ w
        self.j = 0
        var d = List[UInt32]()
        d.append(UInt32(0))
        d.append(UInt32(0))
        for i in range(0, 18, 2):
            self._encipher(d, 0)
            self.p[i] = d[0]
            self.p[i + 1] = d[1]
        for i in range(4):
            for k in range(0, 256, 2):
                self._encipher(d, 0)
                self.s[i][k] = d[0]
                self.s[i][k + 1] = d[1]

    def expandstate(mut self, data: List[UInt8], key: List[UInt8]):
        """EksBlowfish expansion with *data* mixed in (``expandstate``).

        Same walk as :func:`expand0state`, except each block is first
        XORed with words streamed from *data* — this is the pass that
        folds the salt into the state.
        """
        self.j = 0
        for i in range(18):
            var w = self._stream2word(key)
            self.p[i] = self.p[i] ^ w
        self.j = 0
        var d = List[UInt32]()
        d.append(UInt32(0))
        d.append(UInt32(0))
        for i in range(0, 18, 2):
            var w0 = self._stream2word(data)
            var w1 = self._stream2word(data)
            d[0] = d[0] ^ w0
            d[1] = d[1] ^ w1
            self._encipher(d, 0)
            self.p[i] = d[0]
            self.p[i + 1] = d[1]
        for i in range(4):
            for k in range(0, 256, 2):
                var w0 = self._stream2word(data)
                var w1 = self._stream2word(data)
                d[0] = d[0] ^ w0
                d[1] = d[1] ^ w1
                self._encipher(d, 0)
                self.s[i][k] = d[0]
                self.s[i][k + 1] = d[1]
        self.j = 0
