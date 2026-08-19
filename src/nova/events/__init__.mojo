"""In-process event bus for Nova.

A lightweight pub/sub system that decouples modules via named events.
Supports wildcard matching and thread-safe handler registration.

Quick start::

    from nova.events import EventBus

    var bus = EventBus()
    bus.on("user.created", py_handler)
    bus.emit("user.created", user_dict)
    bus.off("user.created", py_handler)
"""

from nova.events.types import (
    EventBus,
)
