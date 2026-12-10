"""Generate docs/sitemap.xml from mkdocs.yml nav (no third-party deps)."""

from __future__ import annotations

import pathlib
import re
import sys
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[1]
MKDOCS = ROOT / "mkdocs.yml"
OUTPUT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "docs/sitemap.xml"
NAV_LINE = re.compile(r"^\s*-\s+.+:\s+([A-Za-z0-9_./-]+\.md)\s*$")
SITE_URL = re.compile(r'^site_url:\s*(\S+)\s*$', re.M)


def main() -> int:
    text = MKDOCS.read_text(encoding="utf-8")
    match = SITE_URL.search(text)
    if not match:
        raise SystemExit("mkdocs.yml: missing site_url")
    base = match.group(1).rstrip("/") + "/"

    pages = []
    for line in text.splitlines():
        nav = NAV_LINE.match(line)
        if nav:
            pages.append(nav.group(1))
    if "index.md" not in pages:
        pages.insert(0, "index.md")

    ns = "http://www.sitemaps.org/schemas/sitemap/0.9"
    ET.register_namespace("", ns)
    urlset = ET.Element(f"{{{ns}}}urlset")
    for page in dict.fromkeys(pages):
        slug = "" if page == "index.md" else page[:-3] + "/"
        url = ET.SubElement(urlset, f"{{{ns}}}url")
        ET.SubElement(url, f"{{{ns}}}loc").text = base + slug
        ET.SubElement(url, f"{{{ns}}}changefreq").text = "monthly"
        ET.SubElement(url, f"{{{ns}}}priority").text = "1.0" if not slug else "0.7"

    xml = ET.tostring(urlset, encoding="unicode", xml_declaration=False)
    OUTPUT.write_text('<?xml version="1.0" encoding="UTF-8"?>\n' + xml + "\n", encoding="utf-8")
    print(f"wrote {OUTPUT}: {len(pages)} URLs")
    return 0


if __name__ == "__main__":
    sys.exit(main())
