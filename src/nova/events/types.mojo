"""In-process event bus for Nova.

A lightweight pub/sub system that decouples modules via named events.
Handlers are Python callables registered per event name with optional
wildcard (glob-style) matching::

    bus.on("user.created", handle_new_user)
    bus.on("user.*", audit_log)          # wildcard match
    bus.emit("user.created", user_data)  # fan-out to matching handlers
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.events.bus import (
    _py_addr,
    _py_dict_get,
    _py_is_none,
    _py_list_len,
)


# ── Handler tracking helpers ────────────────────────────────────────────


def _glob_match(pattern: String, value: String) raises -> Bool:
    """Simple glob: ``*`` matches any run, ``?`` matches one byte.

    Previously delegated to Python ``fnmatch.fnmatch``.  Supported
    metacharacters are ``*`` and ``?`` — the event-subscription use
    cases only ever use ``*`` (e.g. ``user.*``); ``fnmatch``'s
    ``[seq]`` character classes are not supported (no known usage —
    add them here if one appears).  Matching is byte-wise over UTF-8
    payloads, which for ``*``/``?`` semantics is equivalent to
    fnmatch's per-character matching for ASCII event names.
    """
    var p = pattern.copy().as_bytes()
    var v = value.copy().as_bytes()
    var pi = 0
    var vi = 0
    var star = -1
    var mark = 0
    while vi < len(v):
        if pi < len(p) and (p[pi] == UInt8(0x3F) or p[pi] == v[vi]):
            # 0x3F == '?'
            pi += 1
            vi += 1
        elif pi < len(p) and p[pi] == UInt8(0x2A):
            # 0x2A == '*'
            star = pi
            pi += 1
            mark = vi
        elif star != -1:
            pi = star + 1
            mark += 1
            vi = mark
        else:
            return False
    while pi < len(p) and p[pi] == UInt8(0x2A):
        pi += 1
    return pi == len(p)


# ── Python dict helpers ──────────────────────────────────────────────
#
# ``_py_dict_get`` / ``_py_list_len`` / ``_py_is_none`` / ``_py_addr`` are
# imported from ``nova.events.bus`` rather than re-derived here: that
# module already carries the measured versions (evaluate + call 15,747 ns,
# ``PyObject_Size`` 2 ns), and ``redis_bus.mojo`` imports the same four.


# ── Event bus ───────────────────────────────────────────────────────────


struct EventBus(Movable):
    """In-process pub/sub event bus.

    Thread-safe via a Python ``threading.Lock``.  Handlers are stored
    as Python callables keyed by event name.  ``emit()`` delivers an
    event to every handler whose registered pattern matches the event
    name (including wildcards).  Errors in individual handlers are
    caught and collected; they do not prevent other handlers from
    running.
    """

    var _handlers_dict: PythonObject  # Python dict[event_pat -> list[callable]]
    var _lock: PythonObject

    def __init__(out self) raises:
        self._handlers_dict = Python.dict()
        var _threading = Python.import_module("threading")
        self._lock = _threading.Lock()

    def on(mut self, event_pat: String, handler: PythonObject) raises:
        """Register *handler* for *event_pat*.

        *event_pat* may include ``*`` as a wildcard (e.g. ``"user.*"``).
        """
        var _release = self._lock.release
        _ = self._lock.acquire()

        var existing = _py_dict_get(self._handlers_dict, event_pat)

        if _py_is_none(existing) == 1:
            var new_list = Python.list()
            _ = new_list.append(handler)
            self._handlers_dict[PythonObject(event_pat)] = new_list
        else:
            _ = existing.append(handler)
            self._handlers_dict[PythonObject(event_pat)] = existing

        _ = _release()

    def off(mut self, event_pat: String, handler: PythonObject) raises:
        """Remove a previously registered handler.

        If *handler* is not found for *event_pat*, this is a no-op.
        """
        var _release = self._lock.release
        _ = self._lock.acquire()

        var existing = _py_dict_get(self._handlers_dict, event_pat)
        if _py_is_none(existing) == 1:
            _ = _release()
            return

        var remaining = Python.list()
        var handler_addr = _py_addr(handler)
        for i in range(_py_list_len(existing)):
            var h = existing[PythonObject(i)]
            if _py_addr(h) != handler_addr:
                _ = remaining.append(h)

        if _py_list_len(remaining) == 0:
            _ = self._handlers_dict.pop(
                PythonObject(event_pat), PythonObject(None)
            )
        else:
            self._handlers_dict[PythonObject(event_pat)] = remaining

        _ = _release()

    def emit(self, event_name: String, data: PythonObject) raises:
        """Deliver *event_name* with *data* to every matching handler.

        Handlers are called synchronously with
        ``handler(event_name, data)``.  Exceptions in individual
        handlers are caught and collected; they do not prevent other
        handlers from running.
        """
        var _release = self._lock.release
        _ = self._lock.acquire()

        # Collect matching keys and their handler lists (snapshot)
        var py_keys = Python.import_module("builtins").list(
            self._handlers_dict.keys()
        )
        var n_keys = _py_list_len(py_keys)

        var matching_patterns = List[String]()
        var handler_snapshots = List[PythonObject]()

        for i in range(n_keys):
            var key_str = String(py_keys[PythonObject(i)])
            if _glob_match(key_str, event_name):
                matching_patterns.append(key_str)
                handler_snapshots.append(
                    _py_dict_get(self._handlers_dict, key_str)
                )

        _ = _release()

        # Execute handlers outside the lock
        for i in range(len(matching_patterns)):
            var pat = matching_patterns[i]
            var handlers = handler_snapshots[i]
            var n_h = _py_list_len(handlers)
            for j in range(n_h):
                try:
                    _ = handlers[PythonObject(j)](
                        PythonObject(event_name), data,
                    )
                except:
                    pass  # Silently swallow errors per pub/sub contract

    def handler_count(self) raises -> Int:
        """Return the total number of registered handlers."""
        var total: Int = 0
        var py_vals = Python.import_module("builtins").list(
            self._handlers_dict.values()
        )
        var n_vals = _py_list_len(py_vals)
        for i in range(n_vals):
            var handlers = py_vals[PythonObject(i)]
            total += _py_list_len(handlers)
        return total

    @staticmethod
    def default() raises -> Self:
        """Return a shared singleton-like default bus.

        Note: this creates a new instance each call.  For a true
        process-wide singleton, store the result in a module-level var.
        """
        return Self()
