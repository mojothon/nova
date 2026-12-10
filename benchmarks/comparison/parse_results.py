"""Aggregate wrk logs from benchmarks/comparison/run.sh into results.json."""

from __future__ import annotations

import json
import os
import pathlib
import platform
import re
import subprocess
import sys

FRAMEWORKS = ("nova", "fastapi", "flask")


def _read_text(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


def _wrk_version() -> str:
    proc = subprocess.run(["wrk", "-v"], capture_output=True, text=True)
    text = proc.stdout + proc.stderr
    match = re.search(r"wrk\s+([^\s\[]+)", text)
    return match.group(1) if match else "unknown"


def _cpu_model() -> str:
    try:
        for line in _read_text(pathlib.Path("/proc/cpuinfo")).splitlines():
            if line.startswith("model name"):
                return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or "unknown"


def _parse_wrk(path: pathlib.Path) -> dict[str, float]:
    text = _read_text(path)
    rps = re.search(r"Requests/sec:\s+([0-9.]+)", text)
    p99 = re.search(r"P99_MS:\s+([0-9.]+)", text)
    mean = re.search(r"MEAN_MS:\s+([0-9.]+)", text)
    if not (rps and p99 and mean):
        raise SystemExit(f"incomplete wrk output in {path}")
    return {
        "requests_per_sec": float(rps.group(1)),
        "p99_ms": float(p99.group(1)),
        "mean_ms": float(mean.group(1)),
    }


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        raise SystemExit("usage: parse_results.py OUT_DIR")
    out = pathlib.Path(argv[1]).resolve()
    root = out.parents[3]

    pkg_lines = [
        line.strip()
        for line in _read_text(out / "python-packages.txt").splitlines()
        if "==" in line
    ]
    packages = dict(line.split("==", 1) for line in pkg_lines)

    result = {
        "date": out.name,
        "environment": {
            "cpu": _cpu_model(),
            "os": platform.platform(),
            "wrk": _wrk_version(),
            "nova_version": _read_text(root / "VERSION").strip(),
            "python_sidecar": {
                name: packages.get(name, "unknown")
                for name in ("fastapi", "uvicorn", "Flask", "waitress", "pydantic", "starlette")
            },
            "load": {
                "threads": int(os.environ.get("THREADS", 8)),
                "connections": int(os.environ.get("CONNS", 64)),
                "duration": os.environ.get("DURATION", "10s"),
                "path": "/health",
            },
        },
        "frameworks": {},
    }

    for name in FRAMEWORKS:
        entry = _parse_wrk(out / f"{name}.wrk.txt")
        entry["cold_start_ms"] = int(_read_text(out / f"{name}.cold_ms").strip())
        result["frameworks"][name] = entry

    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
