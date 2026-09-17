"""Nova HTTP public surface — client auth.

Forwarded from ``flare.http.auth``.  ``nova.http`` is the single
window onto Flare's HTTP stack; application code should never import
``flare.http`` directly.

The abstraction is the :class:`Auth` trait: anything with

    def apply(self, mut headers: HeaderMap) raises

can be handed to :meth:`nova.http.client.ClientConfig.apply_auth`, and
the credentials get applied **once** at config time instead of being
re-set on every request by hand.

Shipped implementations:

* :class:`BearerAuth` / :class:`BasicAuth` — the ``Authorization``
  header (from Flare).
* :class:`ApiKeyAuth` — a credential in a header of its own, which is
  what a lot of APIs actually use (Anthropic's ``x-api-key``,
  Azure's ``api-key``, Google's ``x-goog-api-key``).
"""

from flare.http.auth import Auth, BasicAuth, BearerAuth

from nova.http.headers import HeaderMap


struct ApiKeyAuth(Auth, Copyable, Movable, ImplicitlyCopyable):
    """A credential carried in its own header, not ``Authorization``.

    ``BearerAuth`` and ``BasicAuth`` both dress up the ``Authorization``
    header; plenty of endpoints want the key somewhere else, and before
    this existed every provider re-set that header by hand on every
    request.

    An empty ``value`` sets nothing — "no key configured" then behaves
    like no auth at all, which is what local servers (Ollama, vLLM)
    expect.
    """

    var header_name: String
    """Header to write, e.g. ``x-api-key``."""
    var value: String
    """Credential value; empty means "send nothing"."""

    def __init__(
        out self, header_name: String = "X-API-Key", value: String = ""
    ):
        self.header_name = header_name
        self.value = value

    def apply(self, mut headers: HeaderMap) raises:
        """Put the credential on ``headers`` (no-op when unset)."""
        if self.header_name != "" and self.value != "":
            headers.set(self.header_name, self.value)
