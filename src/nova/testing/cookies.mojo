"""Cookie jar shared by Nova's test clients.

``TestClient`` (in-process) and ``TransportClient`` (real socket) both
pose as a browser: collect every ``Set-Cookie`` a response emits, send
them back on the next request, honour deletion semantics. Keeping that in
one struct stops the two clients from drifting — a cookie rule that only
holds on one of them is a bug waiting for a migration.

Deletion follows ``nova.session``: ``Max-Age=0`` removes the cookie, and
so does an ``Expires`` attribute in the past. Everything else upserts,
stored verbatim (signed session cookies keep their signature).

Example::

    var jar = TestCookieJar()
    jar.set("sid", "abc")
    check(jar.header_value() == "sid=abc")
"""

from std.collections import List

from nova.http import HeaderMap, Response


struct TestCookieJar(Movable):
    """Name/value cookie storage with browser-like expiry rules.

    An explicit ``Cookie`` header passed to a request always wins over
    the jar, so hand-rolled tests keep working unchanged — see
    :meth:`TransportClient.request` and :meth:`TestClient.request`.

    Fields:
        _entries: ``name=value`` pairs, in insertion then update order.
    """

    var _entries: List[String]

    def __init__(out self):
        """Start empty."""
        self._entries = List[String]()

    # ── Read ─────────────────────────────────────────────────────

    def get(self, name: String) -> String:
        """Return the stored value for ``name``, or ``""`` when absent.

        Mirrors ``HeaderMap.get``: an empty string means "no cookie", so
        tests read naturally without a two-step ``contains`` check.
        """
        var idx = self._find(name)
        if idx < 0:
            return ""
        var entry = self._entries[idx]
        return String(entry[byte=entry.find("=") + 1:])

    def len(self) -> Int:
        """How many cookies the jar currently holds."""
        return len(self._entries)

    def is_empty(self) -> Bool:
        """True when the jar holds nothing."""
        return len(self._entries) == 0

    def header_value(self) -> String:
        """Render the jar as a ``Cookie`` header value (``a=1; b=2``)."""
        var out = String("")
        for i in range(len(self._entries)):
            if i > 0:
                out += String("; ")
            out += self._entries[i]
        return out

    # ── Write ────────────────────────────────────────────────────

    def set(mut self, name: String, value: String) raises:
        """Insert or replace ``name``.

        Useful for seeding a signed session cookie before the first
        request, when the handshake endpoint is not part of the test.
        """
        var idx = self._find(name)
        if idx >= 0:
            self._entries[idx] = name + "=" + value
        else:
            self._entries.append(name + "=" + value)

    def clear(mut self):
        """Empty the jar."""
        while len(self._entries) > 0:
            var _ = self._entries.pop()

    def absorb(mut self, resp: Response) raises:
        """Collect every ``Set-Cookie`` header ``resp`` emitted."""
        self.absorb_headers(resp.headers)

    def absorb_headers(mut self, headers: HeaderMap) raises:
        """Collect every ``Set-Cookie`` entry of a ``HeaderMap``.

        Called by both clients — the in-process one has a ``Response``,
        the transport-level one has parsed headers — so a cookie that
        only appears over a real socket still lands in the jar.
        """
        var raw = headers.get_all("Set-Cookie")
        for i in range(len(raw)):
            self._absorb_one(String(raw[i]))

    def _absorb_one(mut self, header: String) raises:
        if header == "":
            return
        var eq = header.find("=")
        if eq <= 0:
            return
        var name = String(header[byte=0:eq])
        var value = String(header[byte=eq + 1:])
        # Strip attributes after the value (everything past the first ';').
        var semi = value.find(";")
        if semi >= 0:
            var trimmed = String(value[byte=0:semi])
            value = trimmed
        # Uppercase once and pad with spaces so every attribute is matched
        # whole-word — "MAX-AGE=0" must not match, say, a value containing
        # the substring.
        var upper = String(" " + header.upper() + " ")
        var expired = (
            upper.find(" MAX-AGE=0") >= 0
            or upper.find(" MAX-AGE = 0") >= 0
            or upper.find(" EXPIRES=THU, 01 JAN 1970") >= 0
        )
        if expired:
            self._drop(name)
        else:
            self.set(name, value)

    def _drop(mut self, name: String) raises:
        var idx = self._find(name)
        if idx >= 0:
            _ = self._entries.pop(idx)

    def _find(self, name: String) -> Int:
        for i in range(len(self._entries)):
            var entry = self._entries[i]
            if entry[byte=0 : entry.find("=")] == name:
                return i
        return -1
