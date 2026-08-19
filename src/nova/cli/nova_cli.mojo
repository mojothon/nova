"""
Nova CLI entry point.

Usage:
    nova create <name>
    nova make:model <Name> [field:Type ...]
    nova run [OPTIONS]
"""
from std.sys import argv
from nova.cli.commands import parse_and_run, print_help
from nova.cli.scaffold import create_project, make_model


def run_cli() raises:
    """Dispatch CLI arguments to the appropriate subcommand.

    Mojo 1.0b2 prohibits ``def main()`` inside packages and also forbids
    mutable top-level control flow.  This function is the importable
    entry point — callers import ``nova.cli.nova_cli.run_cli`` to launch
    the CLI dispatcher.
    """
    var args = argv()

    # args[0] is the executable name itself; real arguments start at args[1].
    if len(args) < 2:
        print_help()
        return

    var cmd = args[1]

    if cmd == "run":
        var sub_args = List[String]()
        for i in range(2, len(args)):
            sub_args.append(args[i])
        parse_and_run(sub_args)

    elif cmd == "create":
        if len(args) < 3:
            print("Usage: nova create <project-name>")
            return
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
