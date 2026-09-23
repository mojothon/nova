"""Event buses for Nova.

``EventBus`` is the in-process pub/sub bus.  For multi-worker fan-out
there are two transports to choose from, picked on what you already run:
``CrossProcessBus`` speaks UDP multicast (no infrastructure, but it stops
at the host) and ``RedisBus`` speaks Redis Pub/Sub (reaches every host,
needs Redis).  Both take the same handler contract, so switching is one
line; both are at-most-once.

Quick start::

    from nova.events import EventBus, CrossProcessBus

    var bus = EventBus()
    bus.on("user.created", py_handler)
    bus.emit("user.created", user_dict)
    bus.off("user.created", py_handler)

    # Cross-worker fan-out (multi-worker mode):
    var xbus = CrossProcessBus(port=47357)
    xbus.on("user.created", py_handler)
    xbus.start()
    xbus.publish("user.created", user_dict)  # delivered on every worker
    xbus.stop()
"""

from nova.events.types import (
    EventBus,
)
from nova.events.bus import (
    CrossProcessBus,
)
from nova.events.redis_bus import (
    RedisBus,
)
