#!/usr/bin/env python3
"""Nova V0.3 Benchmark Regression.

Runs a quick HTTP benchmark against the running server and fails if QPS
drops below a configurable threshold.  Designed for CI pre-merge gates.

Usage:
    # Run against running server (previous QPS as baseline)
    python3 tests/bench.py

    # Custom threshold
    python3 tests/bench.py --min-qps 10000

    # Baseline mode — record current QPS to a file
    python3 tests/bench.py --baseline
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


def run_bench(concurrency: int, total_requests: int) -> tuple[float, int, int]:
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
    return elapsed, qps, errors


def main():
    parser = argparse.ArgumentParser(description="Nova benchmark regression")
    parser.add_argument("--min-qps", type=int, default=DEFAULT_MIN_QPS,
                        help=f"Minimum acceptable QPS (default: {DEFAULT_MIN_QPS})")
    parser.add_argument("--concurrency", type=int, default=DEFAULT_CONCURRENCY,
                        help=f"Client concurrency (default: {DEFAULT_CONCURRENCY})")
    parser.add_argument("--requests", type=int, default=DEFAULT_REQUESTS,
                        help=f"Total requests (default: {DEFAULT_REQUESTS})")
    parser.add_argument("--baseline", action="store_true",
                        help="Record current QPS as baseline instead of checking")
    args = parser.parse_args()

    try:
        s = socket.create_connection((URL_HOST, URL_PORT), timeout=3)
        s.close()
    except Exception:
        print("ERROR: Server not reachable at", f"{URL_HOST}:{URL_PORT}")
        print("Start with: ./nova --workers 4")
        sys.exit(1)

    print(f"Benchmarking {URL_HOST}:{URL_PORT} with {args.concurrency} concurrent clients...")
    elapsed, qps, errors = run_bench(args.concurrency, args.requests)

    error_rate = errors / max(args.requests, 1) * 100
    print(f"  Duration:   {elapsed:.2f}s")
    print(f"  Requests:   {args.requests}")
    print(f"  QPS:        {qps}")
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

    # Compare with previous baseline if available
    if os.path.exists(BASELINE_FILE):
        with open(BASELINE_FILE) as f:
            baseline = json.load(f)
        prev_qps = baseline.get("qps", 0)
        if prev_qps > 0:
            drop_pct = (prev_qps - qps) / prev_qps * 100
            if drop_pct > 20:
                print(f"\nWARNING: QPS dropped {drop_pct:.1f}% from baseline ({prev_qps} → {qps})")
                # Still pass (not a hard fail), just warn
            else:
                print(f"  vs baseline: {drop_pct:.1f}% change (OK)")

    print(f"\nPASS: QPS {qps} meets threshold {args.min_qps}")
    sys.exit(0)


if __name__ == "__main__":
    main()
