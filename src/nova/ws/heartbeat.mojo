"""Server-side WebSocket keepalive policy for Nova's WS hub.

Why this exists
---------------
A WebSocket connection that dies ugly (laptop lid closed, mobile network
switched, NAT entry expired, container killed without FIN) leaves no
trace at the TCP layer beyond whatever the kernel eventually notices —
which by default can be *hours*. Until then the hub keeps the peer in
every room it joined: broadcasts are still queued for it, membership
counts are wrong, and a reconnecting client doubles up. Heartbeats are
the only practical way to notice: the server asks (RFC 6455 PING), the
peer must answer (PONG), and silence past a deadline means dead.

The transport-level work happens in flare's hub owner threads (each peer
already has one) — this module is the policy layer on top: it defines
sane values, enforces the invariants that make those values safe, and
hands out a ready ``WsHubConfig``::

    from nova.ws import WsHeartbeat, WsHub

    var hub = WsHub.bind(SocketAddr.unspecified(9002))
    hub.serve_hub(handler^, WsHeartbeat().to_hub_config())

Semantics once enabled
----------------------
- The hub owner thread queues one PING per ``interval_ms`` to each peer
  it owns; any inbound frame (a PONG included) refreshes that peer's
  liveness clock.
- A peer silent for ``timeout_ms`` is closed with status 1000 and reason
  ``"heartbeat timeout"``. The teardown runs through the normal path, so
  ``on_close`` fires and any room cleanup happens as usual.
- PONG frames are consumed by the hub and never reach ``on_message``.
  An application callback is not the place to learn that TCP is
  healthy.

Only the hub model supports this. The blocking-handler model
(``run_ws_server``) has no server-side read loop of its own to time out
against — applications that need keepalive should use ``WsHub``.
"""

from flare.ws import WsHubConfig


comptime DEFAULT_HEARTBEAT_MS: Int = 30_000
"""Default PING interval: 30 s. Below most NAT/proxy idle timeouts."""

comptime DEFAULT_HEARTBEAT_TIMEOUT_MS: Int = 90_000
"""Default silence deadline: 90 s — three missed PONGs at the default interval."""

comptime DEFAULT_HEARTBEAT_TICK_MS: Int = 20
"""Default hub poll tick. Also the granularity of the heartbeat checks."""


struct WsHeartbeat(Copyable, Movable):
    """Server-side keepalive policy: how often to PING, when to give up.

    Two independent knobs, deliberately not one:

    - ``interval_ms`` — how often each peer gets a PING. ``0`` disables
      heartbeats entirely (the pre-heartbeat behaviour).
    - ``timeout_ms`` — how long a peer may stay silent before the hub
      closes it. ``0`` disables *reaping* but keeps sending PINGs, which
      is useful behind intermediaries that merely need traffic to keep
      an idle entry alive.

    Invariants (checked here rather than in the transport, so a mistake
    surfaces at bind time with a sentence instead of at 3 a.m. with a
    wave of disconnects):

    - silence can only be judged if someone is asking → ``timeout_ms > 0``
      requires ``interval_ms > 0``;
    - one lost PONG must not cost a healthy peer its connection →
      ``timeout_ms >= 2 * interval_ms`` when reaping is on.
    """

    var interval_ms: Int
    var timeout_ms: Int

    def __init__(
        out self,
        interval_ms: Int = DEFAULT_HEARTBEAT_MS,
        timeout_ms: Int = DEFAULT_HEARTBEAT_TIMEOUT_MS,
    ) raises:
        """Build a policy, validating the invariants above.

        Args:
            interval_ms: PING period in ms (``0`` = no heartbeat).
            timeout_ms: Silence deadline in ms (``0`` = no reaping).

        Raises:
            Error: if the two values contradict each other.
        """
        if interval_ms < 0:
            raise Error("WsHeartbeat: interval_ms must be >= 0 (0 = off)")
        if timeout_ms < 0:
            raise Error("WsHeartbeat: timeout_ms must be >= 0 (0 = off)")
        if timeout_ms > 0 and interval_ms <= 0:
            raise Error(
                "WsHeartbeat: timeout_ms requires interval_ms > 0 — silence"
                " can only be judged if the server is asking"
            )
        if timeout_ms > 0 and timeout_ms < 2 * interval_ms:
            raise Error(
                "WsHeartbeat: timeout_ms must be >= 2 * interval_ms — one"
                " lost PONG must not evict a healthy peer"
            )
        self.interval_ms = interval_ms
        self.timeout_ms = timeout_ms

    def enabled(self) -> Bool:
        """Whether PINGs are sent at all."""
        return self.interval_ms > 0

    def reaping(self) -> Bool:
        """Whether silent peers are closed."""
        return self.timeout_ms > 0

    def missed_pongs(self) -> Int:
        """Roughly how many unanswered PINGs a peer may survive.

        Returns 0 when there is nothing to count — either heartbeats are
        off, or nothing is ever reaped.
        """
        if self.interval_ms <= 0 or self.timeout_ms <= 0:
            return 0
        return self.timeout_ms // self.interval_ms

    def to_hub_config(
        self,
        max_connections: Int = 1024,
        queue_cap: Int = 4096,
        poll_tick_ms: Int = DEFAULT_HEARTBEAT_TICK_MS,
    ) raises -> WsHubConfig:
        """Materialise this policy as a ``WsHubConfig`` for ``serve_hub``.

        The three hub defaults mirror flare's own; they are parameters
        here so an application can size them without dropping back to
        raw ``WsHubConfig``.

        ``poll_tick_ms`` is silently clamped when it could hide a
        deadline: the owner thread can only enforce what it observes, and
        it wakes on its poll tick — so the tick is brought down to the
        heartbeat interval (and to flare's documented 1000 ms ceiling)
        rather than left coarser than the thing being timed.

        Args:
            max_connections: Peer capacity (flare default 1024).
            queue_cap: Frames buffered per peer (flare default 4096).
            poll_tick_ms: Owner-thread poll timeout (flare default 20).

        Returns:
            A hub config carrying this policy.
        """
        var tick = poll_tick_ms
        if tick > 1000:
            tick = 1000  # flare's documented ceiling
        if self.interval_ms > 0 and tick > self.interval_ms:
            tick = self.interval_ms
        return WsHubConfig(
            max_connections=max_connections,
            queue_cap=queue_cap,
            poll_tick_ms=tick,
            heartbeat_ms=self.interval_ms,
            heartbeat_timeout_ms=self.timeout_ms,
        )
