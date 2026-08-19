"""
Nova CLI executable entry point.

This file lives OUTSIDE the nova package so that Mojo allows
a top-level ``def main()``.  It simply delegates to the
importable dispatcher in nova.cli.nova_cli.
"""
from nova.cli.nova_cli import run_cli


def main() raises:
    run_cli()
