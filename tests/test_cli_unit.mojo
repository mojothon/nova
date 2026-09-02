# ── CLI basics: help/parse paths + scaffold roundtrip ────────────────
# Covers the parts of nova.cli that need no subprocess:
#   * parse_and_run(["--help" | "-h"]) prints help and returns without
#     constructing a Runner (no compile, no bind);
#   * print_help() is safe to call;
#   * scaffold.create_project() actually materialises a project tree.
#
# NOTE: parse_and_run() with a *real* command would block (Runner.run_once
# compiles and serves), so only the help exit path is exercised here.
#
# Run: pixi run mojo run -I src tests/test_cli_unit.mojo

from std.collections import List
from std.python import Python, PythonObject

from nova.cli.commands import parse_and_run, print_help
from nova.cli.scaffold import create_project
from nova.testing.check import check


def _help_args(flag: String) raises -> List[String]:
    var args = List[String]()
    args.append(flag)
    return args^


def _scaffold_tree_ok(
    tmpdir: PythonObject, os: PythonObject, shutil: PythonObject
) raises -> PythonObject:
    """chdir into tmpdir, scaffold ``probe_app`` and report whether the
    expected tree exists; always restore cwd and remove tmpdir."""
    var getcwd = Python.evaluate("lambda o: o.getcwd()")
    var cwd = getcwd(os)
    var chdir = Python.evaluate("lambda o, d: o.chdir(d)")
    try:
        chdir(os, tmpdir)
        create_project("probe_app")
        # Matches the tree scaffold.create_project actually materialises
        # (src/nova/cli/scaffold.mojo): pixi.toml at the top level, then
        # src/main.mojo + src/app/models.mojo.  No README is generated.
        var probe = String(Python.evaluate("lambda d: str(d) + '/probe_app'")(tmpdir))
        var path_checks = Python.evaluate(
            "lambda o, p: ("
            "o.path.isdir(p + '/src') and "
            "o.path.isfile(p + '/pixi.toml') and "
            "o.path.isfile(p + '/src/main.mojo') and "
            "o.path.isdir(p + '/src/app') and "
            "o.path.isfile(p + '/src/app/models.mojo') and "
            "o.path.isdir(p + '/src/app/controllers'))"
        )
        return path_checks(os, probe)
    finally:
        chdir(os, cwd)
        _ = Python.evaluate(
            "lambda s, d: s.rmtree(d, ignore_errors=True)"
        )(shutil, tmpdir)


def main() raises:
    # 1. Help paths must return without constructing a Runner.
    parse_and_run(_help_args("--help"))
    parse_and_run(_help_args("-h"))
    print_help()
    print("PASS: parse_and_run help paths return cleanly")

    # 2. Scaffold roundtrip inside a temp dir.
    var tempfile = Python.import_module("tempfile")
    var os = Python.import_module("os")
    var shutil = Python.import_module("shutil")
    var tmpdir = Python.evaluate("lambda t: t.mkdtemp(prefix='nova_cli_test_')")(
        tempfile
    )

    var tree_ok = _scaffold_tree_ok(tmpdir, os, shutil)
    var ok_int = Int(py=Python.int(Python.evaluate("lambda v: 1 if v else 0")(tree_ok)))
    check(ok_int == 1, "create_project must scaffold the expected tree")

    print("PASS: cli scaffold roundtrip (create_project in temp dir)")
