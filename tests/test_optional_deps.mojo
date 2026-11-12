"""Unit tests for ``nova.core.optional_deps`` (V2-12).

Validates:
- The missing-dependency message carries all three pieces: which module,
  what it powers, how to install it.
- A missing module fails with that instruction instead of leaking Python's
  bare ``ModuleNotFoundError`` up to whoever called the feature.
- A *present* module is returned usable — the gate must not break the
  happy path for anyone who does have the package installed.

Why any of this is asserted: these two functions are the whole reason V2-12
can claim "optional" instead of "optional until something 500s". The words
are the feature, so they get pinned.
"""

from std.python import Python, PythonObject
from nova.testing.check import check
from nova.core.optional_deps import (
    missing_dependency_message,
    require_python_module,
)


# ═══════════════════════════════════════════════════════════════════════
# Test 1: message shape
# ═══════════════════════════════════════════════════════════════════════


def test_message_carries_all_three_pieces() raises:
    var msg = missing_dependency_message(
        "jinja2", "Jinja2 template rendering", "pixi add jinja2 (or: pip install jinja2)"
    )
    check(msg.find("'jinja2'") >= 0, "names the module: " + msg)
    check(msg.find("Jinja2 template rendering") >= 0, "says what it powers: " + msg)
    check(msg.find("pixi add jinja2") >= 0, "says how to install: " + msg)


# ═══════════════════════════════════════════════════════════════════════
# Test 2: missing module → instruction, not traceback
# ═══════════════════════════════════════════════════════════════════════


def test_message_frame_and_original_error_text() raises:
    """The three pieces are pinned; the framing around them is not.

    The message is one contract sentence: a prefix that names nova,
    the "is not installed" phrase, the "install it with" directive —
    and the raise path must keep the *original Python error text*,
    not just the words "original error".
    """
    var msg = missing_dependency_message(
        "jinja2", "Jinja2 template rendering", "pixi add jinja2"
    )
    check(
        msg.find("nova: optional Python dependency") == 0,
        "the message opens by naming nova: " + msg,
    )
    check(
        msg.find("is not installed") >= 0,
        "the message says 'is not installed': " + msg,
    )
    check(
        msg.find("install it with:") >= 0,
        "the install directive is spelled out: " + msg,
    )

    var caught = ""
    try:
        _ = require_python_module(
            "nova_no_such_module_404", "a feature", "pixi add it"
        )
    except e:
        caught = String(e)
    check(
        caught.find("No module named") >= 0,
        "the original Python error text survives: " + caught,
    )


def test_missing_module_fails_with_instruction() raises:
    var caught = ""
    try:
        _ = require_python_module(
            "nova_no_such_module_404",
            "some optional feature",
            "pixi add nova-no-such-module",
        )
    except e:
        caught = String(e)

    check(caught.find("'nova_no_such_module_404'") >= 0, "names the module: " + caught)
    check(caught.find("some optional feature") >= 0, "says what it powers: " + caught)
    check(caught.find("pixi add nova-no-such-module") >= 0, "says how to install: " + caught)
    check(caught.find("original error") >= 0, "keeps the original Python error: " + caught)


# ═══════════════════════════════════════════════════════════════════════
# Test 3: present module still comes back usable
# ═══════════════════════════════════════════════════════════════════════


def test_present_module_is_returned_usable() raises:
    var js = require_python_module("json", "JSON encoding", "part of CPython")
    check(String(js.dumps(PythonObject(1))) == "1", "returned module must be usable")


# ═══════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════


def main() raises:
    var total = 0
    var passed = 0

    var tests = List[String]()
    tests.append("test_message_carries_all_three_pieces")
    tests.append("test_missing_module_fails_with_instruction")
    tests.append("test_present_module_is_returned_usable")
    tests.append("test_message_frame_and_original_error_text")

    for i in range(len(tests)):
        var name = tests[i]
        total += 1
        try:
            if name == "test_message_carries_all_three_pieces":
                test_message_carries_all_three_pieces()
            elif name == "test_missing_module_fails_with_instruction":
                test_missing_module_fails_with_instruction()
            elif name == "test_present_module_is_returned_usable":
                test_present_module_is_returned_usable()
            elif name == "test_message_frame_and_original_error_text":
                test_message_frame_and_original_error_text()
            passed += 1
            print("  PASS " + name)
        except e:
            print("  FAIL " + name + ": " + String(e))

    print("")
    print(String(passed) + "/" + String(total) + " tests passed")
    if passed < total:
        raise Error("Some tests FAILED")
