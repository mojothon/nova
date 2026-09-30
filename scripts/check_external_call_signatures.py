#!/usr/bin/env python3
"""Fail if one C symbol is bound twice with different ``external_call`` shapes.

Mojo keys ``external_call`` by *symbol name* plus its lowered signature, so a
second binding of the same libc symbol with a different shape is not a
link-time surprise — it is a compile error::

    std/ffi/__init__.mojo: error: existing function with conflicting signature
    std/ffi/__init__.mojo: error: failed to legalize operation
        'pop.external_call' that was explicitly marked illegal

It only fires once both bindings reach one compilation unit, which is how it
can lie dormant for months: each unit importing one of them compiles fine,
and only a unit pulling in both breaks. Nova hit exactly that with ``mmap``
(bound as ``Int64`` by the cache/trace arenas and as a pointer by
``graceful``): fine everywhere the test suite looked, fatal the moment
``app.run()`` reached both. Hence this check rather than relying on the tests.

A binding is compared on three things:

* the **return type** — the first type after the symbol name;
* the **declared argument types** — the rest of the comma-separated type list
  inside the brackets (the pointer-vs-integer distinction lives here);
* the **arity** of the call, counting for real: a trailing comma does not add
  an argument (that false positive is why this is not a naive ``comma + 1``).

Types are normalised before comparison, because several spellings lower to
the same thing — verified by compiling, not by assuming:

* ``c_int`` ≡ ``Int32``, ``c_size_t`` ≡ ``UInt64``, ``c_long`` ≡ ``Int64``;
* every ``Pointer[...]`` whatever its element type or origin lowers to
  ``pointer<none>`` (the compiler's own wording, seen in the error above);
* per-file ``comptime`` aliases (each module defines ``_OpaquePtr`` itself)
  are resolved, so two files writing the same type differently agree.

Usage:
    python3 scripts/check_external_call_signatures.py

Exit codes:
    0 — every symbol is bound with one shape
    1 — at least one divergence (printed with both call sites)
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

HEAD = re.compile(r"external_call\[")
SYMBOL = re.compile(r'\s*"([A-Za-z_][A-Za-z0-9_]*)"\s*,?(.*)', re.DOTALL)
POINTER = re.compile(r"^(?:Pointer|UnsafePointer|AnyPointer)\[")
ALIAS_DEF = re.compile(
    r"^comptime\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*$", re.MULTILINE
)

# Type spellings that lower to something Mojo already has a name for. Each
# pair was confirmed by compiling a file that binds one symbol both ways.
STD_ALIASES = {
    "c_int": "Int32",
    "c_size_t": "UInt64",
    "c_ssize_t": "Int64",
    "c_long": "Int64",
    "c_ulong": "UInt64",
}


def matching_bracket(src: str, open_idx: int) -> int:
    """Return the index of the bracket closing the one at *open_idx*."""
    depth = 0
    i = open_idx
    while i < len(src):
        if src[i] == "[":
            depth += 1
        elif src[i] == "]":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def real_arity(src: str, open_idx: int) -> int:
    """Count the call's top-level arguments, ignoring a trailing comma."""
    slots = [False]  # whether each argument slot holds anything but whitespace
    depth = 0
    i = open_idx  # points at the call's own '('
    while i < len(src):
        c = src[i]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth == 0:
                break
        elif c == '"' and depth == 1:
            i = src.find('"', i + 1)
            if i < 0:
                break
        elif c == "," and depth == 1:
            slots.append(False)
            i += 1
            continue
        elif depth >= 1 and not c.isspace():
            slots[-1] = True
        i += 1
    # A trailing comma leaves an empty last slot: drop it rather than
    # counting it as an argument (navely counting `comma + 1` reports one
    # argument too many for the formatted multi-line calls).
    if len(slots) > 1 and not slots[-1]:
        slots.pop()
    return len(slots)


def normalise(ty: str, aliases: dict[str, str]) -> str:
    """Map a type to the class it lowers into, resolving aliases."""
    stripped = re.sub(r"\s+", "", ty)
    if POINTER.match(stripped):
        return "POINTER"
    # Function types keep their shape, but any alias inside them still has to
    # be resolved (``def(_OpaquePtr) thin -> _OpaquePtr`` × the same aliased
    # differently in each file are one type).
    if "->" in stripped or stripped.startswith("def("):
        for name in sorted(aliases, key=len, reverse=True):
            stripped = re.sub(rf"\b{re.escape(name)}\b", aliases[name], stripped)
        return stripped
    return STD_ALIASES.get(stripped, aliases.get(stripped, stripped))


def split_types(body: str) -> list[str]:
    """Split an ``external_call`` type list on its top-level commas."""
    parts: list[str] = []
    depth = 0
    current = ""
    for c in body:
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
        if c == "," and depth == 0:
            parts.append(current.strip())
            current = ""
            continue
        current += c
    if current.strip():
        parts.append(current.strip())
    return [p for p in parts if p]


def bindings(src: str, aliases: dict[str, str]):
    """Yield ``(symbol, shape, position)`` for every ``external_call``."""
    for head in HEAD.finditer(src):
        close = matching_bracket(src, head.end() - 1)
        if close < 0:
            continue
        body = src[head.end() : close]
        sym_m = SYMBOL.match(body)
        if not sym_m:
            continue
        declared = split_types(sym_m.group(2))
        j = close + 1
        while j < len(src) and src[j].isspace():
            j += 1
        arity = real_arity(src, j) if j < len(src) and src[j] == "(" else -1
        shape = (
            normalise(declared[0], aliases) if declared else "<inferred>",
            tuple(normalise(t, aliases) for t in declared[1:]),
            arity,
        )
        yield sym_m.group(1), shape, head.start()


def main() -> int:
    root = Path(__file__).resolve().parent.parent
    shapes: dict[str, dict[tuple, list[str]]] = {}

    for path in sorted((root / "src/nova").rglob("*.mojo")):
        src = path.read_text()
        # Each module defines its own pointer aliases; without resolving them
        # two files writing one type two ways look like a divergence.
        aliases = {
            name: normalise(value.strip(), STD_ALIASES)
            for name, value in ALIAS_DEF.findall(src)
        }
        for sym, shape, pos in bindings(src, aliases):
            line = src.count("\n", 0, pos) + 1
            shapes.setdefault(sym, {}).setdefault(shape, []).append(
                f"{path.relative_to(root)}:{line}"
            )

    diverging = {s: sites for s, sites in shapes.items() if len(sites) > 1}
    if not diverging:
        print(f"OK: {len(shapes)} external_call symbol(s), every one bound once")
        return 0

    print("FAIL: these C symbols are bound with more than one shape")
    print("      (same symbol name + different signature ⇒ compile error")
    print("       `existing function with conflicting signature` as soon as")
    print("       both sites land in one compilation unit):")
    for sym, sites in sorted(diverging.items()):
        print(f"\n  {sym}")
        for shape, locs in sorted(sites.items()):
            ret, args, arity = shape
            declared = f", arg types {args}" if args else ""
            print(f"    -> returns {ret}{declared}, {arity} arg(s):")
            for loc in locs:
                print(f"         {loc}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
