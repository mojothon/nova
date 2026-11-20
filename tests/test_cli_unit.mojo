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

from nova.cli.commands import (
    BOX_INNER,
    banner_line,
    banner_row,
    help_text,
    parse_and_run,
    print_help,
    version_string,
)
from nova.cli.scaffold import create_project
from nova.testing.check import check
from nova.version import __version__


def _contains(hay: String, needle: String) -> Bool:
    """True when *hay* contains *needle* (Mojo has no ``in`` for String)."""
    var body = hay.as_bytes()
    var want = needle.as_bytes()
    if len(want) == 0 or len(body) < len(want):
        return False
    for start in range(len(body) - len(want) + 1):
        var hit = True
        for i in range(len(want)):
            if body[start + i] != want[i]:
                hit = False
                break
        if hit:
            return True
    return False


def _help_args(flag: String) raises -> List[String]:
    var args = List[String]()
    args.append(flag)
    return args^


def _dict_bool(verdict: PythonObject, key: String) raises -> Bool:
    """Read one boolean out of the scaffold verdict dict."""
    var as_int = Python.evaluate("lambda d, k: 1 if d[k] else 0")
    return Int(py=as_int(verdict, PythonObject(key))) == 1


def _scaffold_tree_ok(
    tmpdir: PythonObject, os: PythonObject, shutil: PythonObject
) raises -> PythonObject:
    """chdir into tmpdir, scaffold ``probe_app`` and report what the
    generated tree looks like; always restore cwd and remove tmpdir.

    Returns a dict of booleans — the tree check plus the *content*
    invariants of the generated entry.  The content checks exist
    because a template can be a perfect tree and still not compile:
    unresolved ``%NAME%``, an import of a symbol nova never had, a
    handler whose signature does not match ``Nova.get``, or a stray
    ``src/__init__.mojo`` (which makes every sibling package
    unresolvable under ``-I src``).
    """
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
        var verdict = Python.evaluate(
            "lambda o, p, rd: {"
            "'tree': ("
            "o.path.isdir(p + '/src') and "
            "o.path.isfile(p + '/pixi.toml') and "
            "o.path.isfile(p + '/src/main.mojo') and "
            "o.path.isdir(p + '/src/app') and "
            "o.path.isfile(p + '/src/app/models.mojo') and "
            "o.path.isdir(p + '/src/app/controllers')),"
            "'substituted': '%NAME%' not in rd(p + '/src/main.mojo'),"
            "'no_root_init': not o.path.isfile(p + '/src/__init__.mojo'),"
            "'no_stale_import': 'HTTPMethod' not in rd(p + '/src/main.mojo'),"
            "'handler_signature': ("
            "'NovaRequest' in rd(p + '/src/main.mojo') and "
            "'app.get(' in rd(p + '/src/main.mojo')),"
            "'honours_launcher_env': 'NOVA_PORT' in rd(p + '/src/main.mojo')"
            "}"
        )(os, probe, Python.evaluate("lambda f: open(f).read()"))
        return verdict
    finally:
        chdir(os, cwd)
        _ = Python.evaluate(
            "lambda s, d: s.rmtree(d, ignore_errors=True)"
        )(shutil, tmpdir)


def main() raises:
    # 1. Help paths must return without constructing a Runner.
    _ = parse_and_run(_help_args("--help"))
    _ = parse_and_run(_help_args("-h"))
    print_help()
    print("PASS: parse_and_run help paths return cleanly")

    # 2. Scaffold roundtrip inside a temp dir.
    var tempfile = Python.import_module("tempfile")
    var os = Python.import_module("os")
    var shutil = Python.import_module("shutil")
    var tmpdir = Python.evaluate("lambda t: t.mkdtemp(prefix='nova_cli_test_')")(
        tempfile
    )

    var verdict = _scaffold_tree_ok(tmpdir, os, shutil)
    check(
        _dict_bool(verdict, "tree"),
        "create_project must scaffold the expected tree",
    )
    check(
        _dict_bool(verdict, "substituted"),
        "the generated entry must have %NAME% replaced by the project name",
    )
    check(
        _dict_bool(verdict, "no_root_init"),
        "no __init__.mojo at the include root — it hides the app package",
    )
    check(
        _dict_bool(verdict, "no_stale_import"),
        "the generated entry must not import symbols nova does not export",
    )
    check(
        _dict_bool(verdict, "handler_signature"),
        "the generated route handler must match the Nova.get signature",
    )
    check(
        _dict_bool(verdict, "honours_launcher_env"),
        "the generated entry must read NOVA_PORT from the launcher",
    )

    print("PASS: cli scaffold roundtrip (create_project in temp dir)")

    # 4. Every surface must report the version the package actually has.
    #    The banner used to spell out v0.3.0 while the package shipped
    #    4.1.2: eleven MINORs behind, and nothing compared the two. The
    #    only way that cannot come back is for the banner to have no
    #    number of its own, so these pin it to nova.version and to the
    #    box width it is rendered in.
    check(
        _contains(help_text(), version_string()),
        "the help banner must report the version this package has ("
        + version_string() + ")",
    )
    check(
        version_string() == "v" + __version__,
        "the reported version must come from nova.version, not be written out",
    )
    # Characters, not bytes: the borders are multi-byte UTF-8.
    check(
        len(banner_row("Nova Framework CLI " + version_string()).codepoints())
        == BOX_INNER + 2,
        "the banner row keeps the box width whatever the version reads",
    )
    check(
        not _contains(help_text(), "v0.3.0"),
        "the help banner must not advertise a version nova no longer ships",
    )
    print("PASS: cli banner reports the real version")

    # 5. banner_line: the one-row box the serve banner renders.  The
    #    centered row was pinned via banner_row, but the box itself —
    #    corner glyphs, rule fills, top-vs-bottom distinction, and the
    #    row/rules width agreement — had no witness.  Exact equality on
    #    a small box pins all of it at once.
    var box = banner_line("hi", 6)
    check(
        box == "╔══════╗" + chr(10) + "║  hi  ║" + chr(10) + "╚══════╝",
        "the box is top rule, centered row, bottom rule, got: "
        + box,
    )
    # The default width must agree with BOX_INNER on rules AND row.
    var wide = banner_line(version_string())
    var lines = wide.split(chr(10))
    check(
        lines.__len__() == 3,
        "the box is exactly three lines",
    )
    check(
        len(lines[0].codepoints()) == BOX_INNER + 2,
        "the top rule matches the box width",
    )
    check(
        len(lines[2].codepoints()) == BOX_INNER + 2,
        "the bottom rule matches the box width",
    )
    check(
        len(lines[1].codepoints()) == BOX_INNER + 2,
        "the centered row matches the rules' width",
    )
    check(
        lines[0].startswith("╔") and lines[0].endswith("╗"),
        "the top rule has its own corners",
    )
    check(
        lines[2].startswith("╚") and lines[2].endswith("╝"),
        "the bottom rule has its own corners",
    )
    print("PASS: cli banner_line box geometry")
