"""Scaffold commands: ``create`` and ``make:model``."""

from std.python import Python, PythonObject

from nova.core.fsio import write_file_text
from nova.version import __version__


# ── create myapp ───────────────────────────────────────────────────────


def create_project(name: String) raises:
    """Scaffold a new Nova project in ``./<name>/``.

    Creates:
        <name>/
            pixi.toml
            .gitignore
            tools/
                nova_cli.mojo
            src/
                main.mojo
                nova_reload_handler.py
                app/
                    __init__.mojo
                    models.mojo
                    controllers/
                        __init__.mojo
    """
    var pathlib = Python.import_module("pathlib")
    var root = pathlib.Path(name)

    if root.exists().__bool__():
        print("Error: directory '" + name + "' already exists.")
        return

    print("Creating Nova project: " + name + " ...")
    root.mkdir(parents=True)
    var src_dir = pathlib.Path(name + "/src")
    src_dir.mkdir(parents=True)
    var app_dir = pathlib.Path(name + "/src/app")
    app_dir.mkdir(parents=True)
    var ctrl_dir = pathlib.Path(name + "/src/app/controllers")
    ctrl_dir.mkdir(parents=True)
    var tools_dir = pathlib.Path(name + "/tools")
    tools_dir.mkdir(parents=True)

    # The manifest's nova pin comes from this package's own version, never
    # from a literal in the template: a scaffold that ships a stale pin is
    # worse than no scaffold — `pixi install` fails on the very first step.
    # Upper bound is the next major, matching the tutorial manifests.
    var parts = PythonObject(__version__).split(".")
    var major = Int(py=Python.import_module("builtins").int(parts[0]))
    var next_major = String(major + 1)
    _py_write(name + "/pixi.toml",
              _pixi_manifest(name, __version__, next_major))
    # Note: no src/__init__.mojo.  An __init__.mojo at the include root
    # makes mojo treat that directory as the package itself, and every
    # sibling package (app.*) then becomes unresolvable under ``-I src``.
    _py_write(name + "/src/main.mojo", _tmpl_replace(_MAIN_TEMPLATE, name))
    _py_write(name + "/src/app/__init__.mojo", "")
    _py_write(name + "/src/app/controllers/__init__.mojo", "")
    _py_write(name + "/src/app/models.mojo",
              _tmpl_replace(_MODELS_TEMPLATE, name))
    _py_write(name + "/tools/nova_cli.mojo", _CLI_WRAPPER_TEMPLATE)
    _py_write(name + "/src/nova_reload_handler.py", _RELOAD_HANDLER_TEMPLATE)
    _py_write(name + "/.gitignore",
              "nova-cli\nserver\n*.db\n*.db-shm\n*.db-wal\n")

    print("")
    print("Project created! Next steps:")
    print("  cd " + name)
    print("  pixi install")
    print("  pixi run run")
    print("  pixi run dev          # hot reload")
    print("  pixi run cli --help   # make:model / serve --doctor, no PATH binary needed")


# ── make:model Name field:Type ... ─────────────────────────────────────


def make_model_next_steps(name: String, snake: String) -> String:
    """Reader-facing steps after generating ``<snake>_model.mojo``.

    Pure so tests can pin the exact import path without capturing stdout.
    """
    var steps = "Use it from your entry point:\n"
    steps = steps + "  from app." + snake + "_model import " + name + "\n"
    steps = steps + "  engine.create_table[" + name + "]()"
    if name == "User":
        steps = steps + "\n  Note: src/app/models.mojo already ships a sample User; replace it before importing this one."
    return steps


def make_model(args: List[String]) raises:
    """Generate a ``NovaModel`` struct from CLI arguments.

    Usage: ``nova make:model User name:String email:String role:String``

    Parses ``Name fieldName:Type ...`` and writes a model snippet.
    The generated code is placed in ``src/app/<name>_model.mojo``.
    """
    if len(args) < 1:
        print("Usage: nova make:model <ModelName> [field:Type ...]")
        print("Example: nova make:model User name:String email:String")
        return

    var name = args[0]
    var snake = _to_snake(name)
    var table = snake + "s"

    # Parse fields using Python lists (Mojo tuples can't be PythonObject)
    var py_builtins = Python.import_module("builtins")
    var fields = Python.list()  # list of Python lists [fname, ftype]

    for i in range(1, len(args)):
        var raw = args[i]
        var entry = Python.list()
        var colon = raw.byte_length()
        for j in range(raw.byte_length()):
            if raw[byte=j] == ":":
                colon = j
                break
        if colon < raw.byte_length():
            var fname = raw[byte=0:colon]
            var ftype = raw[byte=colon + 1 : raw.byte_length()]
            entry.append(fname)
            entry.append(ftype)
        else:
            entry.append(raw)
            entry.append("String")
        fields.append(entry)

    var code = _generate_model_code(name, table, fields, py_builtins)

    var pathlib = Python.import_module("pathlib")
    var out_dir = pathlib.Path("src/app")
    if not out_dir.exists().__bool__():
        out_dir.mkdir(parents=True)

    var out_path = "src/app/" + snake + "_model.mojo"
    _py_write(out_path, code)

    print("Model created: " + out_path)
    print("")
    print(make_model_next_steps(name, snake))


# ── Model code generation ──────────────────────────────────────────────


def _generate_model_code(
    name: String, table: String, fields: PythonObject, py: PythonObject
) raises -> String:
    """Generate a complete ``NovaModel`` struct Mojo source file."""
    var lines = Python.list()

    lines.append('"""Auto-generated model: ' + name + ' — table ``' + table + '``.')
    lines.append('')
    lines.append('"""')
    lines.append('')
    lines.append('from std.python import Python, PythonObject')
    lines.append('from nova.orm import NovaModel')
    lines.append('')
    lines.append('')
    lines.append('struct ' + name + '(NovaModel):')
    lines.append('    """ORM model mapping to ``' + table + '`` table."""')
    lines.append('')
    lines.append('    var id: Int')

    var flen = Int(py=py.len(fields))
    for i in range(flen):
        var entry = fields[i]
        var fname = String(entry[0])
        var ftype = String(entry[1])
        lines.append('    var ' + fname + ': ' + ftype)

    lines.append('')
    lines.append('    def __init__(out self):')
    lines.append('        self.id = 0')
    for i in range(flen):
        var entry = fields[i]
        var fname = String(entry[0])
        var ftype = String(entry[1])
        if ftype == "String":
            lines.append('        self.' + fname + ' = ""')
        elif ftype == "Int":
            lines.append('        self.' + fname + ' = 0')
        elif ftype == "Bool":
            lines.append('        self.' + fname + ' = False')
        elif ftype == "Float64" or ftype == "Float":
            lines.append('        self.' + fname + ' = 0.0')
        else:
            lines.append('        self.' + fname + ' = ""')

    lines.append('')
    lines.append('    @staticmethod')
    lines.append('    def table_name() -> String:')
    lines.append('        return "' + table + '"')
    lines.append('')
    lines.append('    def values(self) raises -> PythonObject:')

    # Docstring
    var col_note = '        """Columns: ``'
    for i in range(flen):
        col_note += String(fields[i][0])
        if i < flen - 1:
            col_note += '``, ``'
    col_note += '``."""'
    lines.append(col_note)

    lines.append('        var v = Python.list()')
    for i in range(flen):
        lines.append('        _ = v.append(self.' + String(fields[i][0]) + ')')
    lines.append('        return v')

    lines.append('')
    lines.append('    @staticmethod')
    lines.append('    def columns() raises -> PythonObject:')
    lines.append('        var v = Python.list()')
    for i in range(flen):
        lines.append('        _ = v.append("' + String(fields[i][0]) + '")')
    lines.append('        return v')

    return String(PythonObject("\n").join(lines))


# ── Helpers ────────────────────────────────────────────────────────────


def _to_snake(name: String) raises -> String:
    """Convert CamelCase to snake_case (e.g. ``BlogPost`` → ``blog_post``).

    Equivalent to the previous ``re.sub(r"(?<!^)(?=[A-Z])", "_", …)``:
    an underscore goes before every uppercase ASCII letter that is
    not the first byte, then the result is lowercased.  Non-ASCII
    bytes pass through untouched.
    """
    var c = name.copy()
    var b = c.as_bytes()
    var out = String()
    for i in range(len(b)):
        var ch = b[i]
        if ch >= UInt8(65) and ch <= UInt8(90):
            if i > 0:
                out += "_"
            out += String(chr(Int(ch) + 32))
        else:
            out += String(name[byte=i:i+1])
    return out


def _py_write(path: String, content: String) raises:
    """Write a file (libc-backed, no CPython round-trip)."""
    write_file_text(path, content)


def _tmpl_replace(template: StringLiteral, name: String) raises -> String:
    """Replace ``%NAME%`` placeholder using Python string replace."""
    return String(
        PythonObject(String(template)).replace(
            PythonObject("%NAME%"), PythonObject(name)
        )
    )


def _pixi_manifest(
    name: String, version: String, next_major: String
) raises -> String:
    """Render the project manifest with this build's actual version."""
    var text = String(
        PythonObject(String(_PIXI_TEMPLATE)).replace(
            PythonObject("%NAME%"), PythonObject(name)
        )
    )
    text = String(
        PythonObject(text).replace(
            PythonObject("%VERSION%"), PythonObject(version)
        )
    )
    return String(
        PythonObject(text).replace(
            PythonObject("%NEXT_MAJOR%"), PythonObject(next_major)
        )
    )


# ── Templates ──────────────────────────────────────────────────────────


comptime _PIXI_TEMPLATE = """[workspace]
name = "%NAME%"
version = "0.1.0"
description = "Nova web application"
channels = [
  "https://conda.modular.com/max",
  "https://conda.anaconda.org/conda-forge",
  "https://repo.prefix.dev/modular-community",
  "https://prefix.dev/mojo-force",
]
# The published release matrix is linux-64 today; osx-arm64 is still a manual
# probe and Mojo has no Windows build, so do not widen this blindly.
platforms = ["linux-64"]

[tasks]
run = "mojo build src/main.mojo -o server -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./server"
build = "mojo build src/main.mojo -o server -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3"
cli = "mojo build tools/nova_cli.mojo -o nova-cli -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./nova-cli"
dev = "mojo build tools/nova_cli.mojo -o nova-cli -Xlinker -L$CONDA_PREFIX/lib -Xlinker -lpython3.14 -Xlinker -lsqlite3 && ./nova-cli serve --reload --entry src/main.mojo"

[dependencies]
python = ">=3.14,<3.15"
mojo = ">=1.2.0,<2"
nova = ">=%VERSION%,<%NEXT_MAJOR%"
watchdog = ">=6.0.0,<7"
"""

comptime _CLI_WRAPPER_TEMPLATE = '''"""Nova CLI for this project.

The published package has no `nova` binary, so this wrapper is built by the
project's `cli` task.  Run it with `pixi run cli make:model Probe title:String`
or `pixi run cli serve --doctor`.
"""
from std.sys import exit
from nova.cli.nova_cli import run_cli


def main() raises:
    exit(run_cli())
'''

comptime _RELOAD_HANDLER_TEMPLATE = '''"""Nova hot-reload file watcher."""

import time

from watchdog.events import FileSystemEventHandler


class NovaReloadHandler(FileSystemEventHandler):
    """Set the signal box when a .mojo file changes, with a debounce window."""

    DEBOUNCE_SECONDS = 1.0

    def __init__(self, signal_box: list):
        super().__init__()
        self._box = signal_box
        self._last_trigger = 0.0

    def _should_trigger(self, path: str) -> bool:
        if not path.endswith(".mojo"):
            return False
        now = time.monotonic()
        if now - self._last_trigger < self.DEBOUNCE_SECONDS:
            return False
        self._last_trigger = now
        return True

    def on_modified(self, event):
        if not event.is_directory and self._should_trigger(str(event.src_path)):
            print("Nova: file changed: " + str(event.src_path))
            self._box[0] = True

    def on_created(self, event):
        if not event.is_directory and self._should_trigger(str(event.src_path)):
            print("Nova: file created: " + str(event.src_path))
            self._box[0] = True
'''

comptime _MAIN_TEMPLATE = '''"""Application entry point for %NAME%.

Run::

    pixi install
    pixi run run

Dev::

    pixi run dev    # hot reload
"""

from std.os import getenv
from std.python import Python
from nova import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json
from app.models import User


def main() raises:
    var app = Nova()

    # NOVA_HOST / NOVA_PORT come from the launcher (nova serve --host/--port).
    var host = getenv("NOVA_HOST", "127.0.0.1")
    var port = Int(getenv("NOVA_PORT", "8080"))

    # ── Routes ──────────────────────────────────────

    def index(req: NovaRequest) raises -> Response:
        return json('{"message": "Welcome to %NAME%!"}')

    app.get("/", index)

    # ── Start ────────────────────────────────────────
    app.run(host, port)
'''

comptime _MODELS_TEMPLATE = '''"""Application models for %NAME%.

Add your models here::

    struct Post(NovaModel):
        var id: Int
        var title: String
        var body: String

        @staticmethod
        def table_name() -> String:
            return "posts"

        def values(self) raises -> PythonObject:
            var v = Python.list()
            _ = v.append(self.title)
            _ = v.append(self.body)
            return v

        @staticmethod
        def columns() raises -> PythonObject:
            var v = Python.list()
            _ = v.append("title")
            _ = v.append("body")
            return v
"""

from std.python import Python, PythonObject
from nova.orm import NovaModel


struct User(NovaModel):
    var id: Int
    var name: String
    var email: String

    def __init__(out self):
        self.id = 0
        self.name = ""
        self.email = ""

    @staticmethod
    def table_name() -> String:
        return "users"

    def values(self) raises -> PythonObject:
        var v = Python.list()
        _ = v.append(self.name)
        _ = v.append(self.email)
        return v

    @staticmethod
    def columns() raises -> PythonObject:
        var v = Python.list()
        _ = v.append("name")
        _ = v.append("email")
        return v
'''
