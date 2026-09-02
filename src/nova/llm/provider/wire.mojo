"""LLM wire helpers — JSON escaping and byte conversion.

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  These two free functions are
shared by the OpenAI and Anthropic providers for request-body
serialization and are re-exported by the package facade.
"""


def _json_escape(s: String) -> String:
    """Escape ``s`` for inclusion inside a JSON string literal.

    Returns the escaped body **without** the surrounding double quotes —
    callers wrap in ``"..."``.  Mirrors
    ``flare.http.structured_logger._json_escape``.
    """
    var n = s.byte_length()
    if n == 0:
        return String("")
    var out = String(capacity=n + 8)
    var p = s.unsafe_ptr()
    var hex_chars = String("0123456789abcdef")
    var hp = hex_chars.unsafe_ptr()
    # Plain bytes are copied in verbatim runs; only the escape set below
    # splits a run.  Every split point is an ASCII byte, so run boundaries
    # always fall on codepoint boundaries and multi-byte UTF-8 characters
    # survive untouched (chr(b) per byte would map 0xE7 to code point U+00E7
    # and re-encode on output as C3 A7 -- the double-encoding bug).
    var run_start = 0
    for i in range(n):
        var b = Int(p[unsafe_offset=i])
        if b == ord('"') or b == ord("\\") or b < 0x20:
            if run_start < i:
                out += s[byte = run_start:i]
            if b == ord('"'):
                out += '\\"'
            elif b == ord("\\"):
                out += "\\\\"
            elif b == 0x08:
                out += "\\b"
            elif b == 0x09:
                out += "\\t"
            elif b == 0x0A:
                out += "\\n"
            elif b == 0x0C:
                out += "\\f"
            elif b == 0x0D:
                out += "\\r"
            else:
                out += "\\u00"
                out += chr(Int(hp[unsafe_offset=(b >> 4) & 0xF]))
                out += chr(Int(hp[unsafe_offset=b & 0xF]))
            run_start = i + 1
    if run_start < n:
        out += s[byte = run_start:n]
    return out^


def _str_to_bytes(s: String) -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes for a request body."""
    return List[UInt8](s.as_bytes())
