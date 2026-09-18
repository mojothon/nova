"""Mojo metrics registry: the state behind ``nova.observability.metrics``.

History is the point of this file.  The store used to be a Python dict
parked on ``sys._nova_metrics``, reached through lambdas cached on ``sys``
(``_nova_m_obs_fast`` and friends): ~6 Python bridge calls per request with
a warm cache, ~68 without, and none of it could run on a thread that does
not own the GIL.

It is now a Mojo cell.  Two facts shape it:

* **Metrics are process-wide.**  Handlers, the agent engine and every
  mounted :class:`~nova.observability.metrics.MetricsMiddleware` accumulate
  into the same counters, so there is exactly one registry per process.
  Mojo has no module-level mutable variable, so the cell's *address* is
  anchored on ``sys``: read once per ``install()`` and once per direct
  ``metrics_*`` call, never per request.
* **The request path carries the address.**  ``install()`` bakes it into
  :class:`~nova.middlewares.configs.MetricsConfig` (as opaque bytes, since
  ``configs.mojo`` imports no nova module), which is what makes a request
  through the middleware Python-free.

The cell is never freed — like the ``sys`` slot before it, it lives as long
as the process.
"""

from std.collections import Dict, List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from std.python import Python, PythonObject


comptime _ADDR_SLOT = "_nova_metrics_registry"
"""Name of the ``sys`` attribute holding the registry cell's address."""


# ── text → number ───────────────────────────────────────────────────────


def parse_decimal(text: String) -> Float64:
    """Parse a Prometheus-style decimal: ``0.005``, ``1e3``, ``-0.5``.

    Bucket boundaries arrive as text (they go back out verbatim in the
    exposition format), so this exists rather than Python's ``float()``:
    registering a histogram should not be the reason a process reaches for
    CPython.  Anything it cannot read is read as ``0.0``.
    """
    var b = text.as_bytes()
    var n = len(b)
    var i = 0
    var sign = 1.0
    if n > 0 and (b[0] == 43 or b[0] == 45):
        if b[0] == 45:
            sign = -1.0
        i = 1

    var int_part = 0.0
    while i < n and b[i] >= 48 and b[i] <= 57:
        int_part = int_part * 10.0 + Float64(Int(b[i]) - 48)
        i += 1

    var frac = 0.0
    var scale = 1.0
    if i < n and b[i] == 46:
        i += 1
        while i < n and b[i] >= 48 and b[i] <= 57:
            frac = frac * 10.0 + Float64(Int(b[i]) - 48)
            scale = scale * 10.0
            i += 1

    var exp = 0
    if i < n and (b[i] == 101 or b[i] == 69):
        i += 1
        var exp_sign = 1
        if i < n and (b[i] == 43 or b[i] == 45):
            if b[i] == 45:
                exp_sign = -1
            i += 1
        var exp_val = 0
        while i < n and b[i] >= 48 and b[i] <= 57:
            exp_val = exp_val * 10 + Int(b[i]) - 48
            i += 1
        exp = exp_sign * exp_val

    var out = sign * (int_part + frac / scale)
    while exp > 0:
        out = out * 10.0
        exp -= 1
    while exp < 0:
        out = out / 10.0
        exp += 1
    return out


# ── one metric ──────────────────────────────────────────────────────────


struct MetricEntry(Movable):
    """One named metric: its kind, its HELP text and its numbers.

    Every kind keeps all the fields — a metric can be written through
    several APIs (``metrics_inc`` on a histogram, say) and the exposition
    format only ever renders the fields its type asks for.
    """

    var type_name: String
    var help: String
    var value: Float64
    var whole: Bool
    """True while *value* has only ever been integral — see :meth:`render`."""

    var buckets: List[String]
    """Bucket boundaries **as text**, echoed verbatim into ``le="…"``."""

    var bounds: List[Float64]
    """The same boundaries parsed: histograms compare against these."""

    var counts: List[Int]
    """One slot per finite bucket plus the trailing ``+Inf`` slot."""

    var count: Int
    var sum: Float64

    def __init__(out self, type_name: String, help: String):
        self.type_name = type_name
        self.help = help
        self.value = 0.0
        self.whole = True
        self.buckets = List[String]()
        self.bounds = List[Float64]()
        self.counts = List[Int]()
        self.count = 0
        self.sum = 0.0

    def set_buckets(mut self, var buckets: List[String]):
        """Install the boundaries, allocating one count slot each (+``+Inf``).

        Re-registering a histogram resets its counts, which is what
        ``metrics_histogram`` did before this registry existed.
        """
        self.buckets = buckets^
        self.bounds = List[Float64]()
        for i in range(len(self.buckets)):
            self.bounds.append(parse_decimal(self.buckets[i]))
        self.counts = List[Int]()
        for _ in range(len(self.bounds) + 1):
            self.counts.append(0)


# ── the registry ────────────────────────────────────────────────────────


struct MetricsRegistry(Movable):
    """The process-wide counter store.

    ``order`` is kept separately because the store it replaces was a Python
    dict, which preserves insertion order, and the exposition format has no
    ordering requirement — but a stable one is friendlier to diff and to
    anyone reading ``/metrics`` by eye.
    """

    var order: List[String]
    var entries: List[MetricEntry]
    var index: Dict[String, Int]

    def __init__(out self):
        self.order = List[String]()
        self.entries = List[MetricEntry]()
        self.index = Dict[String, Int]()

    # ── lookup / registration ──────────────────────────────────────

    def has(self, name: String) -> Bool:
        """Whether *name* is registered."""
        try:
            _ = self.index[name]
            return True
        except:
            return False

    def slot(mut self, name: String, type_name: String, help: String) raises -> Int:
        """Index of *name*, creating it with *type_name*/*help* when absent.

        The existing entry wins: re-incrementing something registered as a
        histogram keeps it a histogram, exactly as ``_entry`` did.
        """
        if self.has(name):
            return self.index[name]
        self.entries.append(MetricEntry(type_name, help))
        var i = len(self.entries) - 1
        self.index[name] = i
        self.order.append(name)
        return i

    def set_buckets(mut self, name: String, var buckets: List[String], help: String = "") raises:
        """(Re)install *name*'s boundaries, clearing its counts.

        Called by ``metrics_histogram``: a histogram re-registered with new
        boundaries starts counting from zero again, as it always did.
        """
        var i = self.slot(name, "histogram", help)
        self.entries[i].set_buckets(buckets^)

    # ── updates ────────────────────────────────────────────────────

    def inc(mut self, name: String, delta: Int, type_name: String = "counter", help: String = "") raises:
        """Add *delta* to *name*, creating it as *type_name* if needed."""
        var i = self.slot(name, type_name, help)
        self.entries[i].value = self.entries[i].value + Float64(delta)

    def assign(mut self, name: String, value: Float64, type_name: String = "gauge", help: String = "") raises:
        """Set *name* to *value* (its rendered value becomes fractional)."""
        var i = self.slot(name, type_name, help)
        self.entries[i].value = value
        self.entries[i].whole = False

    def gauge_add(mut self, name: String, delta: Float64, type_name: String = "gauge", help: String = "") raises:
        """Move *name* by *delta*."""
        var i = self.slot(name, type_name, help)
        self.entries[i].value = self.entries[i].value + delta
        self.entries[i].whole = False

    def observe(mut self, name: String, value: Float64, help: String = "") raises:
        """Record *value* in a histogram: sum, count and every bucket it falls into.

        Buckets count when ``value <= bound`` (``le`` is "less than or equal
        to"), and the trailing ``+Inf`` slot always counts.  A histogram that
        was never registered has no boundaries, so it gets one slot — the
        ``+Inf`` one — instead of nothing at all.
        """
        var i = self.slot(name, "histogram", help)
        self.entries[i].sum = self.entries[i].sum + value
        self.entries[i].count = self.entries[i].count + 1
        if len(self.entries[i].counts) == 0:
            self.entries[i].counts.append(0)
        var last = len(self.entries[i].counts) - 1
        self.entries[i].counts[last] = self.entries[i].counts[last] + 1
        for j in range(len(self.entries[i].bounds)):
            if value <= self.entries[i].bounds[j]:
                self.entries[i].counts[j] = self.entries[i].counts[j] + 1

    def reset(mut self):
        """Drop every metric (tests do this between cases)."""
        self.order = List[String]()
        self.entries = List[MetricEntry]()
        self.index = Dict[String, Int]()

    # ── export ─────────────────────────────────────────────────────

    def render(self) raises -> String:
        """Render every metric in Prometheus text exposition format."""
        var out = String("")
        for i in range(len(self.order)):
            var name = self.order[i]
            if not self.has(name):
                continue
            var idx = self.index[name]
            out += "# HELP " + name + " " + self.entries[idx].help + "\n"
            out += "# TYPE " + name + " " + self.entries[idx].type_name + "\n"

            if self.entries[idx].type_name == "histogram":
                for j in range(len(self.entries[idx].buckets)):
                    out += (
                        name
                        + "_bucket{le=\""
                        + self.entries[idx].buckets[j]
                        + "\"} "
                        + String(self.entries[idx].counts[j])
                        + "\n"
                    )
                var n_counts = len(self.entries[idx].counts)
                var inf = "0"
                if n_counts > 0:
                    inf = String(self.entries[idx].counts[n_counts - 1])
                out += name + "_bucket{le=\"+Inf\"} " + inf + "\n"
                out += name + "_sum " + String(self.entries[idx].sum) + "\n"
                out += name + "_count " + String(self.entries[idx].count) + "\n"
            elif self.entries[idx].whole:
                # Counters are integral: Python printed ``4``, not ``4.0``.
                out += name + " " + String(Int(self.entries[idx].value)) + "\n"
            else:
                out += name + " " + String(self.entries[idx].value) + "\n"
        return out^


# ── where the cell lives ────────────────────────────────────────────────


def registry_alloc() -> Pointer[MetricsRegistry, MutUntrackedOrigin]:
    """Heap cell holding a fresh registry (never freed: process lifetime)."""
    var cell = unsafe_alloc[MetricsRegistry](1)
    cell.unsafe_write(MetricsRegistry())
    return cell


def registry_raw(
    cell: Pointer[MetricsRegistry, MutUntrackedOrigin],
) -> Pointer[UInt8, MutUntrackedOrigin]:
    """Opaque handle for ``MetricsConfig.reg``.

    ``configs.mojo`` imports no nova module, so the handle travels as raw
    bytes and :func:`registry_from_config` reinterprets it.
    """
    return cell.unsafe_bitcast[UInt8]()


def registry_from_config(
    raw: Pointer[UInt8, MutUntrackedOrigin],
) -> Pointer[MetricsRegistry, MutUntrackedOrigin]:
    """Typed pointer back out of a ``MetricsConfig.reg`` handle."""
    return raw.unsafe_bitcast[MetricsRegistry]()


def registry_global() raises -> Pointer[MetricsRegistry, MutUntrackedOrigin]:
    """The process-wide registry.

    One cell per process, found through its address on ``sys``.  This is the
    **only** place in the metrics path that touches Python, and it is never
    on the request path: ``MetricsMiddleware.install`` resolves it once and
    carries the address in its own config.
    """
    var slot = String(_ADDR_SLOT)
    var sys = Python.import_module("sys")
    var have = Python.evaluate("lambda s, n: int(hasattr(s, n))")(
        sys, PythonObject(slot)
    )
    if Int(py=have) == 0:
        var cell = registry_alloc()
        _ = Python.evaluate("lambda s, n, v: setattr(s, n, v)")(
            sys, PythonObject(slot), Python.int(Int(cell))
        )
        return cell
    var address = Python.evaluate("lambda s, n: getattr(s, n)")(sys, PythonObject(slot))
    return Pointer[MetricsRegistry, MutUntrackedOrigin](
        unsafe_from_address=Int(py=address)
    )
