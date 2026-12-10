"""Guard the showcase page, submission template and navigation links."""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]


def main() -> int:
    errors: list[str] = []
    page = ROOT / "docs/showcase.md"
    template = ROOT / ".github/ISSUE_TEMPLATE/showcase.md"

    if not page.is_file():
        print("missing docs/showcase.md", file=sys.stderr)
        return 1
    text = page.read_text(encoding="utf-8")
    front = text.split("---\n", 2)[1] if text.startswith("---\n") else ""
    for key in ("title:", "description:"):
        if key not in front:
            errors.append(f"docs/showcase.md: front matter missing {key}")
    for heading in ("投稿入口", "案例模板", "已收录案例"):
        if heading not in text:
            errors.append(f"docs/showcase.md: missing section {heading}")
    if "issues/new?template=showcase.md" not in text:
        errors.append("docs/showcase.md: no submission link to showcase issue template")

    # Every case entry must declare its environment and versions. The page may
    # legitimately be empty until real submissions are verified; do not invent
    # placeholder cases just to make the check pass.
    cases = text.split("## 已收录案例", 1)[-1]
    for block in re.split(r"^###\s+", cases, flags=re.M)[1:]:
        if "环境" not in block or "版本" not in block:
            errors.append("docs/showcase.md: a case entry lacks 环境/版本 metadata")

    if not template.is_file():
        errors.append("missing .github/ISSUE_TEMPLATE/showcase.md")
    else:
        body = template.read_text(encoding="utf-8")
        for field in ("### 环境", "Nova 版本", "Mojo 版本", "迁移前后指标", "### 引语"):
            if field not in body:
                errors.append(f"showcase issue template: missing {field}")

    for nav in ("README.md", "docs/index.md"):
        body = (ROOT / nav).read_text(encoding="utf-8")
        if "showcase.md" not in body:
            errors.append(f"{nav}: no link to showcase.md")

    mkdocs = (ROOT / "mkdocs.yml").read_text(encoding="utf-8")
    if "showcase.md" not in mkdocs:
        errors.append("mkdocs.yml: showcase.md not in nav")

    if errors:
        print("Showcase docs drift:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print("Showcase docs in sync: template, submission link, nav entries")
    return 0


if __name__ == "__main__":
    sys.exit(main())
