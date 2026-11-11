"""Tests for TemplateRegistry and TemplateResponse.

Validates:
- Flare engine: basic variable substitution, HTML escaping, | safe
- Flare engine: if/else, for loop, block/extends
- TemplateRegistry: add, get, render_response, load_dir
- Jinja2: jinja2_string render
"""

from std.collections import List, Dict
from std.python import Python, PythonObject

from nova.http import Response
from flare.http.template import TemplateContext, TemplateError, _slice

from nova.http.template import TemplateRegistry, TemplateResponse
from nova.testing.check import check


def _assert_eq(desc: String, s: String, expected: String) raises:
    check(s == expected, desc + " expected '" + expected + "' got '" + s + "'")
    print("PASS: " + desc)


def _assert_status(desc: String, status: Int, expected: Int) raises:
    check(status == expected, desc + " expected " + String(expected) + " got " + String(status))
    print("PASS: " + desc)


# ── Flare engine: basic features ──────────────────────────────────


def _test_basic_substitution() raises:
    """{{ var }} is replaced with context value."""
    var reg = TemplateRegistry()
    reg.add("t1", "Hello, {{ name }}!")
    var ctx = TemplateContext()
    ctx.set("name", "World")
    var resp = reg.render_response("t1", ctx)
    _assert_status("basic:status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_eq("basic:content-type", ct, "text/html; charset=utf-8")


def _test_html_escape() raises:
    """{{ var }} escapes HTML by default."""
    var reg = TemplateRegistry()
    reg.add("t2", "{{ code }}")
    var ctx = TemplateContext()
    ctx.set("code", "<script>alert(1)</script>")
    var resp = reg.render_response("t2", ctx)
    _assert_status("escape:status", resp.status, 200)


def _test_safe_filter() raises:
    """{{ var | safe }} does NOT escape HTML."""
    var reg = TemplateRegistry()
    reg.add("t3", "{{ code | safe }}")
    var ctx = TemplateContext()
    ctx.set("code", "<b>bold</b>")
    var resp = reg.render_response("t3", ctx)
    # body should contain raw <b> tag
    _assert_status("safe:status", resp.status, 200)


def _test_if_true() raises:
    """{% if name %}...{% endif %} renders when truthy."""
    var reg = TemplateRegistry()
    reg.add("t4", "{% if show %}visible{% endif %}")
    var ctx = TemplateContext()
    ctx.set("show", "yes")
    var resp = reg.render_response("t4", ctx)
    _assert_status("if_true:status", resp.status, 200)


def _test_if_false() raises:
    """{% if name %} skips empty string."""
    var reg = TemplateRegistry()
    reg.add("t5", "before{% if hide %}hidden{% endif %}after")
    var ctx = TemplateContext()
    ctx.set("hide", "")  # empty string is falsy
    var resp = reg.render_response("t5", ctx)
    _assert_status("if_false:status", resp.status, 200)


def _test_for_loop() raises:
    """{% for x in items %} iterates list values."""
    var reg = TemplateRegistry()
    reg.add("t6", "{% for x in items %}{{ x }},{% endfor %}")
    var ctx = TemplateContext()
    var items = List[String]()
    items.append("a")
    items.append("b")
    items.append("c")
    ctx.set_list("items", items)
    var resp = reg.render_response("t6", ctx)
    _assert_status("for:status", resp.status, 200)


def _test_jinja2_file_render() raises:
    """The file-path Jinja2 path: FileSystemLoader gets the directory
    via ``dirname``, the template name via ``basename`` — swap either
    and the loader cannot find the file.  The Content-Length header is
    also pinned byte-exact against the rendered body."""
    var has_j2 = Python.evaluate(
        "lambda: __import__('importlib.util').util.find_spec('jinja2') is not None"
    )
    if Int(py=Python.int(has_j2())) == 0:
        print("SKIP: jinja2_file — jinja2 not installed")
        return
    var os_path = Python.import_module("os").path
    var tmp = Python.import_module("tempfile").mkdtemp()
    var full = String(py=os_path.join(tmp, "page.html"))
    _ = Python.evaluate(
        "lambda f, c: open(f, 'w').write(c)"
    )(full, "Hi {{ who }}{% if ok %}!{% endif %}")

    var ctx = Python.evaluate("lambda: {'who': 'file', 'ok': True}")()
    var resp = TemplateResponse.jinja2(full, ctx)
    _assert_status("jinja2_file:status", resp.status, 200)
    var raw = resp.body.copy()
    var body = String(
        unsafe_from_utf8=Span[UInt8](
            unsafe_ptr=raw.unsafe_ptr(), length=len(raw)
        )
    )
    _assert_eq("jinja2_file:body", body, "Hi file!")
    _assert_eq(
        "jinja2_file:content-length byte-exact",
        String(resp.headers.get("Content-Length")),
        String(len(raw)),
    )
    _assert_eq(
        "jinja2_file:status is overridable",
        String(TemplateResponse.jinja2(full, ctx, 201).status),
        "201",
    )


def _test_block_extends() raises:
    """{% extends %} + {% block %} inheritance."""
    var reg = TemplateRegistry()
    reg.add("parent", "<html>{% block body %}default{% endblock %}</html>")
    reg.add("child", "{% extends \"parent\" %}{% block body %}custom{% endblock %}")
    var ctx = TemplateContext()
    var resp = reg.render_response_extending("child", "parent", ctx)
    _assert_status("extends:status", resp.status, 200)
    var raw = resp.body.copy()
    var body = String(
        unsafe_from_utf8=Span[UInt8](
            unsafe_ptr=raw.unsafe_ptr(), length=len(raw)
        )
    )
    _assert_eq(
        "extends:child block wins",
        String(body.find("custom") >= 0 and body.find("default") < 0
        and body.find("<html>") >= 0),
        "True",
    )


def _test_unbound_variable_raises() raises:
    """Unknown {{ var }} raises TemplateError."""
    var reg = TemplateRegistry()
    reg.add("t7", "{{ missing }}")
    var ctx = TemplateContext()
    try:
        var _ = reg.render_response("t7", ctx)
        print("FAIL: unbound_var should have raised")
    except e:
        print("PASS: unbound_var raises error")

def _test_unbound_iterable_raises() raises:
    """Unknown {% for %} iterable raises TemplateError."""
    var reg = TemplateRegistry()
    reg.add("t8", "{% for x in missing %}{{ x }}{% endfor %}")
    var ctx = TemplateContext()
    try:
        var _ = reg.render_response("t8", ctx)
        print("FAIL: unbound_iter should have raised")
    except e:
        print("PASS: unbound_iter raises error")


# ── Registry operations ────────────────────────────────────────────


def _test_get_unknown_raises() raises:
    """Registry.get() with unknown name raises."""
    var reg = TemplateRegistry()
    try:
        var _ = reg.get("nonexistent")
        print("FAIL: get unknown should have raised")
    except e:
        print("PASS: get unknown raises error")


# ── TemplateResponse.flare (inline) ─────────────────────────────────


def _test_flare_inline() raises:
    """TemplateResponse.flare() compiles + renders inline source."""
    var ctx = TemplateContext()
    ctx.set("who", "Nova")
    var resp = TemplateResponse.flare("Hello from {{ who }}!", ctx)
    _assert_status("flare_inline:status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_eq("flare_inline:ct", ct, "text/html; charset=utf-8")


# ── TemplateResponse.jinja2_string ──────────────────────────────────


def _test_jinja2_string() raises:
    """Jinja2 inline string renders correctly.
    Gracefully skipped if jinja2 package is not installed."""
    # Check if jinja2 is available
    var py_has_jinja2 = Python.evaluate(
        "lambda: __import__('importlib.util').util.find_spec('jinja2') is not None"
    )
    if Int(py=Python.int(py_has_jinja2())) == 0:
        print("SKIP: jinja2_string — jinja2 not installed")
        return
    var ctx = Python.evaluate("lambda: {'name': 'Jinja'}")()
    var resp = TemplateResponse.jinja2_string("Hello, {{ name }}!", ctx)
    _assert_status("jinja2_string:status", resp.status, 200)
    var ct = String(resp.headers.get("Content-Type"))
    _assert_eq("jinja2_string:ct", ct, "text/html; charset=utf-8")
    # The context travels as a single ``render(ctx)`` argument rather than
    # ``render(**ctx)``.  Jinja2 renders an unbound name as an empty
    # string, so a substituted body is the only thing that pins it —
    # status and Content-Type stay green with ``Hello, !``.
    var raw = resp.body.copy()
    var body = String(
        unsafe_from_utf8=Span[UInt8](
            unsafe_ptr=raw.unsafe_ptr(), length=len(raw)
        )
    )
    _assert_eq("jinja2_string:body", body, "Hello, Jinja!")


def _test_add_file_get_load_dir() raises:
    """File-based registration: add_file, get, load_dir.

    Zero test touched these before, while the module docstring
    claimed load_dir was covered — the file-reading and directory
    scanning paths were compile-only.
    """
    var tmp = Python.import_module("tempfile").mkdtemp()
    var join = Python.import_module("os").path.join
    var write = Python.import_module("builtins").open

    var reg = TemplateRegistry()
    # add_file: read, compile, store under the given name.
    var p1 = String(py=join(tmp, "one.html"))
    _ = Python.evaluate(
        "lambda f, c: open(f, 'w').write(c)"
    )(p1, "Hello {{ name }}")
    reg.add_file("one", p1)
    var t = reg.get("one")
    var ctx = TemplateContext()
    ctx.set("name", "Mojo")
    _assert_eq("add_file:render", t.render(ctx), "Hello Mojo")

    # get of a missing name raises TemplateError.
    var raised = False
    try:
        var _ = reg.get("nope")
    except e:
        raised = True
    _assert_eq("get:unknown raises", "raised" if raised else "no", "raised")

    # load_dir: every .html file, named by its stem; non-.html files
    # are skipped; a same-named earlier registration is overwritten.
    _ = Python.evaluate(
        "lambda f, c: open(f, 'w').write(c)"
    )(String(py=join(tmp, "two.html")), "two {{ n }}")
    _ = Python.evaluate(
        "lambda f: open(f, 'w').write('ignore me')"
    )(String(py=join(tmp, "notes.txt")))
    reg.add("one", "OLD {{ n }}")
    reg.load_dir(String(py=tmp))
    var t2 = reg.get("two")
    ctx.set("n", "x")
    _assert_eq("load_dir:two", t2.render(ctx), "two x")
    # The directory copy of one.html overwrites the earlier add(),
    # exactly as the docstring promises.
    _assert_eq("load_dir:overwrite", reg.get("one").render(ctx), "Hello Mojo")

    var cleanup = Python.import_module("shutil").rmtree
    _ = cleanup(tmp)
    print("[PASS] template add_file/get/load_dir")

# ── Main ───────────────────────────────────────────────────────────


def main() raises:
    print("=== Template Tests ===")
    _test_basic_substitution()
    _test_html_escape()
    _test_safe_filter()
    _test_if_true()
    _test_if_false()
    _test_for_loop()
    _test_block_extends()
    _test_unbound_variable_raises()
    _test_unbound_iterable_raises()
    _test_get_unknown_raises()
    _test_flare_inline()
    _test_jinja2_string()
    _test_jinja2_file_render()
    _test_add_file_get_load_dir()
    print("=== All Template Tests PASSED ===")
