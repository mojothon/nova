"""API versioning — multi-strategy version management for Nova routers.

Supports three versioning strategies common in REST APIs:

- **Path-based** (``Strategy.Path``): ``/api/v1/resource``, ``/api/v2/resource``
- **Header-based** (``Strategy.Header``): ``Accept: application/vnd.nova.v2+json``
- **Query-based** (``Strategy.Query``): ``/api/resource?api_version=2``

The ``VersionedGroup`` struct provides a ``RouterGroup``-like API that
automatically prefixes path-based versioning or injects version middleware
for header/query-based strategies.

Usage::

    from nova.routing.versioning import VersionedGroup, Strategy

    # Path-based: routes auto-prefixed with /api/v1/
    var v1 = VersionedGroup.path("/api/v1")

    # Header-based: routes use Accept header negotiation
    var v1_hdr = VersionedGroup.header("/api", version="v1")

    # Query-based: routes use ?api_version=1 parameter
    var v1_qry = VersionedGroup.query("/api", version="1")
"""

from nova.http import Response
from std.collections import List, Dict
from std.python import Python, PythonObject
from json.prelude import Value, dumps, loads
from nova.core.request import NovaRequest
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline


# ── Strategy enum ───────────────────────────────────────────────────────


struct Strategy(Movable, Copyable):
    """Versioning strategy identifier."""
    var value: String  # "path" | "header" | "query"

    def __init__(out self, value: String):
        self.value = value

    @staticmethod
    def Path() raises -> Self:
        return Self("path")

    @staticmethod
    def Header() raises -> Self:
        return Self("header")

    @staticmethod
    def Query() raises -> Self:
        return Self("query")


struct VersionedRouteRecord(Movable, Copyable):
    """Deferred route registration record with version info."""
    var method: String
    var path: String
    var handler: def(NovaRequest) raises thin -> Response
    var version: String

    def __init__(
        out self,
        method: String,
        path: String,
        handler: def(NovaRequest) raises thin -> Response,
        version: String,
    ):
        self.method = method
        self.path = path
        self.handler = handler
        self.version = version


# ── Versioned Group ─────────────────────────────────────────────────────


struct VersionedGroup(Movable):
    """Route group with automatic version prefix injection.

    For path-based versioning, the prefix is prepended to each route.
    For header/query-based versioning, version middleware is attached.

    Example::

        var v1 = VersionedGroup.path("/api/v1")
        v1.get("/users", list_users)
        app.include(v1)  # Registers GET /api/v1/users
    """

    var prefix: String
    var version: String
    var strategy: Strategy
    var routes: List[VersionedRouteRecord]

    def __init__(
        out self,
        prefix: String,
        version: String,
        strategy: Strategy,
    ):
        self.prefix = prefix
        self.version = version
        self.strategy = strategy.copy()
        self.routes = List[VersionedRouteRecord]()

    @staticmethod
    def path(prefix: String) raises -> Self:
        """Create path-based versioned group.

        ``prefix`` should include the version, e.g. ``/api/v1``.
        """
        var version = ""
        # Extract version from prefix: "/api/v1" → "v1"
        var parts = prefix.split("/")
        for i in range(len(parts)):
            var p = String(parts[i])
            if p != "":
                version = p
        return Self(prefix, version, Strategy.Path())

    @staticmethod
    def header(prefix: String, version: String = "v1") raises -> Self:
        """Create header-based versioned group.

        Routes are registered under *prefix* without version in path.
        A version-checking middleware is attached that reads
        ``Accept: application/vnd.nova.{version}+json``.
        """
        return Self(prefix, version, Strategy.Header())

    @staticmethod
    def query(prefix: String, version: String = "1") raises -> Self:
        """Create query-based versioned group.

        Routes are registered under *prefix* without version in path.
        A version-checking middleware is attached that reads
        ``?api_version={version}``.
        """
        return Self(prefix, version, Strategy.Query())

    def get(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("GET", path, handler, self.version),
        )

    def post(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("POST", path, handler, self.version),
        )

    def put(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("PUT", path, handler, self.version),
        )

    def delete(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("DELETE", path, handler, self.version),
        )

    def patch(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("PATCH", path, handler, self.version),
        )

    def options(
        mut self, path: String, handler: def(NovaRequest) raises thin -> Response,
    ):
        self.routes.append(
            VersionedRouteRecord("OPTIONS", path, handler, self.version),
        )

    def resolve_prefix(self, strategy: Strategy) raises -> String:
        """Return effective prefix for path-based routing.

        For path strategy, returns the versioned prefix (e.g. ``/api/v1``).
        For header/query strategies, returns the unversioned prefix.
        """
        if strategy.value == "path":
            return self.prefix
        return self.prefix

    def resolve_path(self, path: String, strategy: Strategy) raises -> String:
        """Return the full routed path for a record.

        Path-based: concatenates prefix + path.
        Header/Query-based: concatenates unversioned prefix + path.
        """
        if self.prefix != "" and self.prefix != "/":
            if path != "" and path != "/":
                return self.prefix + path
            return self.prefix
        return path

    def versions(self) raises -> List[String]:
        """Return list of versions registered in this group."""
        var versions = List[String]()
        versions.append(self.version)
        return versions^


# ── Version negotiation helpers ────────────────────────────────────────


def parse_version_header(accept: String) raises -> String:
    """Parse version from Accept header.

    Supports: ``application/vnd.nova.v2+json`` → ``v2``
    Also handles: ``application/json; version=2``
    """
    if accept == "":
        return ""

    # Try vendor MIME type: application/vnd.nova.v2+json
    var vnd_idx = accept.find("vnd.nova.")
    if vnd_idx != -1:
        var prefix_end = vnd_idx + 9  # "vnd.nova." = 9 chars
        var remaining = accept[byte=prefix_end:accept.byte_length()]
        var plus_idx = remaining.find("+")
        if plus_idx != -1:
            return String(remaining[byte=0:plus_idx])
        return String(remaining)

    # Try version parameter: application/json; version=2
    var ver_idx = accept.find("version=")
    if ver_idx != -1:
        var val_start = ver_idx + 8
        var val = accept[byte=val_start:accept.byte_length()]
        var semi = val.find(";")
        if semi != -1:
            val = val[byte=0:semi]
        return String(val)

    return ""


def extract_query_version(query_params: Dict[String, String]) raises -> String:
    """Extract api_version from query parameters."""
    var opt = query_params.find("api_version")
    if opt:
        return opt.value()
    return ""


# ── Version negotiation middleware ─────────────────────────────────────


def _version_check_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Middleware: reject requests with mismatched API version.

    Read version from ``req.state["api_version"]`` (set by version extractor).
    If it does not match ``req.state["expected_version"]``, return 406.
    """
    var expected = req.state.get("expected_version", "")
    var actual = req.state.get("api_version", "")

    # No version check configured → pass through
    if expected == "":
        return pipeline.next(req^)

    # Version matches or no actual version → pass through
    if actual == "" or actual == expected:
        return pipeline.next(req^)

    # Version mismatch → 406 Not Acceptable.
    #
    # Built as a json.Value rather than handed to Python's json.dumps: this
    # body is made here, given straight to the response, and read by nothing
    # else in the framework. It was the last wire-only dict left in src/,
    # which is why it changes at all (see docs/plans/roadmap-v2.md, V2-14).
    # What differs on the wire is separator whitespace and nothing else; the
    # helper is unit-pinned via test_api_versioning (which imports it), so
    # this is internal rather than breaking.
    var envelope = loads("{}")
    envelope.set(
        "error",
        Value(
            "API version '" + actual + "' not supported. Expected '"
            + expected + "'"
        ),
    )
    import nova.http.responses
    return nova.http.responses.json(dumps(envelope), status=406)
