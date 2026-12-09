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
from nova.cli.options import parse_serve_options
from nova.cli.scaffold import (
    create_project,
    make_model,
    make_model_next_steps,
)
from nova.cli.nova_cli import _dispatch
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


def _cli_args(*parts: String) raises -> List[String]:
    """Build an argv-style vector: executable name first."""
    var args = List[String]()
    args.append("nova")
    for part in parts:
        args.append(part)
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
            "'honours_launcher_env': 'getenv(\"NOVA_PORT\"' in rd(p + '/src/main.mojo'),"
            "'honours_launcher_host': 'getenv(\"NOVA_HOST\"' in rd(p + '/src/main.mojo'),"
            "'welcome_json': '\"message\": \"Welcome to probe_app!\"' in rd(p + '/src/main.mojo'),"
            "'model_tables': ('return \"posts\"' in rd(p + '/src/app/models.mojo') and "
            "'return \"users\"' in rd(p + '/src/app/models.mojo')),"
            "'models_substituted': '%NAME%' not in rd(p + '/src/app/models.mojo'),"
            # The generated manifest is the project's first `pixi install`.
            # A perfect source tree means nothing if the manifest cannot
            # resolve the framework or link the app (2026-12-09: the old
            # template had [project], no platforms, no nova dep, only two
            # channels, mojo >=24.5 and a bare JIT task — install failed
            # outright). These are structural invariants, not pinned
            # versions, so they survive a release bump.
            "'manifest_workspace': ('[workspace]' in rd(p + '/pixi.toml') and "
            "'[project]' not in rd(p + '/pixi.toml')),"
            "'manifest_platforms': 'platforms = [\"linux-64\"]' in rd(p + '/pixi.toml'),"
            "'manifest_publish_channel': "
            "'https://prefix.dev/mojo-force' in rd(p + '/pixi.toml'),"
            "'manifest_declares_nova': 'nova = \">=' in rd(p + '/pixi.toml'),"
            "'manifest_no_ancient_mojo': '>=24.5' not in rd(p + '/pixi.toml'),"
            "'manifest_link_libs': ('-lpython3.14' in rd(p + '/pixi.toml') and "
            "'-lsqlite3' in rd(p + '/pixi.toml')),"
            # The build task links libpython3.14 explicitly.  A manifest
            # allowing 3.10–3.14 can resolve a different libpython and then
            # fail at link time, so the python pin must match the linker.
            "'manifest_python_matches_linker': "
            "'python = \">=3.14,<3.15\"' in rd(p + '/pixi.toml'),"
            "'manifest_builds_before_run': "
            "'mojo build' in rd(p + '/pixi.toml') and "
            "'mojo run' not in rd(p + '/pixi.toml'),"
            # The published package has no `nova` executable, so the
            # generated entry must point at the task that works after a
            # plain `pixi install`, not at a CLI binary the reader lacks.
            "'runnable_instruction': "
            "'pixi run run' in rd(p + '/src/main.mojo') and "
            "'nova run --reload' not in rd(p + '/src/main.mojo') and "
            "'pixi run mojo' not in rd(p + '/src/main.mojo'),"
            # No `nova` binary ships in the package; the project carries a
            # wrapper and a task so `pixi run cli make:model ...` works after
            # a plain `pixi install`.
            "'in_project_cli_task': "
            "'cli = \"mojo build tools/nova_cli.mojo' in rd(p + '/pixi.toml'),"
            "'cli_wrapper': "
            "'from nova.cli.nova_cli import run_cli' in "
            "rd(p + '/tools/nova_cli.mojo') and "
            "'exit(run_cli())' in rd(p + '/tools/nova_cli.mojo'),"
            # --reload goes through Runner.run_with_reload(), which imports
            # Python watchdog.  The generated project must declare it or
            # `pixi run dev` dies with `No module named 'watchdog'`.
            "'dev_task': "
            "'dev = \"mojo build tools/nova_cli.mojo' in rd(p + '/pixi.toml') and "
            "'serve --reload' in rd(p + '/pixi.toml'),"
            "'dev_watchdog_dep': 'watchdog = \">' in rd(p + '/pixi.toml'),"
            # Runner.run_with_reload() imports this from `src/`; the published
            # package does not ship it, so the generator must emit it.
            "'reload_handler': "
            "'class NovaReloadHandler' in "
            "rd(p + '/src/nova_reload_handler.py')"
            "}"
        )(os, probe, Python.evaluate("lambda f: open(f).read()"))
        return verdict
    finally:
        chdir(os, cwd)
        _ = Python.evaluate(
            "lambda s, d: s.rmtree(d, ignore_errors=True)"
        )(shutil, tmpdir)


def test_serve_option_parsing() raises:
    """``parse_serve_options`` had no direct witness.

    Only its --help callers ran in tests: the five value flags, the
    trailing-value guard, unknown-flag pass-through, last-wins, and
    the single/master mode boundary never executed.  These options
    decide where the server binds and how many processes serve it.
    """
    # Empty args: every default stands, and one worker means single.
    var none = parse_serve_options(List[String]())
    check(none.host == "127.0.0.1", "the default host is loopback")
    check(none.port == 8080, "the default port is 8080")
    check(none.workers == 1, "the default is one worker")
    check(none.entry == "src/main.mojo", "the default entry")
    check(none.binary == "nova_server", "the default binary")
    check(none.mode() == "single", "one worker means single mode")
    check(not none.reload and not none.doctor and not none.show_help,
          "absent flags stay False")

    # Value flags capture their following argument.
    var args = List[String]()
    args.append("--host")
    args.append("0.0.0.0")
    args.append("--port")
    args.append("9292")
    args.append("--workers")
    args.append("4")
    args.append("--entry")
    args.append("app/main.mojo")
    args.append("--binary")
    args.append("app_server")
    args.append("--reload")
    var o = parse_serve_options(args)
    check(o.host == "0.0.0.0", "the host is captured")
    check(o.port == 9292, "the port is captured exactly, not off by one")
    check(o.workers == 4, "the worker count is captured")
    check(o.entry == "app/main.mojo", "the entry is captured")
    check(o.binary == "app_server", "the binary is captured")
    check(o.reload, "--reload turns on reload")
    check(o.mode() == "master", "multiple workers mean master mode")

    # --help sets show_help and nothing else (a cross-wired flag would
    # flip reload instead).
    var hargs = List[String]()
    hargs.append("--help")
    var h = parse_serve_options(hargs)
    check(h.show_help, "--help shows help")
    check(not h.reload, "--help does not turn on reload")

    # Repeated flags: the last occurrence wins.
    var twice = List[String]()
    twice.append("--port")
    twice.append("1111")
    twice.append("--port")
    twice.append("2222")
    check(parse_serve_options(twice).port == 2222, "the last flag wins")

    # The LAST pair still counts: a guard off by one would exclude it.
    var last_pair = List[String]()
    last_pair.append("--port")
    last_pair.append("9292")
    check(parse_serve_options(last_pair).port == 9292,
          "a value pair at the very end of args is still captured")

    # A value flag with no following argument is ignored, not a crash:
    # the trailing --port falls out of the i+1 < len guard.
    var trailing = List[String]()
    trailing.append("--port")
    check(
        parse_serve_options(trailing).port == 8080,
        "a trailing valueless flag keeps the default",
    )

    # Unknown flags are ignored (they reach the server through argv).
    var unknown = List[String]()
    unknown.append("--verbose")
    unknown.append("extra")
    unknown.append("--port")
    unknown.append("3333")
    check(parse_serve_options(unknown).port == 3333,
          "unknown flags do not disturb parsing")

    # A non-numeric port is an error, not a silent fallback to 8080.
    var bad = List[String]()
    bad.append("--port")
    bad.append("ninetynine")
    var raised = False
    try:
        var _ = parse_serve_options(bad)
    except:
        raised = True
    check(raised, "a non-numeric port raises")
    print("[OK] test_serve_option_parsing")


def test_make_model_materialises_snake_file() raises:
    """``make_model`` had no caller in the tests.

    ``create_project``'s tree is pinned but the second generator —
    ``nova make:model`` — never ran: the snake-case table/file
    naming, the ``name:Type`` field parser and the typeless-field
    default (``String``) were all unwitnessed.  A mutant dropping
    the plural ``"s"`` or flipping the default type would emit
    models whose table name no migration ever created.
    """
    var tempfile = Python.import_module("tempfile")
    var os = Python.import_module("os")
    var shutil = Python.import_module("shutil")
    var tmpdir = Python.evaluate(
        "lambda t: t.mkdtemp(prefix='nova_make_model_')"
    )(tempfile)
    var cwd = Python.evaluate("lambda o: o.getcwd()")(os)
    var chdir = Python.evaluate("lambda o, d: o.chdir(d)")
    try:
        chdir(os, tmpdir)
        var args = List[String]()
        args.append("BlogPost")
        args.append("title:String")
        args.append("views:Int")
        args.append("flag:Bool")
        args.append("ratio:Float64")
        args.append("draft")
        make_model(args)
        var read = Python.evaluate("lambda f: open(f).read()")
        var code = String(read(
            Python.evaluate(
                "lambda d: d + '/src/app/blog_post_model.mojo'")(tmpdir),
        ))
        check(code.find("struct BlogPost") >= 0,
              "the model struct carries the camel name")
        check(code.find("blog_posts") >= 0,
              "the table is the plural snake name")
        check(code.find("views") >= 0 and code.find("Int") >= 0,
              "the typed field lands")
        check(code.find("var draft: String") >= 0,
              "the typeless field defaults to String, verbatim type render")
        check(code.find('self.draft = ""') >= 0,
              "a String field initialises to an empty string")
        check(code.find("self.flag = False") >= 0,
              "a Bool field initialises to False")
        check(code.find("self.ratio = 0.0") >= 0,
              "a Float64 field initialises to 0.0")
    finally:
        chdir(os, cwd)
        _ = Python.evaluate(
            "lambda s, d: s.rmtree(d, ignore_errors=True)"
        )(shutil, tmpdir)
    print("PASS: make_model writes the plural snake file with typed fields")


def test_make_model_next_steps() raises:
    """The generator must point at the module it actually wrote.

    The old hint said to import in `src/app/__init__.mojo`, but the entry
    imports `app.models`; a generated `User` also collided with the sample
    model already in that file.  The hint is now a pure function so both
    paths are pinned without capturing stdout.
    """
    var steps = make_model_next_steps("BlogPost", "blog_post")
    check(_contains(steps, "from app.blog_post_model import BlogPost"),
          "next steps import the generated module, not app/__init__")
    check(_contains(steps, "engine.create_table[BlogPost]()"),
          "next steps show table registration")
    check(not _contains(steps, "__init__.mojo"),
          "the stale __init__ hint is gone")

    var user = make_model_next_steps("User", "user")
    check(_contains(user, "models.mojo already ships a sample User"),
          "generating User warns about the bundled sample model")
    print("PASS: make_model next steps point at the generated module")


def test_doctor_flag_parses() raises:
    """--doctor sets the doctor option, verbatim flag."""
    var args = List[String]()
    args.append("--doctor")
    var opts = parse_serve_options(args)
    check(opts.doctor, "--doctor sets the doctor option")
    var plain = List[String]()
    var none = parse_serve_options(plain)
    check(not none.doctor, "default run is not a doctor run")


def test_cli_dispatch_branches() raises:
    """Every dispatcher branch, driven without process argv.

    ``run_cli`` reads the real argument vector, so its four command
    branches and the unknown-command fallthrough never ran under
    test; ``_dispatch`` accepts an injected vector, which pins the
    ``run``/``serve`` alias pair, the ``create`` arity guard, both
    help spellings, and the exit codes.
    """
    var no_args = _dispatch(List[String]())
    check(no_args == 0, "no arguments prints help and exits 0")

    # Both spellings dispatch into option parsing; --help takes the
    # fast path (exit 0 without building anything), while a flipped
    # command word would fall through to the unknown branch (exit 1).
    var serve = _dispatch(_cli_args("serve", "--help"))
    check(serve == 0, "serve dispatches into option parsing")
    var run = _dispatch(_cli_args("run", "--help"))
    check(run == 0, "run is an alias of serve")

    var create_bare = _dispatch(_cli_args("create"))
    check(create_bare == 1, "create without a name exits 1")

    var help_long = _dispatch(_cli_args("--help"))
    check(help_long == 0, "--help exits 0")
    var help_short = _dispatch(_cli_args("-h"))
    check(help_short == 0, "-h exits 0")

    var unknown = _dispatch(_cli_args("frobnicate"))
    check(unknown == 1, "an unknown command exits 1")

    # The generator branches must dispatch to their real generators:
    # run inside a scratch cwd, then verify the tree they materialised.
    # A flipped command word would fall through to the unknown branch
    # (exit 1) and build nothing.
    var tempfile = Python.import_module("tempfile")
    var os = Python.import_module("os")
    var tmpdir = Python.evaluate(
        "lambda t: t.mkdtemp(prefix='nova_dispatch_')"
    )(tempfile)
    var cwd = Python.evaluate("lambda o: o.getcwd()")(os)
    var chdir = Python.evaluate("lambda o, d: o.chdir(d)")
    try:
        chdir(os, tmpdir)
        var made = _dispatch(_cli_args("make:model", "Widget", "name:String"))
        check(made == 0, "make:model dispatches into the generator")
        var read = Python.evaluate("lambda f: open(f).read()")
        var code = String(read(Python.evaluate(
            "lambda d: d + '/src/app/widget_model.mojo'"
        )(tmpdir)))
        check(code.find("struct Widget") >= 0,
            "the dispatched make:model materialises the model")

        var created = _dispatch(_cli_args("create", "DispatchProj"))
        check(created == 0, "create dispatches into the scaffold")
        var listing = Python.evaluate(
            "lambda d, o: o.listdir(d)"
        )(tmpdir, os)
        var saw_proj = False
        for entry in listing:
            if String(entry) == "DispatchProj":
                saw_proj = True
        check(saw_proj, "the dispatched create materialises the project")
    except e:
        chdir(os, cwd)
        raise e
    chdir(os, cwd)

def main() raises:
    test_cli_dispatch_branches()
    test_doctor_flag_parses()
    test_serve_option_parsing()
    test_make_model_materialises_snake_file()
    test_make_model_next_steps()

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
    check(
        _dict_bool(verdict, "honours_launcher_host"),
        "the generated entry must read NOVA_HOST from the launcher",
    )
    check(
        _dict_bool(verdict, "welcome_json"),
        "the generated index route answers with the welcome json",
    )
    check(
        _dict_bool(verdict, "model_tables"),
        "the generated models pin their table names",
    )
    check(
        _dict_bool(verdict, "models_substituted"),
        "the generated models must not keep the %NAME% placeholder",
    )
    check(
        _dict_bool(verdict, "manifest_workspace"),
        "generated pixi.toml must use [workspace], not deprecated [project]",
    )
    check(
        _dict_bool(verdict, "manifest_platforms"),
        "generated pixi.toml must declare linux-64 (otherwise pixi install "
        "fails with unsupported-platform)",
    )
    check(
        _dict_bool(verdict, "manifest_publish_channel"),
        "generated pixi.toml must list mojo-force, where nova is published",
    )
    check(
        _dict_bool(verdict, "manifest_declares_nova"),
        "generated pixi.toml must declare nova itself",
    )
    check(
        _dict_bool(verdict, "manifest_no_ancient_mojo"),
        "generated pixi.toml must not use the pre-1.0 mojo >=24.5 pin",
    )
    check(
        _dict_bool(verdict, "manifest_link_libs"),
        "generated build task must link libpython and libsqlite3",
    )
    check(
        _dict_bool(verdict, "manifest_python_matches_linker"),
        "generated python pin must match the libpython3.14 the task links",
    )
    check(
        _dict_bool(verdict, "manifest_builds_before_run"),
        "generated run task must build first (JIT cannot link external libs)",
    )
    check(
        _dict_bool(verdict, "runnable_instruction"),
        "generated entry must document pixi run run, not a nova binary "
        "the published package does not ship",
    )
    check(
        _dict_bool(verdict, "in_project_cli_task"),
        "generated project must expose pixi run cli without a PATH binary",
    )
    check(
        _dict_bool(verdict, "cli_wrapper"),
        "generated CLI wrapper must import run_cli and exit with its code",
    )
    check(
        _dict_bool(verdict, "dev_task"),
        "generated project must expose pixi run dev with hot reload",
    )
    check(
        _dict_bool(verdict, "dev_watchdog_dep"),
        "generated project must declare watchdog for --reload",
    )
    check(
        _dict_bool(verdict, "reload_handler"),
        "generated project must carry src/nova_reload_handler.py",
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
