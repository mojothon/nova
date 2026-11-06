"""Nova Datastar — SSE-driven hypermedia (Datastar 1.0 wire protocol).

Datastar (https://data-star.dev) is a hypermedia framework in which the
server drives the DOM over Server-Sent Events.  The frontend loads a small
``datastar.js`` module; backend actions respond with ``text/event-stream``
frames carrying Datastar's two event types:

- ``datastar-patch-elements`` — morph/insert/remove HTML elements.
- ``datastar-patch-signals`` — merge signals into the page state.

This module generates those frames as ``flare.http.sse.SseEvent`` values, so
they drop straight into the existing Nova SSE machinery (``SseChannel``,
``stream_sse_response``, ``SseReplayBuffer`` for Last-Event-ID resumption).

Wire shape (each event ends with a blank line):

    event: datastar-patch-elements
    data: selector #foo
    data: mode inner
    data: elements <div>
    data: elements     Hello world!
    data: elements </div>

Every ``data:`` line is ``key value`` (not a JSON blob); multiline values
repeat the key prefix per line.  Only non-default fields are emitted.

Example — a handler that streams a replacement fragment:

    from nova.datastar import patch_elements
    from nova.http.sse import SseChannel, stream_sse_response

    def update(req) raises -> Response:
        var ch = SseChannel()
        ch.push(patch_elements("<div id=\"clock\">12:00</div>"))
        ch.close()
        return stream_sse_response(ch^)

Frontend: include ``datastar.js`` (CDN or self-hosted) and mark the target
with an ``id`` — morphing matches by top-level element id by default.
"""

from std.collections import List

from nova.http.sse import SseEvent


# ── Wire constants ────────────────────────────────────────────────────────────


comptime PATCH_MODE_OUTER = "outer"
"""Default: morph the target's outerHTML (match by top-level element id)."""

comptime PATCH_MODE_INNER = "inner"
"""Morph the target's innerHTML."""

comptime PATCH_MODE_REPLACE = "replace"
"""Replace the target's outer HTML outright (no morph)."""

comptime PATCH_MODE_PREPEND = "prepend"
"""Insert the fragment as the target's first child."""

comptime PATCH_MODE_APPEND = "append"
"""Insert the fragment as the target's last child."""

comptime PATCH_MODE_BEFORE = "before"
"""Insert the fragment as a sibling before the target."""

comptime PATCH_MODE_AFTER = "after"
"""Insert the fragment as a sibling after the target."""

comptime PATCH_MODE_REMOVE = "remove"
"""Remove the target element (no ``elements`` field emitted)."""

comptime NAMESPACE_SVG = "svg"
"""Patch elements in the SVG XML namespace."""

comptime NAMESPACE_MATHML = "mathml"
"""Patch elements in the MathML XML namespace."""


def _valid_patch_mode(mode: String) -> Bool:
    """True if *mode* is one of the eight ``PATCH_MODE_*`` values."""
    return (
        mode == PATCH_MODE_OUTER
        or mode == PATCH_MODE_INNER
        or mode == PATCH_MODE_REPLACE
        or mode == PATCH_MODE_PREPEND
        or mode == PATCH_MODE_APPEND
        or mode == PATCH_MODE_BEFORE
        or mode == PATCH_MODE_AFTER
        or mode == PATCH_MODE_REMOVE
    )


def _valid_namespace(namespace: String) -> Bool:
    """True if *namespace* is empty, ``svg`` or ``mathml``."""
    return (
        namespace.byte_length() == 0
        or namespace == NAMESPACE_SVG
        or namespace == NAMESPACE_MATHML
    )


# ── Parameter structs ─────────────────────────────────────────────────────────


struct PatchElements(Copyable, Movable):
    """Parameters for a ``datastar-patch-elements`` event.

    Fields:
        elements: HTML fragment to patch.  May contain newlines — each
            line is emitted with the ``elements `` prefix, preserving
            the fragment byte-for-byte.
        selector: CSS selector for the target.  Empty (default) means
            Datastar morphs by matching the fragment's top-level element
            ``id``.
        mode: One of the :data:`PATCH_MODE_*` values.  Default ``outer``.
        namespace: Optional ``svg`` / ``mathml`` namespace (see
            :data:`NAMESPACE_SVG` / :data:`NAMESPACE_MATHML`).
        use_view_transition: Request a View Transition (default False).
        view_transition_selector: CSS selector of the element the View
            Transition applies to (default ``document``).
    """

    var elements: String
    var selector: String
    var mode: String
    var namespace: String
    var use_view_transition: Bool
    var view_transition_selector: String

    def __init__(
        out self,
        elements: String,
        selector: String = "",
        mode: String = PATCH_MODE_OUTER,
        namespace: String = "",
        use_view_transition: Bool = False,
        view_transition_selector: String = "",
    ) raises:
        """Build a patch-elements spec.

        Raises:
            Error: If *mode* is not one of the ``PATCH_MODE_*`` constants,
                or *namespace* is neither empty, ``svg`` nor ``mathml``.
                Both are programmer literals, not user input — a typo used
                to reach the wire and be silently ignored by the client,
                which turns a one-character mistake into "why is my patch
                not applying".  Rejecting here keeps the wire format
                honest (same posture as the HTTP negotiation helpers,
                which decline unsupported units instead of echoing them).
        """
        if not _valid_patch_mode(mode):
            raise Error(
                "unknown datastar patch mode '"
                + mode
                + "' (expected outer|inner|replace|prepend|append|before|after|remove)"
            )
        if not _valid_namespace(namespace):
            raise Error(
                "unknown datastar namespace '"
                + namespace
                + "' (expected empty, svg or mathml)"
            )
        self.elements = elements
        self.selector = selector
        self.mode = mode
        self.namespace = namespace
        self.use_view_transition = use_view_transition
        self.view_transition_selector = view_transition_selector


struct PatchSignals(Copyable, Movable):
    """Parameters for a ``datastar-patch-signals`` event.

    Fields:
        signals: JSON in ``data-signals`` format, e.g.
            ``{"foo": 1, "bar": null}``.  A value of ``null`` removes the
            signal.  JSON may span lines (whitespace is preserved).
        only_if_missing: Only update signals that are not already present
            in the page state (default False).
    """

    var signals: String
    var only_if_missing: Bool

    def __init__(out self, signals: String, only_if_missing: Bool = False):
        self.signals = signals
        self.only_if_missing = only_if_missing


# ── Frame building ────────────────────────────────────────────────────────────


def _add_kv(mut lines: List[String], key: String, value: String):
    """Append ``key <line>`` entries for each line of ``value``.

    Newlines inside ``value`` are split into repeated key-prefixed lines —
    the Datastar multiline field convention (the client re-joins the
    values with ``\\n``).
    """
    var n = value.byte_length()
    var p = value.unsafe_ptr()
    var line_start = 0
    var i = 0
    while i <= n:
        if i == n or Int(p[unsafe_offset=i]) == ord("\n"):
            lines.append(key + " " + value[byte=line_start:i])
            line_start = i + 1
        i += 1


def patch_elements_event(var p: PatchElements) -> SseEvent:
    """Build a ``datastar-patch-elements`` event from a
    :class:`PatchElements` spec.

    Non-default fields are emitted first (selector, mode, namespace,
    useViewTransition, viewTransitionSelector), followed by the mandatory
    ``elements`` field.  Only ``mode remove`` omits ``elements``.
    """
    var lines = List[String]()
    if p.selector.byte_length() > 0:
        _add_kv(lines, "selector", p.selector)
    if p.mode != PATCH_MODE_OUTER:
        _add_kv(lines, "mode", p.mode)
    if p.namespace.byte_length() > 0:
        _add_kv(lines, "namespace", p.namespace)
    if p.use_view_transition:
        _add_kv(lines, "useViewTransition", "true")
    if p.view_transition_selector.byte_length() > 0:
        _add_kv(lines, "viewTransitionSelector", p.view_transition_selector)
    if p.mode != PATCH_MODE_REMOVE:
        _add_kv(lines, "elements", p.elements)

    var data = String(capacity_bytes=64 + p.elements.byte_length() * 2)
    for i in range(len(lines)):
        if i > 0:
            data += "\n"
        data += lines[i]

    return SseEvent(data, "datastar-patch-elements", String(""), -1)


def patch_signals_event(var p: PatchSignals) -> SseEvent:
    """Build a ``datastar-patch-signals`` event from a
    :class:`PatchSignals` spec.
    """
    var lines = List[String]()
    if p.only_if_missing:
        _add_kv(lines, "onlyIfMissing", "true")
    _add_kv(lines, "signals", p.signals)

    var data = String(capacity_bytes=32 + p.signals.byte_length())
    for i in range(len(lines)):
        if i > 0:
            data += "\n"
        data += lines[i]

    return SseEvent(data, "datastar-patch-signals", String(""), -1)


# ── Convenience constructors ──────────────────────────────────────────────────


def patch_elements(
    elements: String,
    selector: String = "",
    mode: String = PATCH_MODE_OUTER,
    namespace: String = "",
    use_view_transition: Bool = False,
    view_transition_selector: String = "",
) raises -> SseEvent:
    """One-liner ``datastar-patch-elements`` event.  See
    :class:`PatchElements` for the field meanings.

    Raises:
        Error: If *mode* / *namespace* is not a documented value (see
            :meth:`PatchElements.__init__`).
    """
    var p = PatchElements(
        elements=elements,
        selector=selector,
        mode=mode,
        namespace=namespace,
        use_view_transition=use_view_transition,
        view_transition_selector=view_transition_selector,
    )
    return patch_elements_event(p^)


def patch_signals(signals: String, only_if_missing: Bool = False) -> SseEvent:
    """One-liner ``datastar-patch-signals`` event.  ``signals`` is JSON in
    ``data-signals`` format.
    """
    var p = PatchSignals(signals=signals, only_if_missing=only_if_missing)
    return patch_signals_event(p^)
