"""Trace sampling policy configuration for ``nova.observability``.

Zero-SDK sampling, mirroring OpenTelemetry's ``AlwaysOnSampler`` /
``AlwaysOffSampler`` / ``TraceIdRatioBasedSampler`` behind one configurable
struct.  ``TraceMiddleware`` takes a ``TraceSampler`` and decides per request
whether the HTTP root span is recorded:

- ``always`` — record every request (the default, unchanged behaviour).
- ``never`` — record nothing.
- ``ratio`` — record approximately ``ratio`` of root requests, chosen
  deterministically from the upper 8 bytes of the trace id so every service
  in a trace reaches the same decision (consistent sampling).

Parent inheritance: when a request carries a valid inbound ``traceparent``,
the decision follows the parent's ``sampled`` flag — a parent that already
sampled forces sampling here (the trace must stay complete), and a parent
that dropped is not re-sampled.  The configured policy only applies to root
requests (no inbound ``traceparent``).

The environment convenience :func:`sampler_from_env` reads ``NOVA_TRACE_SAMPLER``
(``always`` | ``never`` | ``ratio``) and ``NOVA_TRACE_SAMPLER_ARG`` (the ratio
for ``ratio``, ``0.0``-``1.0``), matching the OTel ``OTEL_TRACES_SAMPLER`` /
``OTEL_TRACES_SAMPLER_ARG`` convention.
"""

from std.collections import Optional
from std.python import Python, PythonObject

comptime SAMPLER_ALWAYS = "always"
comptime SAMPLER_NEVER = "never"
comptime SAMPLER_RATIO = "ratio"


struct TraceSampler(ImplicitlyCopyable):
    """Sampling policy: ``kind`` (always/never/ratio) plus ``ratio``.

    ``ratio`` must be in ``[0.0, 1.0]`` and is only consulted for
    ``kind == "ratio"``; ``always``/``never`` accept any ``ratio`` in range
    without using it.  ``kind`` must be one of :data:`SAMPLER_ALWAYS`,
    :data:`SAMPLER_NEVER` or :data:`SAMPLER_RATIO`.
    """

    var kind: String
    """One of ``"always"`` / ``"never"`` / ``"ratio"``."""
    var ratio: Float64
    """Sampling ratio for ``"ratio"`` (``0.0``-``1.0``)."""

    def __init__(out self):
        """Default policy — ``always``, unchanged behaviour."""
        self.kind = SAMPLER_ALWAYS
        self.ratio = 1.0

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.ratio = copy.ratio

    def __init__(out self, *, deinit move: Self):
        self.kind = move.kind^
        self.ratio = move.ratio

    def __init__(out self, kind: String, ratio: Float64 = 1.0) raises:
        if kind != SAMPLER_ALWAYS and kind != SAMPLER_NEVER and kind != SAMPLER_RATIO:
            raise Error("invalid sampler kind: " + kind)
        if ratio < 0.0 or ratio > 1.0:
            raise Error("sampler ratio must be in [0.0, 1.0], got " + String(ratio))
        self.kind = kind
        self.ratio = ratio


def _hex_digit_value(b: Int) -> Int:
    """Decimal value of hex byte *b*, or ``-1`` for a non-hex byte."""
    if b >= 48 and b <= 57:
        return b - 48
    if b >= 97 and b <= 102:
        return b - 97 + 10
    if b >= 65 and b <= 70:
        return b - 65 + 10
    return -1


def _trace_id_high64(trace_id: String) raises -> UInt64:
    """Upper (left-most) 8 bytes of *trace_id* as a big-endian ``UInt64``.

    This is the deterministic hash OTel's ``TraceIdRatioBasedSampler`` uses
    so that equal trace ids always get the same decision across services.
    """
    var acc: UInt64 = 0
    var n = trace_id.byte_length()
    for i in range(16):
        if i >= n:
            break
        var v = _hex_digit_value(Int(trace_id.unsafe_ptr()[unsafe_offset=i]))
        if v < 0:
            raise Error("trace id contains a non-hex character")
        acc = acc * 16 + UInt64(v)
    return acc


def sampler_ratio_sample(ratio: Float64, trace_id: String) raises -> Bool:
    """OTel ``TraceIdRatioBased``-style decision for *trace_id*.

    The upper 8 bytes of *trace_id* form a 64-bit value; its 63-bit
    right-shift is compared (strictly less-than) against ``ratio * 2^63``.
    ``2^63`` is exactly representable as ``Float64`` (unlike ``2^63 - 1``,
    which rounds up and would let ``ratio = 1.0``-ish boundaries mis-sample
    the top half of the id space), so both ends are exact: ``ratio = 1.0``
    samples everything, ``ratio = 0.0`` samples nothing, and equal trace
    ids always decide the same way regardless of which service evaluates
    them (consistent sampling).
    """
    if ratio <= 0.0:
        return False
    if ratio >= 1.0:
        return True
    var acc = _trace_id_high64(trace_id)
    # ratio < 1.0 guarantees the product fits in a signed Int (≤ 2^63 - 1).
    var threshold = UInt64(Int(ratio * 9223372036854775808.0))  # ratio * 2^63
    return (acc >> 1) < threshold


def sampler_decide(
    sampler: TraceSampler, trace_id: String, parent_sampled: Optional[Bool]
) raises -> Bool:
    """Sampling decision for one request.

    When *parent_sampled* is not ``None`` (a valid inbound ``traceparent``
    existed) the parent's decision is inherited — a sampled parent forces
    sampling here, a dropped parent is not re-sampled.  For root requests
    (no inbound context) the configured policy applies: ``always`` samples
    everything, ``never`` drops everything, ``ratio`` samples deterministically
    from the upper 8 bytes of *trace_id*.
    """
    if parent_sampled is not None:
        return parent_sampled.value()
    if sampler.kind == SAMPLER_NEVER:
        return False
    if sampler.kind == SAMPLER_ALWAYS:
        return True
    return sampler_ratio_sample(sampler.ratio, trace_id)


def _env_get(name: String, default: String) raises -> String:
    var v = Python.evaluate(
        "lambda n, d: __import__('os').environ.get(n, d)"
    )(PythonObject(name), PythonObject(default))
    return String(v)


def sampler_from_env() raises -> TraceSampler:
    """Build a ``TraceSampler`` from ``NOVA_TRACE_SAMPLER`` / ``NOVA_TRACE_SAMPLER_ARG``.

    ``NOVA_TRACE_SAMPLER`` selects the policy (``always`` / ``never`` /
    ``ratio``, default ``always``); ``NOVA_TRACE_SAMPLER_ARG`` supplies the
    ratio for ``ratio`` (``0.0``-``1.0``, default ``1.0``).  A missing or
    empty ``NOVA_TRACE_SAMPLER_ARG`` falls back to ``1.0``.  Invalid kind or
    out-of-range / unparsable ratio raise an :class:`Error`.
    """
    var kind = _env_get("NOVA_TRACE_SAMPLER", SAMPLER_ALWAYS)
    var ratio = 1.0
    var raw = _env_get("NOVA_TRACE_SAMPLER_ARG", "")
    if raw != "":
        var parsed = Python.evaluate("lambda s: float(s)")(PythonObject(raw))
        ratio = Float64(py=Python.float(parsed))
    return TraceSampler(kind, ratio)
