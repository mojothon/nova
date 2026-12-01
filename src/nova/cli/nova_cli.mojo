"""
Nova CLI entry point.

Usage:
    nova create <name>
    nova make:model <Name> [field:Type ...]
    nova serve [OPTIONS]
    nova run [OPTIONS]     (alias of serve)
"""
from std.collections import List
from std.sys import argv
from nova.cli.commands import parse_and_run, print_help
from nova.cli.scaffold import create_project, make_model


def run_cli() raises -> Int:
    """Launch the CLI dispatcher on the process arguments.

    Mojo 1.0b2 prohibits ``def main()`` inside packages and also forbids
    mutable top-level control flow.  This function is the importable
    entry point — callers import ``nova.cli.nova_cli.run_cli`` to launch
    the CLI dispatcher.

    Returns:
        The process exit code: ``0`` on success, non-zero when a
        command failed (a failed build, a failed startup, or a
        ``--doctor`` report with a blocking check).
    """
    var argv_list = List[String]()
    for a in argv():
        argv_list.append(String(a))
    return _dispatch(argv_list)


def _dispatch(args: List[String]) raises -> Int:
    """Dispatch already-collected CLI arguments to the subcommand.

    Split out from :meth:`run_cli` so tests can drive every branch
    without owning the process argument vector.
    """
    # args[0] is the executable name itself; real arguments start at args[1].
    if len(args) < 2:
        print_help()
        return 0

    var cmd = args[1]

    if cmd == "run" or cmd == "serve":
        var sub_args = List[String]()
        for i in range(2, len(args)):
            sub_args.append(args[i])
        return parse_and_run(sub_args)

    elif cmd == "create":
        if len(args) < 3:
            print("Usage: nova create <project-name>")
            return 1
        create_project(args[2])

    elif cmd == "make:model":
        var sub_args = List[String]()
        for i in range(2, len(args)):
            sub_args.append(args[i])
        make_model(sub_args)

    elif cmd == "--help" or cmd == "-h":
        print_help()

    else:
        print("Unknown command: " + cmd)
        print_help()
        return 1

    return 0
