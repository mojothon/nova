"""Keep docs/comparison.md in sync with the raw benchmark result file."""

from __future__ import annotations

import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
RESULT = ROOT / "benchmarks/comparison/results/2026-12-10/results.json"
DOC = ROOT / "docs/comparison.md"
FRAMEWORKS = ("nova", "fastapi", "flask")


def main() -> int:
    errors: list[str] = []
    if not RESULT.is_file():
        print(f"missing raw result: {RESULT.relative_to(ROOT)}", file=sys.stderr)
        return 1
    if not DOC.is_file():
        print(f"missing comparison page: {DOC.relative_to(ROOT)}", file=sys.stderr)
        return 1

    data = json.loads(RESULT.read_text(encoding="utf-8"))
    doc = DOC.read_text(encoding="utf-8")

    for name in FRAMEWORKS:
        entry = data["frameworks"][name]
        needles = (
            f"{entry['requests_per_sec']:,.0f}",
            f"{entry['mean_ms']:.3f} ms",
            f"{entry['p99_ms']:.3f} ms",
            f"{entry['cold_start_ms']} ms",
        )
        for needle in needles:
            if needle not in doc:
                errors.append(f"{DOC.relative_to(ROOT)}: {name} result {needle!r} missing")

    for path in (ROOT / "README.md", ROOT / "docs/index.md", ROOT / "docs/benchmarks.md"):
        if "comparison.md" not in path.read_text(encoding="utf-8"):
            errors.append(f"{path.relative_to(ROOT)}: no link to comparison.md")

    raw = RESULT.parent
    for name in FRAMEWORKS:
        if not (raw / f"{name}.wrk.txt").is_file():
            errors.append(f"missing raw wrk log: {(raw / f'{name}.wrk.txt').relative_to(ROOT)}")

    if errors:
        print("benchmark documentation drift:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print(f"benchmark docs in sync: {len(FRAMEWORKS)} frameworks, 12 numbers")
    return 0


if __name__ == "__main__":
    sys.exit(main())
