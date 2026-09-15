"""
Nova CLI executable entry point.

This file lives OUTSIDE the nova package so that Mojo allows
a top-level ``def main()``.  It simply delegates to the
importable dispatcher in nova.cli.nova_cli — and propagates
the dispatcher's exit code, so ``nova serve --doctor`` fails
a CI/deploy gate exactly the way a real startup would.
"""
from std.sys import exit
from nova.cli.nova_cli import run_cli


def main() raises:
    exit(run_cli())
