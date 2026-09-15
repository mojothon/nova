"""LLM wire helpers — JSON escaping and byte conversion.

Split out of ``provider.mojo`` (architecture debt #4: god-file cleanup)
into the ``nova.llm.provider`` subpackage.  These two free functions are
shared by the OpenAI and Anthropic providers for request-body
serialization and are re-exported by the package facade.
"""

from nova.core.json_escape import json_escape


def _json_escape(s: String) -> String:
    """Escape ``s`` for inclusion inside a JSON string literal.

    Returns the escaped body **without** the surrounding double quotes —
    callers wrap in ``"..."``.

    Delegates to :func:`nova.core.json_escape.json_escape`, which scans
    with SIMD and copies plain runs verbatim. The byte-at-a-time version
    that used to live here did the same thing more slowly and — for
    non-ASCII prompts — incorrectly (``chr(0xC3)`` re-encodes as two
    bytes, so ``é`` reached the model as ``Ã©``).
    """
    return json_escape(s)


def _str_to_bytes(s: String) -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes for a request body."""
    return List[UInt8](s.as_bytes())
