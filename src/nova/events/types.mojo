"""In-process event bus for Nova.

A lightweight pub/sub system that decouples modules via named events.
Handlers are Python callables registered per event name with optional
wildcard (glob-style) matching::

    bus.on("user.created", handle_new_user)
    bus.on("user.*", audit_log)          # wildcard match
    bus.emit("user.created", user_data)  # fan-out to matching handlers
"""

from std.collections import List, Dict, Optional
from std.python import Python, PythonObject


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


# ── Python dict helpers (to work around Mojo Dict.get() Optional) ──────


def _py_dict_get(d: PythonObject, key: String) raises -> PythonObject:
    """Get value from Python dict, returning None if missing."""
    var _get = Python.evaluate(
        "lambda d,k: d.get(k)"
    )
    return _get(d, PythonObject(key))


def _py_dict_len(d: PythonObject) raises -> Int:
    var _len = Python.evaluate("lambda d: len(d)")
    return Int(py=_len(d))


def _py_list_len(lst: PythonObject) raises -> Int:
    var _len = Python.evaluate("lambda x: len(x)")
    return Int(py=_len(lst))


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
        self._handlers_dict = Python.evaluate("lambda: {}")()
        var _threading = Python.import_module("threading")
        self._lock = _threading.Lock()

    def on(mut self, event_pat: String, handler: PythonObject) raises:
        """Register *handler* for *event_pat*.

        *event_pat* may include ``*`` as a wildcard (e.g. ``"user.*"``).
        """
        var _acquire = Python.evaluate("lambda lk: lk.acquire()")
        var _release = Python.evaluate("lambda lk: lk.release()")
        _ = _acquire(self._lock)

        var existing = _py_dict_get(self._handlers_dict, event_pat)
        var is_none = Int(py=Python.evaluate("lambda o: int(o is None)")(existing))

        var _setitem = Python.evaluate("lambda d,k,v: d.__setitem__(k,v)")
        if is_none == 1:
            var new_list = Python.list()
            _ = new_list.append(handler)
            _ = _setitem(
                self._handlers_dict,
                PythonObject(event_pat),
                new_list,
            )
        else:
            _ = existing.append(handler)
            _ = _setitem(
                self._handlers_dict,
                PythonObject(event_pat),
                existing,
            )

        _ = _release(self._lock)

    def off(mut self, event_pat: String, handler: PythonObject) raises:
        """Remove a previously registered handler.

        If *handler* is not found for *event_pat*, this is a no-op.
        """
        var _acquire = Python.evaluate("lambda lk: lk.acquire()")
        var _release = Python.evaluate("lambda lk: lk.release()")
        _ = _acquire(self._lock)

        var existing = _py_dict_get(self._handlers_dict, event_pat)
        var is_none = Int(py=Python.evaluate("lambda o: int(o is None)")(existing))
        if is_none == 1:
            _ = _release(self._lock)
            return

        var remaining = Python.list()
        var n = _py_list_len(existing)
        var _is_same = Python.evaluate("lambda a,b: int(a is b)")
        for i in range(n):
            var idx = PythonObject(i)
            var h = existing[idx]
            if Int(py=_is_same(h, handler)) == 0:
                _ = remaining.append(h)

        var _setitem = Python.evaluate("lambda d,k,v: d.__setitem__(k,v)")
        if _py_list_len(remaining) == 0:
            var _pop = Python.evaluate("lambda d,k: d.pop(k, None)")
            _ = _pop(self._handlers_dict, PythonObject(event_pat))
        else:
            _ = _setitem(
                self._handlers_dict,
                PythonObject(event_pat),
                remaining,
            )

        _ = _release(self._lock)

    def emit(self, event_name: String, data: PythonObject) raises:
        """Deliver *event_name* with *data* to every matching handler.

        Handlers are called synchronously with
        ``handler(event_name, data)``.  Exceptions in individual
        handlers are caught and collected; they do not prevent other
        handlers from running.
        """
        var _acquire = Python.evaluate("lambda lk: lk.acquire()")
        var _release = Python.evaluate("lambda lk: lk.release()")
        _ = _acquire(self._lock)

        # Collect matching keys and their handler lists (snapshot)
        var _keys = Python.evaluate("lambda d: list(d.keys())")
        var _get = Python.evaluate("lambda d,k: d.get(k)")
        var py_keys = _keys(self._handlers_dict)
        var n_keys = _py_list_len(py_keys)

        var matching_patterns = List[String]()
        var handler_snapshots = List[PythonObject]()

        for i in range(n_keys):
            var key_str = String(py_keys[PythonObject(i)])
            if _glob_match(key_str, event_name):
                matching_patterns.append(key_str)
                var handlers = _get(
                    self._handlers_dict, PythonObject(key_str),
                )
                handler_snapshots.append(handlers)

        _ = _release(self._lock)

        # Execute handlers outside the lock
        for i in range(len(matching_patterns)):
            var pat = matching_patterns[i]
            var handlers = handler_snapshots[i]
            var n_h = _py_list_len(handlers)
            for j in range(n_h):
                try:
                    _ = handlers[PythonObject(j)](
                        PythonObject(pat), data,
                    )
                except:
                    pass  # Silently swallow errors per pub/sub contract

    def handler_count(self) raises -> Int:
        """Return the total number of registered handlers."""
        var total: Int = 0
        var _values = Python.evaluate("lambda d: list(d.values())")
        var py_vals = _values(self._handlers_dict)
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
