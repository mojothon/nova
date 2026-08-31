#!/usr/bin/env python3
"""Nova Benchmark Regression.

Runs a quick HTTP benchmark against the running server and fails if QPS
drops below a configurable threshold.  Designed for CI pre-merge gates.

Measurement stability (avoids load-sensitive false positives):

- Warmup: a short burst of requests before the measured samples, so the
  server's worker threads and the client connection path are warm.
- Median-of-samples: the gate is evaluated on the MEDIAN QPS over N
  samples, not a single run — transient load spikes no longer trip it.
- Relative baseline: if a baseline was recorded with --baseline, a drop
  beyond --max-drop percent is a hard failure (catches real regressions
  even when the absolute threshold is loose).

Usage:
    # Run against running server (previous QPS as baseline)
    python3 tests/bench.py

    # Custom threshold
    python3 tests/bench.py --min-qps 10000

    # Baseline mode — record median QPS to a file (run in a quiet period)
    python3 tests/bench.py --baseline

    # Tune sampling: 5 samples of 15000 requests after 2000 warmup
    python3 tests/bench.py --samples 5 --requests 15000 --warmup 2000
"""

import argparse
import concurrent.futures as cf
import json
import os
import socket
import sys
import time

URL_HOST = "127.0.0.1"
URL_PORT = 8080
BASELINE_FILE = os.path.join(os.path.dirname(__file__), ".bench_baseline")

# Conservative minimum — production-grade server should easily exceed this
DEFAULT_MIN_QPS = 30000
DEFAULT_CONCURRENCY = 200
DEFAULT_REQUESTS = 10000
# 5 samples: with 1 spike out of 5, the median still reflects healthy runs.
DEFAULT_SAMPLES = 5
DEFAULT_WARMUP = 1000
# Hard-fail when the median QPS drops more than this much vs baseline.
DEFAULT_MAX_DROP_PCT = 30.0


def fetch(_) -> int:
    """Connect, send HTTP/1.0 GET /, read response, return status."""
    try:
        s = socket.create_connection((URL_HOST, URL_PORT), timeout=5)
        s.sendall(b"GET / HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
        s.recv(4096)
        s.close()
        return 200
    except Exception:
        return -1


def run_bench(concurrency: int, total_requests: int, label: str = "") -> tuple[float, int, int]:
    """Run benchmark and return (elapsed_s, qps, errors)."""
    t0 = time.monotonic()
    errors = 0

    with cf.ThreadPoolExecutor(max_workers=concurrency) as pool:
        futures = [pool.submit(fetch, i) for i in range(total_requests)]
        for f in cf.as_completed(futures):
            if f.result() != 200:
                errors += 1

    elapsed = time.monotonic() - t0
    qps = int(total_requests / elapsed)
    if label:
        print(f"  [{label}] {total_requests} req in {elapsed:.2f}s → {qps} QPS, {errors} errors")
    return elapsed, qps, errors


def median(values: list) -> float:
    """Median of a numeric list (sorted, middle value)."""
    ordered = sorted(values)
    n = len(ordered)
    return ordered[n // 2] if n % 2 == 1 else (ordered[n // 2 - 1] + ordered[n // 2]) / 2


def main():
    parser = argparse.ArgumentParser(description="Nova benchmark regression")
    parser.add_argument("--min-qps", type=int, default=DEFAULT_MIN_QPS,
                        help=f"Minimum acceptable median QPS (default: {DEFAULT_MIN_QPS})")
    parser.add_argument("--concurrency", type=int, default=DEFAULT_CONCURRENCY,
                        help=f"Client concurrency (default: {DEFAULT_CONCURRENCY})")
    parser.add_argument("--requests", type=int, default=DEFAULT_REQUESTS,
                        help=f"Total requests per sample (default: {DEFAULT_REQUESTS})")
    parser.add_argument("--samples", type=int, default=DEFAULT_SAMPLES,
                        help=f"Measured samples; median is used for gates (default: {DEFAULT_SAMPLES})")
    parser.add_argument("--warmup", type=int, default=DEFAULT_WARMUP,
                        help=f"Requests sent before sampling to warm up the server (default: {DEFAULT_WARMUP})")
    parser.add_argument("--max-drop", type=float, default=DEFAULT_MAX_DROP_PCT,
                        help=f"Hard-fail when median QPS drops >N%% vs baseline (default: {DEFAULT_MAX_DROP_PCT:.0f})")
    parser.add_argument("--baseline", action="store_true",
                        help="Record median QPS as baseline instead of checking")
    args = parser.parse_args()

    try:
        s = socket.create_connection((URL_HOST, URL_PORT), timeout=3)
        s.close()
    except Exception:
        print("ERROR: Server not reachable at", f"{URL_HOST}:{URL_PORT}")
        print("Start with: ./nova --workers 4")
        sys.exit(1)

    print(f"Benchmarking {URL_HOST}:{URL_PORT} with {args.concurrency} concurrent clients...")

    # Warmup: not counted toward the gate, filters startup/connection-path jitter.
    if args.warmup > 0:
        run_bench(args.concurrency, args.warmup, label="warmup")

    # Sampled measurement: gates evaluate the MEDIAN, so a transient load
    # spike in any single sample does not flip the result.
    qps_list, err_list = [], []
    for i in range(max(args.samples, 1)):
        _, q, e = run_bench(args.concurrency, args.requests, label=f"sample {i + 1}")
        qps_list.append(q)
        err_list.append(e)

    qps = int(median(qps_list))
    errors = int(median(err_list))
    error_rate = errors / max(args.requests, 1) * 100
    print(f"  Samples:    {len(qps_list)} (median used for gates)")
    print(f"  QPS:        {qps}  [{' '.join(map(str, qps_list))}]")
    print(f"  Errors:     {errors} ({error_rate:.1f}%)")

    if args.baseline:
        with open(BASELINE_FILE, "w") as f:
            json.dump({"qps": qps, "errors": errors, "concurrency": args.concurrency}, f)
        print(f"  Baseline saved to {BASELINE_FILE}")
        sys.exit(0)

    if qps < args.min_qps:
        print(f"\nFAIL: QPS {qps} below minimum threshold {args.min_qps}")
        sys.exit(1)

    if error_rate > 5.0:
        print(f"\nFAIL: Error rate {error_rate:.1f}% exceeds 5% threshold")
        sys.exit(1)

    # Relative baseline: catches real regressions even under machine noise,
    # independent of the absolute threshold.
    if os.path.exists(BASELINE_FILE):
        with open(BASELINE_FILE) as f:
            baseline = json.load(f)
        prev_qps = baseline.get("qps", 0)
        if prev_qps > 0:
            drop_pct = (prev_qps - qps) / prev_qps * 100
            if drop_pct > args.max_drop:
                print(f"\nFAIL: QPS dropped {drop_pct:.1f}% from baseline "
                      f"({prev_qps} → {qps}, limit {args.max_drop:.0f}%)")
                print("  Note: if the machine is under heavy load, re-record the "
                      "baseline in a quiet period (python3 tests/bench.py --baseline).")
                sys.exit(1)
            if drop_pct > 20:
                print(f"  vs baseline: {drop_pct:.1f}% drop from {prev_qps} (WARNING)")
            else:
                print(f"  vs baseline: {drop_pct:.1f}% change (OK)")

    print(f"\nPASS: QPS {qps} meets threshold {args.min_qps}")
    sys.exit(0)


if __name__ == "__main__":
    main()
