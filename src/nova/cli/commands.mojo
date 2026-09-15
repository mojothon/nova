from nova.utils.logging import Logger, LOG_LEVEL_INFO
from nova.cli.doctor import run_doctor
from nova.cli.options import parse_serve_options
from nova.cli.runner import Runner


def print_help():
    print("""
╔══════════════════════════════════════════╗
║          Nova Framework CLI v0.3.0       ║
╚══════════════════════════════════════════╝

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
    logger.info("  Nova Framework  |  v0.3.0")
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
