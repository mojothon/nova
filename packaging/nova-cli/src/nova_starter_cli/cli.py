"""Stdlib-only CLI for scaffolding a Nova app from the bundled starter."""

from __future__ import annotations

import argparse
import pathlib
import shutil
import sys

PACKAGE_VERSION = "0.1.0"
_TEMPLATE = pathlib.Path(__file__).resolve().parent / "template"
_OLD_WORKSPACE = 'name = "nova-starter"'


def copy_starter(name: str, path: str = ".") -> pathlib.Path:
    """Copy the bundled template to ``path/name`` and rename its workspace."""
    if not name or any(c in name for c in "/\\"):
        raise ValueError(f"invalid project name: {name!r}")
    parent = pathlib.Path(path).resolve()
    target = parent / name
    if target.exists():
        raise FileExistsError(f"{target} already exists")
    if not _TEMPLATE.is_dir():
        raise FileNotFoundError(f"bundled starter missing at {_TEMPLATE}")

    shutil.copytree(_TEMPLATE, target)

    manifest = target / "pixi.toml"
    text = manifest.read_text(encoding="utf-8")
    if _OLD_WORKSPACE not in text:
        raise RuntimeError("bundled pixi.toml has an unexpected workspace name")
    manifest.write_text(
        text.replace(_OLD_WORKSPACE, f'name = "{name}"', 1), encoding="utf-8"
    )

    readme = target / "README.md"
    readme.write_text(
        readme.read_text(encoding="utf-8").replace(
            "# Nova starter", f"# {name} (Nova starter)", 1
        ),
        encoding="utf-8",
    )
    return target


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="nova-starter")
    parser.add_argument(
        "--version", action="version", version=f"nova-starter-cli {PACKAGE_VERSION}"
    )
    sub = parser.add_subparsers(dest="command", required=True)
    new = sub.add_parser("new", help="copy the starter template")
    new.add_argument("name", help="project directory name")
    new.add_argument("--path", default=".", help="parent directory (default: .)")
    args = parser.parse_args(argv)

    if args.command == "new":
        try:
            target = copy_starter(args.name, args.path)
        except (ValueError, FileExistsError, FileNotFoundError, RuntimeError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        print(f"Created {target}")
        print(f"Next: cd {target} && pixi install && pixi run dev")
    return 0
