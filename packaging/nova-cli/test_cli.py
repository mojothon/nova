"""Run with: python3 packaging/nova-cli/test_cli.py (repo root)."""

from __future__ import annotations

import pathlib
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE / "src"))

from nova_starter_cli import main
from nova_starter_cli.cli import PACKAGE_VERSION, copy_starter


def _relative_files(root: pathlib.Path) -> dict[str, bytes]:
    return {
        str(p.relative_to(root)): p.read_bytes()
        for p in sorted(root.rglob("*"))
        if p.is_file()
    }


def test_copy_and_rename() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        rc = main(["new", "probe", "--path", tmp])
        assert rc == 0, rc
        target = pathlib.Path(tmp) / "probe"
        assert (target / "src/main.mojo").is_file()
        manifest = (target / "pixi.toml").read_text(encoding="utf-8")
        assert 'name = "probe"' in manifest, manifest
        assert 'name = "nova-starter"' not in manifest, manifest
        assert (target / "README.md").read_text(encoding="utf-8").startswith(
            "# probe (Nova starter)"
        )


def test_bundled_template_matches_repo_template() -> None:
    bundled = HERE / "src/nova_starter_cli/template"
    source = ROOT / "templates/starter"
    assert _relative_files(bundled) == _relative_files(source), (
        "packaged starter drifted from templates/starter; copy it again"
    )


def test_errors_are_exit_code_2() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        assert copy_starter("probe", tmp).is_dir()
        assert main(["new", "probe", "--path", tmp]) == 2
        assert main(["new", "bad/name", "--path", tmp]) == 2


if __name__ == "__main__":
    assert PACKAGE_VERSION == "0.1.0"
    test_bundled_template_matches_repo_template()
    test_copy_and_rename()
    test_errors_are_exit_code_2()
    print("nova-starter cli ok")
