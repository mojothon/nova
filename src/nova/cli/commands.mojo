from nova.cli.doctor import run_doctor
from nova.cli.options import parse_serve_options
from nova.cli.runner import Runner
from nova.utils.logging import Logger, LOG_LEVEL_INFO
from nova.version import __version__


comptime BOX_INNER = 42
"""Width of the banner box between its two borders, in characters."""


def version_string() -> String:
    """Return the version every CLI surface reports, as ``v4.1.2``.

    It reads :mod:`nova.version` instead of being spelled out in the
    banner. Shells that printed the banner used to advertise
    ``v0.3.0`` while the package was shipping 4.1.2 — eleven MINORs
    behind, and nobody noticed for exactly as long as nobody compared
    the two numbers. A version nobody has is worse than silence, so the
    two are now one thing, and :func:`help_text` is unit-tested against
    it in ``tests/test_cli_unit.mojo``.
    """
    return "v" + __version__


def banner_row(text: String, inner: Int = BOX_INNER) -> String:
    """Return *text* centred in one box row *inner* cells wide.

    Centred rather than hard-padded so a longer version string (``v10.0.0``
    someday) does not push the border out of alignment.
    """
    var pad = inner - Int(text.byte_length())
    if pad < 0:
        pad = 0
    var left = pad // 2
    var row = String("║")
    for _ in range(left):
        row += " "
    row += text
    for _ in range(pad - left):
        row += " "
    return row + "║"


def banner_line(text: String, inner: Int = BOX_INNER) -> String:
    """Return a one-row box: ``║`` … centred *text* … ``║`` with its rules.

    The serve banner draws its own rule lines, so it needs the top and
    bottom too; the help screen draws them itself because they sit next
    to other text.
    """
    var rule = String("╔")
    for _ in range(inner):
        rule += "═"
    rule += "╗"
    var bottom = String("╚")
    for _ in range(inner):
        bottom += "═"
    bottom += "╝"
    return rule + "\n" + banner_row(text, inner) + "\n" + bottom


def help_text() -> String:
    """Return the whole help screen as one string.

    Separate from :func:`print_help` so a unit test can read what the
    banner says without capturing the process' stdout.
    """
    return (
        "\n"
        + banner_line("Nova Framework CLI " + version_string())
        + """
Commands:
  nova create <name>     Scaffold a new Nova project
  nova make:model <name> Generate a NovaModel struct
  nova serve [OPTIONS]   Compile and start the server
  nova run [OPTIONS]     Alias for `nova serve`

Serve Options:
  --host     TEXT     Bind host          [default: 127.0.0.1]
  --port     INT      Bind port          [default: 8080]
  --workers  INT      Number of workers  [default: 1]
  --reload            Enable hot reload  (dev mode)
  --entry    TEXT     Entry .mojo file   [default: src/main.mojo]
  --binary   TEXT     Build artifact     [default: nova_server]
  --doctor            Pre-flight diagnostics as JSON, then exit
  --help              Show this message

Doctor:
  Emits one JSON report (platform, interpreter, app, topology, checks[])
  and exits with the code a real serve would give — 0 when it would come
  up, 1 when a check would stop it.  It never binds the port, never
  forks, and never imports the application (the entry is read as text),
  so it is safe to run against a live deployment.

Examples:
  nova create myapp                        # Scaffold new project
  nova make:model User name:String role:String  # Generate model
  nova serve --doctor                      # Pre-flight check, JSON out
  nova serve                               # Single worker, no reload
  nova serve --reload                      # Dev mode with hot reload
  nova serve --workers 8                   # Production: 8 workers
  nova serve --port 9000 --workers 4       # Custom port + 4 workers
""")


def print_help():
    """Write the help screen to stdout."""
    print(help_text())


def parse_and_run(args: List[String]) raises -> Int:
    """Parse command-line arguments and serve (or diagnose) the app.

    Returns:
        ``0`` on a clean run, ``1`` when the build or the startup
        failed — see :mod:`nova.cli.runner`.
    """
    var opts = parse_serve_options(args)

    if opts.show_help:
        print_help()
        return 0

    if opts.doctor:
        return run_doctor(opts^)

    var logger = Logger("NovaCLI", LOG_LEVEL_INFO)

    # Print startup banner
    logger.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    logger.info("  Nova Framework  |  " + version_string())
    logger.info("  Host    : " + opts.host + ":" + String(opts.port))
    logger.info("  Workers : " + String(opts.workers))
    logger.info("  Reload  : " + String(opts.reload))
    logger.info("  Entry   : " + opts.entry)
    logger.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var runner = Runner(
        entry   = opts.entry,
        binary  = opts.binary,
        host    = opts.host,
        port    = opts.port,
        workers = opts.workers,
        reload  = opts.reload,
    )

    if opts.reload:
        runner.run_with_reload()
        return 0

    return runner.run_once()
