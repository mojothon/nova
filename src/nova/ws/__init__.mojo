"""Nova WebSocket layer — ergonomic wrappers over Flare's ``flare.ws``.

Flare provides a full RFC 6455 WebSocket implementation (text/binary
frames, ping/pong, masking, close handshake, multi-worker support,
TLS, HTTP/2 WS, per-message-deflate) plus, since flare 0.2, a
concurrent event-driven server hub:

- ``WsHub`` / ``WsHubConfig`` — bind and serve; each peer runs on its
  own owner thread with a thread-safe outbound queue.
- ``WsHubHandler`` — event-driven handler trait: ``on_open`` /
  ``on_message`` / ``on_close``, serialised across peers.
- ``WsHubRef`` — thread-safe handle to push frames / close peers from
  any thread.

Nova adds convenience entry points:
- ``run_ws_server(handler, addr)`` — single-threaded WS server
  (blocking-handler model, flare ``WsServer``).
- ``run_ws_server_multicore(handler, addr, n)`` — multi-worker.
- ``WsRoom`` — event-driven rooms over the hub: membership by
  ``peer_id``, push-based broadcasts (no drain protocol), automatic
  prune on ``on_close``. Rooms are callback-bound (pure Mojo — hub
  callbacks run on flare threads, where the Python runtime is
  unavailable); cross-thread pushes use the thread-safe ``WsHubRef``.
  **Rooms are per-process**: ``broadcast`` reaches only the peers
  whose connections the kernel handed to this process, so under
  ``--workers N`` a room is N partial rooms. Fan out with
  ``nova.events.CrossProcessBus`` (at-most-once), Redis/NATS, or keep
  WS on a single process — see ``docs/worker.md``.

- ``WsHeartbeat`` — server-side keepalive policy (sane defaults +
  invariant checks) for the hub: how often to PING each peer, how long
  silence may last before the hub closes it. Without it a dead peer is
  only noticed when the kernel finally times the socket out. See
  ``nova/ws/heartbeat.mojo`` for the semantics.

And re-exports all Flare WS types for single-import convenience.

Example — hub-based room echo (event-driven):

    from nova.ws import (
        WsRoom, WsHub, WsHubConfig, WsHubHandler, WsHubRef,
        WsFrame, WsOpcode, WsCloseCode,
    )
    from flare.net import SocketAddr

    struct ChatHub(WsHubHandler):
        var room: WsRoom

        def __init__(out self, var room: WsRoom):
            self.room = room^

        def on_open(mut self, hub: WsHubRef, peer_id: Int) raises:
            self.room.join(hub, peer_id)

        def on_message(
            mut self, hub: WsHubRef, peer_id: Int, frame: WsFrame
        ) raises:
            if frame.opcode == WsOpcode.TEXT:
                self.room.broadcast(frame.text_payload())

        def on_close(mut self, hub: WsHubRef, peer_id: Int) raises:
            self.room.leave(peer_id)

    def main() raises:
        var hub = WsHub.bind(SocketAddr.unspecified(9002))
        var handler = ChatHub(WsRoom("lobby"))
        hub.serve_hub(handler^, WsHubConfig())

Example — same room, but dead peers get reaped:

    from nova.ws import WsHeartbeat

    var cfg = WsHeartbeat(
        interval_ms=15_000, timeout_ms=45_000
    ).to_hub_config()
    hub.serve_hub(handler^, cfg^)

Re-exports from ``flare.ws``:
    ``WsConnection``, ``WsFrame``, ``WsOpcode``, ``WsCloseCode``,
    ``WsServer``, ``WsHandler``, ``WsClient``, ``WsMessage``,
    ``WsHandshakeError``, ``WsProtocolError``, ``WsHub``,
    ``WsHubConfig``, ``WsHubHandler``, ``WsHubRef``.
"""

from flare.ws import (
    WsConnection,
    WsFrame,
    WsOpcode,
    WsCloseCode,
    WsServer,
    WsHandler,
    WsClient,
    WsMessage,
    WsHandshakeError,
    WsProtocolError,
    WsHub,
    WsHubConfig,
    WsHubHandler,
    WsHubRef,
)

from .app import (
    run_ws_server,
    run_ws_server_multicore,
)

from .heartbeat import (
    DEFAULT_HEARTBEAT_MS,
    DEFAULT_HEARTBEAT_TIMEOUT_MS,
    DEFAULT_HEARTBEAT_TICK_MS,
    WsHeartbeat,
)

from .room import (
    WsRoom,
)

from .bus import (
    DEFAULT_ROOM_CHANNEL,
    WsRoomBus,
)
