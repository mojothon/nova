"""Command-line options shared by ``nova serve`` and ``nova run``.

Kept in its own module so :mod:`nova.cli.commands` and
:mod:`nova.cli.doctor` can both import it without an import cycle —
the doctor needs the *resolved* options (not the raw ``argv``) to tell
the user exactly which topology it inspected.
"""

from std.collections import List

comptime DEFAULT_HOST: String = "127.0.0.1"
"""Bind host used when ``--host`` is not given."""
comptime DEFAULT_PORT: Int = 8080
"""Bind port used when ``--port`` is not given."""
comptime DEFAULT_ENTRY: String = "src/main.mojo"
"""Application entry file used when ``--entry`` is not given."""
comptime DEFAULT_BINARY: String = "nova_server"
"""Name of the compiled server artifact."""


struct ServeOptions(Copyable, Movable):
    """Resolved options for one serve/run invocation."""

    var host: String
    """Address the server binds to."""
    var port: Int
    """Port the server binds to."""
    var workers: Int
    """Worker processes to spawn (``1`` = single process)."""
    var reload: Bool
    """Rebuild and restart on source changes (dev mode)."""
    var entry: String
    """Application entry file that gets compiled."""
    var binary: String
    """Build artifact produced from *entry*."""
    var doctor: Bool
    """Run pre-flight diagnostics instead of serving."""
    var show_help: Bool
    """``--help``/``-h`` was passed: print usage and stop."""

    def __init__(
        out self,
        host: String = DEFAULT_HOST,
        port: Int = DEFAULT_PORT,
        workers: Int = 1,
        reload: Bool = False,
        entry: String = DEFAULT_ENTRY,
        binary: String = DEFAULT_BINARY,
        doctor: Bool = False,
        show_help: Bool = False,
    ):
        self.host = host
        self.port = port
        self.workers = workers
        self.reload = reload
        self.entry = entry
        self.binary = binary
        self.doctor = doctor
        self.show_help = show_help

    def mode(self) -> String:
        """``"master"`` when workers are spawned, else ``"single"``."""
        if self.workers > 1:
            return "master"
        return "single"


def parse_serve_options(args: List[String]) raises -> ServeOptions:
    """Parse *args* into :class:`ServeOptions`.

    Unknown flags are ignored (they reach the compiled server through
    ``argv``), which keeps ``nova serve -- --flag`` working for
    application-level options.
    """
    var opts = ServeOptions()

    var i = 0
    while i < len(args):
        var arg = args[i]

        if arg == "--help" or arg == "-h":
            opts.show_help = True
        elif arg == "--doctor":
            opts.doctor = True
        elif arg == "--reload":
            opts.reload = True
        elif arg == "--host" and i + 1 < len(args):
            i += 1
            opts.host = args[i]
        elif arg == "--port" and i + 1 < len(args):
            i += 1
            opts.port = Int(args[i])
        elif arg == "--workers" and i + 1 < len(args):
            i += 1
            opts.workers = Int(args[i])
        elif arg == "--entry" and i + 1 < len(args):
            i += 1
            opts.entry = args[i]
        elif arg == "--binary" and i + 1 < len(args):
            i += 1
            opts.binary = args[i]

        i += 1

    return opts^
