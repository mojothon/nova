"""Interpreter facts the CLI needs, read defensively.

Shared by the doctor (which reports them) and the runner (which builds
against them).  Every accessor swallows failures and returns an "empty"
answer: the CLI must be usable when the embedded interpreter is exactly
what is broken, so asking a question must never be fatal.

Reading these values costs one ``sys`` attribute lookup each — used at
CLI start-up only, never per request.
"""

from std.python import Python


def py_version() -> String:
    """``sys.version`` or empty when CPython cannot be reached."""
    try:
        return String(Python.import_module("sys").version)
    except:
        return ""


def py_executable() -> String:
    """``sys.executable`` or empty."""
    try:
        return String(Python.import_module("sys").executable)
    except:
        return ""


def py_prefix() -> String:
    """``sys.prefix`` or empty."""
    try:
        return String(Python.import_module("sys").prefix)
    except:
        return ""


def py_version_part(index: Int) -> Int:
    """``sys.version_info[index]`` or ``0``.

    ``0`` means "unknown", and every caller must treat that as a
    failure — a tool that could not read the version has no business
    claiming the version is fine.
    """
    try:
        return Int(py=Python.import_module("sys").version_info[index])
    except:
        return 0


def link_flags() -> String:
    """``-Xlinker`` flags that put the embedded libpython on the path.

    The Mojo toolchain does not add the interpreter's own ``lib``
    directory to the linker search path, so linking a server binary
    ends in ``undefined reference to PyGILState_Ensure`` unless these
    flags are passed.  The path is derived from the interpreter we are
    actually running against, so it stays correct after an upgrade.
    """
    var prefix = py_prefix()
    var major = py_version_part(0)
    var minor = py_version_part(1)
    if prefix.byte_length() == 0 or major == 0:
        return ""
    return (
        " -Xlinker -L" + prefix + "/lib -Xlinker -lpython"
        + String(major) + "." + String(minor)
    )
