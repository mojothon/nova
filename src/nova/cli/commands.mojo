from nova.utils.logging import Logger, LOG_LEVEL_INFO
from nova.cli.runner import Runner


def print_help():
    print("""
╔══════════════════════════════════════════════╗
║          Nova Framework CLI v0.3.0           ║
╚══════════════════════════════════════════════╝

Commands:
  nova create <name>     Scaffold a new Nova project
  nova make:model <name> Generate a NovaModel struct
  nova run [OPTIONS]     Compile and start the server

Run Options:
  --host     TEXT     Bind host          [default: 127.0.0.1]
  --port     INT      Bind port          [default: 8080]
  --workers  INT      Number of workers  [default: 1]
  --reload            Enable hot reload  (dev mode)
  --entry    TEXT     Entry .mojo file   [default: src/main.mojo]
  --help              Show this message

Examples:
  nova create myapp                        # Scaffold new project
  nova make:model User name:String role:String  # Generate model
  nova run                                 # Single worker, no reload
  nova run --reload                        # Dev mode with hot reload
  nova run --workers 8                     # Production: 8 workers
  nova run --port 9000 --workers 4         # Custom port + 4 workers
""")


def parse_and_run(args: List[String]) raises:
    """Parse command-line arguments and start the ``Runner``."""
    var logger = Logger("NovaCLI", LOG_LEVEL_INFO)

    # Defaults
    var host    = String("127.0.0.1")
    var port    = 8080
    var workers = 1
    var reload  = False
    var entry   = String("src/main.mojo")
    var binary  = String("nova_server")

    # Parse arguments
    var i = 0
    while i < len(args):
        var arg = args[i]

        if arg == "--help" or arg == "-h":
            print_help()
            return
        elif arg == "--reload":
            reload = True
        elif arg == "--host" and i + 1 < len(args):
            i += 1
            host = args[i]
        elif arg == "--port" and i + 1 < len(args):
            i += 1
            port = Int(args[i])
        elif arg == "--workers" and i + 1 < len(args):
            i += 1
            workers = Int(args[i])
        elif arg == "--entry" and i + 1 < len(args):
            i += 1
            entry = args[i]

        i += 1

    # Print startup banner
    logger.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    logger.info("  Nova Framework  |  v0.3.0")
    logger.info("  Host    : " + host + ":" + String(port))
    logger.info("  Workers : " + String(workers))
    logger.info("  Reload  : " + String(reload))
    logger.info("  Entry   : " + entry)
    logger.info("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var runner = Runner(
        entry   = entry,
        binary  = binary,
        host    = host,
        port    = port,
        workers = workers,
        reload  = reload,
    )

    if reload:
        runner.run_with_reload()
    else:
        runner.run_once()
