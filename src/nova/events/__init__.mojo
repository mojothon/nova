"""Event buses for Nova.

``EventBus`` is the in-process pub/sub bus; ``CrossProcessBus`` fans
events out across Nova workers over a UDP-multicast channel.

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
