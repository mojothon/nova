"""Server-side template rendering for Nova.

Two engines, one API:

1. **Flare built-in engine** — Zero-dependency, tag-based template engine
   (``{{ var }}``, ``{% if/for/block %}``) already available in Flare.
   Used via :class:`TemplateRegistry` and :func:`TemplateResponse.flare`.

2. **Jinja2 (Python interop)** — Full Jinja2 via ``jinja2`` package
   for advanced use-cases (filters, macros, includes, inheritance).

Usage::

    from nova.http.template import TemplateRegistry, TemplateResponse
    from flare.http.template import TemplateContext

    # --- Flare engine with registry ---
    var reg = TemplateRegistry()
    reg.add("hello", "Hello, {{ name }}!")
    var ctx = TemplateContext()
    ctx.set("name", "World")
    var resp = reg.render_response("hello", ctx)

    # --- Jinja2 ---
    var resp2 = TemplateResponse.jinja2_string(
        "Hello, {{ name }}!",
        {"name": "World"},
    )
"""

from std.collections import Dict
from std.python import Python, PythonObject

from flare.http import Response
from flare.http.template import (
    Template, TemplateContext, TemplateError,
)

from nova.core.optional_deps import require_python_module
from nova.http.responses import _string_to_bytes


# ── TemplateRegistry (Flare engine) ────────────────────────────────


struct TemplateRegistry(Movable):
    """In-memory registry of compiled Flare templates.

    Templates are added by name and can be re-rendered many times
    against different contexts.  :meth:`render_response` produces a
    ``text/html`` Response directly.
    """

    var _templates: Dict[String, Template]

    def __init__(out self):
        self._templates = Dict[String, Template]()

    def add(mut self, name: String, src: String) raises:
        """Compile *src* and store it under *name*.

        Raises:
            TemplateError: On parse error (unterminated var/tag, etc.).
        """
        var t = Template.compile(src)
        self._templates[name.copy()] = t^

    def add_file(mut self, name: String, filepath: String) raises:
        """Read ``filepath``, compile, and store under *name*."""
        var py_read = Python.evaluate("lambda p: open(p).read()")
        var content = String(py_read(PythonObject(filepath)))
        var t = Template.compile(content)
        self._templates[name.copy()] = t^

    def get(self, name: String) raises TemplateError -> Template:
        """Return a *copy* of a compiled template by name.

        The caller must ensure *name* was previously registered.
        Missing names raise ``TemplateError.UNKNOWN_NODE``.
        """
        try:
            return self._templates[name].copy()
        except _e:
            raise TemplateError(
                _variant=12,
                detail="template not found: " + name,
            )

    def render_response(
        mut self, name: String, mut ctx: TemplateContext, status: Int = 200,
    ) raises -> Response:
        """Render *name* and wrap in ``text/html`` Response."""
        var t = self.get(name)
        var html = t.render(ctx)
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason="OK")
        resp.headers.set("Content-Type", "text/html; charset=utf-8")
        resp.headers.set("Content-Length", String(len(body)))
        resp.body = body^
        return resp^

    def render_response_extending(
        mut self,
        child_name: String,
        parent_name: String,
        mut ctx: TemplateContext,
        status: Int = 200,
    ) raises -> Response:
        """Render child template that ``{% extends %}`` a parent."""
        var child = self.get(child_name)
        var parent = self.get(parent_name)
        var html = child.render_extending(ctx, parent)
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason="OK")
        resp.headers.set("Content-Type", "text/html; charset=utf-8")
        resp.headers.set("Content-Length", String(len(body)))
        resp.body = body^
        return resp^

    def load_dir(mut self, dir_path: String) raises:
        """Compile every ``.html`` file in *dir_path* into the registry.

        The file stem (without ``.html``) becomes the template name.
        Existing templates with the same name are overwritten.
        """
        var py_listdir = Python.evaluate("lambda d: __import__('os').listdir(d)")
        var py_join = Python.evaluate(
            "lambda d, f: __import__('os').path.join(d, f)"
        )
        var py_read = Python.evaluate("lambda p: open(p).read()")
        var py_isfile = Python.evaluate(
            "lambda p: __import__('os').path.isfile(p)"
        )

        var entries = py_listdir(PythonObject(dir_path))
        for i in range(len(entries)):
            var fname = String(entries[i])
            if not fname.endswith(".html"):
                continue
            var full = py_join(PythonObject(dir_path), entries[i])
            if Int(py=Python.int(py_isfile(full))) != 1:
                continue
            var name = String(fname[byte=0:fname.byte_length() - 5])
            var content = String(py_read(full))
            var t = Template.compile(content)
            self._templates[name.copy()] = t^


# ── TemplateResponse static builders ───────────────────────────────


struct TemplateResponse:
    """Namespace for template-to-Response conversion helpers.

    All methods are ``@staticmethod``.  Use through app integration
    when possible (``app.template_response(...)``), otherwise call
    the static methods directly.
    """

    @staticmethod
    def flare(
        src: String,
        mut ctx: TemplateContext,
        status: Int = 200,
    ) raises -> Response:
        """Compile and render an inline Flare template string."""
        var t = Template.compile(src)
        var html = t.render(ctx)
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason="OK")
        resp.headers.set("Content-Type", "text/html; charset=utf-8")
        resp.headers.set("Content-Length", String(len(body)))
        resp.body = body^
        return resp^

    @staticmethod
    def jinja2(
        template_path: String,
        context: PythonObject,
        status: Int = 200,
    ) raises -> Response:
        """Render a Jinja2 template file via Python interop.

        Requires ``jinja2`` in the Python environment — when it is absent the
        failure happens here with an install hint (see V2-12) instead of
        halfway through a render as an opaque 500.
        """
        _ = require_python_module(
            "jinja2",
            "Jinja2 template rendering",
            "pixi add jinja2 (or: pip install jinja2)",
        )
        var py_fn = Python.evaluate(
            "lambda path, ctx: __import__('jinja2').Environment("
            "    loader=__import__('jinja2').FileSystemLoader("
            "        __import__('os').path.dirname(path)))"
            ".get_template(__import__('os').path.basename(path))"
            ".render(**ctx)"
        )
        var html = String(py_fn(PythonObject(template_path), context))
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason="OK")
        resp.headers.set("Content-Type", "text/html; charset=utf-8")
        resp.headers.set("Content-Length", String(len(body)))
        resp.body = body^
        return resp^

    @staticmethod
    def jinja2_string(
        source: String,
        context: PythonObject,
        status: Int = 200,
    ) raises -> Response:
        """Render an inline Jinja2 template string.

        Args:
            source: Jinja2 template source string.
            context: Python ``dict`` of template variables.
            status: HTTP status code.

        Requires ``jinja2``; missing installs fail here with the instruction
        rather than inside the Python lambda.
        """
        _ = require_python_module(
            "jinja2",
            "Jinja2 template rendering",
            "pixi add jinja2 (or: pip install jinja2)",
        )
        var py_fn = Python.evaluate(
            "lambda src, ctx: __import__('jinja2').Template(src).render(**ctx)"
        )
        var html = String(py_fn(PythonObject(source), context))
        var body = _string_to_bytes(html)
        var resp = Response(status=status, reason="OK")
        resp.headers.set("Content-Type", "text/html; charset=utf-8")
        resp.headers.set("Content-Length", String(len(body)))
        resp.body = body^
        return resp^
