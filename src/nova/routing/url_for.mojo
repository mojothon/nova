"""Reverse routing — build the URL for a named route.

Routing answers "what handles this path?"; this module answers the
other half, "what is the path for this route?". Register a route under
a name and the app has one place that knows its shape::

    app.get("/users/{id}/posts/{slug}", show_post, name="post")
    app.url_for("post", {"id": "42", "slug": "hello"})
    # -> /users/42/posts/hello

Two decisions are worth stating, because both are the kind that only
show up in production:

* **Values are percent-encoded per component.** Everything outside the
  RFC 3986 unreserved set is escaped — ``/``, ``?``, ``#`` and ``%``
  included — so a value can never change the shape of the URL it is
  placed in. An id of ``../admin`` stays inside its own segment instead
  of climbing out of it, and a slug with a space in it is still one
  segment. The route template itself is authored by the developer and
  is copied through unchanged.

* **A missing value is an error, not an empty string.** A half-built
  ``/users//posts`` is a URL that resolves to something the author never
  meant, which is worse than one that never gets built.

Keys in *params* that are not path parameters become the query string,
sorted so the same call always produces the same URL — the point being
that these strings end up in caches and `ETag`-shaped places where two
spellings of one URL are two entries.
"""

from std.collections import Dict, List


comptime _HEX = "0123456789ABCDEF"


def _is_unreserved(b: UInt8) -> Bool:
    """RFC 3986 §2.3 — ``ALPHA / DIGIT / "-" / "." / "_" / "~"``."""
    var c = Int(b)
    if c >= ord("a") and c <= ord("z"):
        return True
    if c >= ord("A") and c <= ord("Z"):
        return True
    if c >= ord("0") and c <= ord("9"):
        return True
    return c == ord("-") or c == ord(".") or c == ord("_") or c == ord("~")


def encode_uri_component(value: String) -> String:
    """Percent-encode *value* for one path segment or one query value.

    Conservative on purpose: the escaped set is safe in both positions,
    so there is no "did you mean the path one?" question. Non-ASCII is
    escaped byte by byte, which is what a UTF-8 URL needs.
    """
    var out = String("")
    var n = value.byte_length()
    if n == 0:
        return out
    var ptr = value.unsafe_ptr()
    var start = 0
    var i = 0
    while i < n:
        if _is_unreserved(ptr[unsafe_offset=i]):
            i += 1
            continue
        if i > start:
            out += String(value[byte=start:i])
        var b = Int(ptr[unsafe_offset=i])
        var hi = b // 16
        var lo = b - hi * 16
        out += "%"
        out += String(_HEX[byte=hi:hi + 1])
        out += String(_HEX[byte=lo:lo + 1])
        i += 1
        start = i
    if start < n:
        out += String(value[byte=start:n])
    return out


def build_path(
    template: String,
    params: Dict[String, String],
    mut used: List[String],
) raises -> String:
    """Fill a route template's ``{param}`` placeholders.

    Args:
        template: The URI template as registered (``"/users/{id}"``).
        params: Values by parameter name.
        used: Accumulator — every name taken from *params* is appended,
            so the caller can tell which keys are left for the query
            string.

    Raises:
        A missing value, or a template with an unclosed ``{``. A
        template the author cannot have meant is a bug in the app, not
        something to render around.
    """
    var out = String("")
    var n = template.byte_length()
    if n == 0:
        return out
    var ptr = template.unsafe_ptr()
    var i = 0
    while i < n:
        if Int(ptr[unsafe_offset=i]) != ord("{"):
            var start = i
            while i < n and Int(ptr[unsafe_offset=i]) != ord("{"):
                i += 1
            out += String(template[byte=start:i])
            continue

        var close = i + 1
        while close < n and Int(ptr[unsafe_offset=close]) != ord("}"):
            close += 1
        if close >= n:
            raise Error("url_for: unclosed '{' in route template: " + template)

        var name = String(template[byte=i + 1:close])
        var found = params.find(name)
        if not found:
            raise Error(
                "url_for: no value for path parameter '" + name + "' in route "
                + template
            )
        out += encode_uri_component(String(found.value()))
        used.append(name)
        i = close + 1
    return out


def build_query(
    params: Dict[String, String],
    used: List[String],
) raises -> String:
    """``?a=1&b=2`` from the *params* that were not path parameters.

    Sorted by key: the same call yields the same string every time,
    rather than one of several orderings the hash map happens to hand
    out that run.
    """
    var keys = List[String]()
    for k in params.keys():
        keys.append(String(k))
    _sort(keys)

    var out = String("")
    for i in range(len(keys)):
        var key = String(keys[i])
        if _contains(used, key):
            continue
        out += "&" if out.byte_length() > 0 else "?"
        out += encode_uri_component(key)
        out += "="
        out += encode_uri_component(String(params[key]))
    return out


def _sort(mut keys: List[String]) raises:
    """Insertion sort — *keys* is a handful of names per call."""
    var i = 1
    while i < len(keys):
        var hold = String(keys[i])
        var j = i - 1
        while j >= 0 and String(keys[j]) > hold:
            keys[j + 1] = String(keys[j])
            j -= 1
        keys[j + 1] = hold
        i += 1


def _contains(items: List[String], want: String) -> Bool:
    """Whether *want* is in *items*."""
    for i in range(len(items)):
        if String(items[i]) == want:
            return True
    return False
