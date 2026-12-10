"""Guard the SEO tutorial entry points and generated sitemap."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
TUTORIALS = (
    "docs/tutorial-first-api.md",
    "docs/tutorial-fastapi-migration.md",
    "docs/tutorial-agent-service.md",
)


def main() -> int:
    errors: list[str] = []
    mkdocs = (ROOT / "mkdocs.yml").read_text(encoding="utf-8")
    site = re.search(r"^site_url:\s*(\S+)\s*$", mkdocs, re.M)
    if not site:
        print("mkdocs.yml: missing site_url", file=sys.stderr)
        return 1
    base = site.group(1).rstrip("/") + "/"

    head = (ROOT / "overrides/main.html").read_text(encoding="utf-8")
    for needle in ('rel="canonical"', "og:description", "og:url", "twitter:card"):
        if needle not in head:
            errors.append(f"overrides/main.html: missing {needle}")

    robots = (ROOT / "docs/robots.txt").read_text(encoding="utf-8")
    if f"Sitemap: {base}sitemap.xml" not in robots:
        errors.append(f"docs/robots.txt: sitemap must be {base}sitemap.xml")

    with tempfile.TemporaryDirectory() as tmp:
        generated = pathlib.Path(tmp) / "sitemap.xml"
        subprocess.run(
            [sys.executable, str(ROOT / "scripts/gen_sitemap.py"), str(generated)],
            check=True,
            capture_output=True,
            text=True,
        )
        expected = generated.read_text(encoding="utf-8")
        actual = (ROOT / "docs/sitemap.xml").read_text(encoding="utf-8")
        if actual != expected:
            errors.append("docs/sitemap.xml is stale; run python3 scripts/gen_sitemap.py")

    for rel in TUTORIALS:
        path = ROOT / rel
        if not path.is_file():
            errors.append(f"missing tutorial: {rel}")
            continue
        text = path.read_text(encoding="utf-8")
        if not text.startswith("---\n"):
            errors.append(f"{rel}: missing YAML front matter")
        else:
            front = text.split("---\n", 2)[1]
            for key in ("title:", "description:"):
                if key not in front:
                    errors.append(f"{rel}: front matter missing {key}")
        if "English summary" not in text:
            errors.append(f"{rel}: missing English summary")
        if len(re.findall(r"\]\([A-Za-z0-9_./-]+\.md\)", text)) < 2:
            errors.append(f"{rel}: fewer than 2 internal article links")
        if "# nova-smoke" not in text:
            errors.append(f"{rel}: no compile-checked code block")
        slug = path.stem + "/"
        if f"{base}{slug}" not in actual:
            errors.append(f"{rel}: canonical URL missing from sitemap")

    for nav in ("README.md", "docs/index.md"):
        text = (ROOT / nav).read_text(encoding="utf-8")
        for rel in TUTORIALS:
            name = pathlib.Path(rel).name
            if name not in text:
                errors.append(f"{nav}: no link to {name}")

    if errors:
        print("SEO documentation drift:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print(f"SEO docs in sync: {len(TUTORIALS)} tutorials, sitemap + robots + meta")
    return 0


if __name__ == "__main__":
    sys.exit(main())
