"""Optional-dependency imports that fail with something actionable (V2-12).

Nova 有几个能力是靠**调用时才 import** 一个 Python 包实现的：Jinja2 模板、
旧 ``$2b$`` 哈希的 ``bcrypt``、以及 PG / MySQL 的两个驱动。这样做的原因见
`docs/plans/roadmap-v2.md` 的 V2-12 —— 不想让「装 nova」等于「装完一个
CPython 全家桶」，用不到的 Python 包不该进默认分发。

代价是缺失时的报错：作用在请求路径上的是 Python 原生
``ModuleNotFoundError``，HTTP 侧把它当成未知异常 → 500，既不说缺哪个包，
也不说怎么装。这组函数把那句话换成三段式：**缺什么 / 它负责什么 / 怎么装**。

行为边界（重要）：这里**只换错误信息**，不改变「有没有这个包」的结论 ——
装了照旧工作，没装的仍然在调用它的那一行失败，只是失败原因读得懂。这让
缺失提示与安装命令成为可以被断言的东西（见 `tests/test_optional_deps.mojo`）。
"""

from std.python import Python, PythonObject


# ── Message shape ──────────────────────────────────────────────────────


def missing_dependency_message(
    module: String, purpose: String, install: String
) -> String:
    """Build the actionable "this Python module is missing" message.

    Deliberately pure (no Python involved) so the wording is testable
    without uninstalling anything: the tests pin that all three pieces —
    module name, what it powers, how to install it — survive.

    Args:
        module: Python module name that could not be imported.
        purpose: What Nova needs it for (a phrase for humans).
        install: How to get it (``pixi add …`` / ``pip install …``).

    Returns:
        One-line message ready to be raised as ``Error``.
    """
    return (
        "nova: optional Python dependency '"
        + module
        + "' is not installed, so "
        + purpose
        + " is unavailable — install it with: "
        + install
    )


# ── Import gate ────────────────────────────────────────────────────────


def require_python_module(
    module: String, purpose: String, install: String
) raises -> PythonObject:
    """Import ``module``, replacing a bare ``ModuleNotFoundError``.

    Use at the point of use for every lazily-imported Python integration,
    so "missing optional dependency" reads as an instruction instead of a
    traceback. Modules already imported stay cheap: the import itself is a
    cached ``sys.modules`` lookup, this adds nothing on top of it.

    Args:
        module: Python module name.
        purpose: What Nova needs it for.
        install: How to get it.

    Returns:
        The imported module object.

    Raises:
        Error: When the module is missing — the message comes from
            :func:`missing_dependency_message` and carries the original
            Python error text after it.
    """
    try:
        var m = Python.import_module(module)
        return m
    except e:
        raise Error(
            missing_dependency_message(module, purpose, install)
            + " (original error: "
            + String(e)
            + ")"
        )
