"""Per-request Mojo-native scope: the Python-free counterpart of ``req.di``.

Why this exists
---------------

Request-scoped state in Nova lives in :attr:`~nova.core.request.NovaRequest.di`,
a Python dict.  That was convenient and it is still supported, but every
read and write of it crosses into CPython — it needs the GIL, it cannot be
reasoned about by the compiler, and on a raw pthread (the HTTP/3 reactor,
the offload lane) touching it is a segfault rather than an exception.
The offload lane already had to work around this by refusing to build a
``NovaRequest`` at all.

``req.scope`` is the same idea in Mojo: a per-request bag, typed by slot.
Nothing here reaches CPython unless you put a ``PythonObject`` in it.

Slots instead of one untyped bag
--------------------------------

Mojo has no "any value" type, so the scope keeps one dict per type —
``String``, ``Int``, ``Bool`` — plus an ``objs`` slot for the (rare,
hopefully temporary) values that genuinely are Python objects, e.g. a
database connection handed over by the DI container.  Keys are
namespaced by convention: ``"_nova_session.id"``, ``"tenant.slug"``.
The ``objs`` slot is the escape hatch — writing to it puts the request
back on the Python side of the fence, so treat it as such.

A shared handle, and why
------------------------

Handlers receive ``req`` as an *immutable* binding (``def handler(req:
NovaRequest)``), yet middleware bodies need to read what the handler
wrote after ``pipeline.next(req^)`` has moved the request away.  So the
scope is a refcounted handle over its slots: copies alias the same state,
exactly like the Python dict did.  One small allocation per request,
freed when the last copy of the request's scope goes away.

This is additive
----------------

:attr:`~nova.core.request.NovaRequest.di` keeps its current type and
behaviour (1.0 froze it); ``req.scope`` is a new field.  Which one a
feature uses is a per-feature decision — new code should prefer ``scope``
and only reach for ``di`` when the value really is a Python object.

Since 2.0 that preference is written down rather than implied: the docs
lead with ``req.scope`` (see ``docs/di.md``), and ``req.di`` is
materialized lazily, so an application that installs no DI and uses
neither sessions nor i18n never pays for either dict.
"""

from std.collections import Dict, Optional
from std.memory import ArcPointer
from std.python import PythonObject


struct _ScopeSlots(Movable):
    """The scope's storage. Lives behind an ``ArcPointer``, never copied."""

    var strs: Dict[String, String]
    var ints: Dict[String, Int]
    var bools: Dict[String, Bool]
    var objs: Dict[String, PythonObject]

    def __init__(out self):
        self.strs = Dict[String, String]()
        self.ints = Dict[String, Int]()
        self.bools = Dict[String, Bool]()
        self.objs = Dict[String, PythonObject]()


struct RequestScope(Copyable, Movable, ImplicitlyCopyable):
    """Request-scoped Mojo values: ``req.scope``.

    Reads never raise: a missing key is an empty ``Optional``.  Writes go
    through an immutable binding, so the handle is shared — a copy made
    before ``pipeline.next(req^)`` sees what the handler writes.  Copies
    are implicit and alias, exactly like the Python dict behind
    ``req.di`` did.

    Keys are plain strings; the ``_nova_`` prefix is reserved for Nova
    itself (session, i18n, …).
    """

    var _slots: ArcPointer[_ScopeSlots]

    def __init__(out self):
        self._slots = ArcPointer[_ScopeSlots](_ScopeSlots())

    # ── strings ────────────────────────────────────────────────────

    def set_string(self, key: String, value: String):
        """Write a string value."""
        self._slots[].strs[key] = value

    def get_string(self, key: String) -> Optional[String]:
        """Read a string value; empty when absent or stored in another slot."""
        try:
            return Optional(self._slots[].strs[key])
        except:
            return Optional[String]()

    def string_or(self, key: String, default: String) -> String:
        """Read a string value, falling back to ``default``."""
        var v = self.get_string(key)
        if v:
            return v.value()
        return default

    def has_string(self, key: String) -> Bool:
        """Whether a string value is stored under ``key``."""
        if self.get_string(key):
            return True
        return False

    def del_string(self, key: String):
        """Remove a string value; absent keys are not an error."""
        try:
            _ = self._slots[].strs.pop(key)
        except:
            pass

    # ── ints ───────────────────────────────────────────────────────

    def set_int(self, key: String, value: Int):
        """Write an integer value."""
        self._slots[].ints[key] = value

    def get_int(self, key: String) -> Optional[Int]:
        """Read an integer value; empty when absent."""
        try:
            return Optional(self._slots[].ints[key])
        except:
            return Optional[Int]()

    def int_or(self, key: String, default: Int) -> Int:
        """Read an integer value, falling back to ``default``."""
        var v = self.get_int(key)
        if v:
            return v.value()
        return default

    def has_int(self, key: String) -> Bool:
        """Whether an integer value is stored under ``key``."""
        if self.get_int(key):
            return True
        return False

    def del_int(self, key: String):
        """Remove an integer value; absent keys are not an error."""
        try:
            _ = self._slots[].ints.pop(key)
        except:
            pass

    # ── bools ──────────────────────────────────────────────────────

    def set_bool(self, key: String, value: Bool):
        """Write a boolean value."""
        self._slots[].bools[key] = value

    def get_bool(self, key: String) -> Optional[Bool]:
        """Read a boolean value; empty when absent."""
        try:
            return Optional(self._slots[].bools[key])
        except:
            return Optional[Bool]()

    def bool_or(self, key: String, default: Bool) -> Bool:
        """Read a boolean value, falling back to ``default``."""
        var v = self.get_bool(key)
        if v:
            return v.value()
        return default

    def has_bool(self, key: String) -> Bool:
        """Whether a boolean value is stored under ``key``."""
        if self.get_bool(key):
            return True
        return False

    def del_bool(self, key: String):
        """Remove a boolean value; absent keys are not an error."""
        try:
            _ = self._slots[].bools.pop(key)
        except:
            pass

    # ── objects (Python escape hatch) ──────────────────────────────

    def set_object(self, key: String, value: PythonObject):
        """Store a Python object.

        This is the one slot that puts the request back on the CPython
        side of the fence: reading and writing it is Python work, and the
        value needs the GIL like any other Python object.  Use it for
        values that genuinely have no Mojo shape yet (a DB connection
        from the DI container), not as a general bag.
        """
        self._slots[].objs[key] = value

    def get_object(self, key: String) -> Optional[PythonObject]:
        """Read a Python object; empty when absent."""
        try:
            return Optional(self._slots[].objs[key])
        except:
            return Optional[PythonObject]()

    def has_object(self, key: String) -> Bool:
        """Whether a Python object is stored under ``key``."""
        if self.get_object(key):
            return True
        return False

    def del_object(self, key: String):
        """Remove a Python object; absent keys are not an error."""
        try:
            _ = self._slots[].objs.pop(key)
        except:
            pass

    # ── whole-scope helpers ────────────────────────────────────────

    def has(self, key: String) -> Bool:
        """Whether *anything* is stored under ``key``, in any slot."""
        return (
            self.has_string(key)
            or self.has_int(key)
            or self.has_bool(key)
            or self.has_object(key)
        )

    def strings(self) raises -> Dict[String, String]:
        """Snapshot copy of the string slot (iteration / serialisation)."""
        var out = Dict[String, String]()
        for k in self._slots[].strs.keys():
            out[k] = self._slots[].strs[k]
        return out^

    def clear(self):
        """Drop every value, keeping the scope usable."""
        self._slots[].strs = Dict[String, String]()
        self._slots[].ints = Dict[String, Int]()
        self._slots[].bools = Dict[String, Bool]()
        self._slots[].objs = Dict[String, PythonObject]()
