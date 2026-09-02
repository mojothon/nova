"""MCP wire helpers — byte and JSON utility functions.

Lowest layer of ``nova.mcp.client``'s sibling modules: pure functions
with no dependency on the SSE subscription layer or the client struct.
Everything here is `from nova.mcp.wire import _str_to_bytes, ...`.
"""

from std.collections import List
from std.memory import unsafe_memcpy

from json.value import Value

from nova.mcp.types import (
    ToolInputSchema,
    ToolInputProperty,
)


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^


def _extract_sse_data(text: String) -> String:
    """If *text* is an SSE event stream, return the last ``data:`` payload.

    MCP servers may answer with ``text/event-stream`` even for plain
    JSON-RPC calls (the spec allows it).  Handles both a pure JSON body
    (returned unchanged) and a ``data: {...}``-style SSE frame.
    """
    if not text.startswith("data:") and not text.startswith("event:"):
        return text
    var lines = text.split("\n")
    var last_data = ""
    for i in range(len(lines)):
        var line = lines[i]
        if line.startswith("data:"):
            var payload = String(line[byte = 5:])
            if payload.startswith(" "):
                payload = String(payload[byte = 1:]).copy()
            last_data = payload
    return last_data^


def _object_has(obj: Value, key: String) raises -> Bool:
    """Return True if *obj* (a JSON object) contains *key*."""
    if not obj.is_object():
        return False
    var keys = obj.object_keys()
    for i in range(len(keys)):
        if keys[i] == key:
            return True
    return False


def _parse_input_schema(val: Value) raises -> ToolInputSchema:
    """Best-effort flat parse of an MCP ``inputSchema`` document.

    Only object schemas with scalar-typed properties are representable
    in :class:`ToolInputSchema`; anything else (nested objects, arrays,
    ``$ref``) degrades to an empty schema so callers advertise no
    parameters rather than wrong ones.  The raw ``inputSchema`` is
    intentionally *not* preserved here — ``outputSchema`` is the field
    that keeps its document verbatim (see :class:`JsonSchema`).
    """
    var schema = ToolInputSchema()
    try:
        if not val.is_object():
            return schema^
        var required = List[String]()
        if _object_has(val, "required"):
            var req = val["required"]
            if req.is_array():
                var req_items = req.array_items()
                for i in range(len(req_items)):
                    var rv = req_items[i].copy()
                    if rv.is_string():
                        required.append(rv.string_value())
        if _object_has(val, "properties"):
            var props = val["properties"]
            if props.is_object():
                var keys = props.object_keys()
                for i in range(len(keys)):
                    var k = keys[i]
                    var pv = props[k]
                    var ptype = "string"
                    var pdesc = ""
                    if pv.is_object():
                        if _object_has(pv, "type"):
                            var tv = pv["type"]
                            if tv.is_string():
                                ptype = tv.string_value()
                        if _object_has(pv, "description"):
                            var dv = pv["description"]
                            if dv.is_string():
                                pdesc = dv.string_value()
                    var is_required = False
                    for r in range(len(required)):
                        if required[r] == k:
                            is_required = True
                    schema.add_property(ToolInputProperty(
                        name=k,
                        type_name=ptype,
                        description=pdesc,
                        required=is_required,
                    ))
    except:
        pass
    return schema^
