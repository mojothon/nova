"""Concurrent HTTPS driver for section 113 — one curl per client.

Why curl and not Python's ssl: a Python client driving *n* TLS
handshakes from *n* threads fails about 1.5% of them on this machine
with ``UNEXPECTED_MESSAGE`` / ``DECRYPTION_FAILED_OR_BAD_RECORD_MAC``.
That rate is independent of the server — a *serial* Nova server fails it
just as often, and curl-driven runs are 96/96 over the same server — so
it is a property of the probe, not of what is under test. A flaky probe
would make the assertion worthless, hence curl: one process per client,
which never reproduced it.
"""


def burst(port, path, n, timeout=10):
    """Fire *n* simultaneous GETs; return the list of HTTP status codes."""
    import subprocess

    url = "https://127.0.0.1:%d%s" % (port, path)
    procs = []
    for _ in range(n):
        procs.append(
            subprocess.Popen(
                [
                    "curl",
                    "-s",
                    "-k",
                    "-o",
                    "/dev/null",
                    "-w",
                    "%{http_code}",
                    "--max-time",
                    str(timeout),
                    url,
                ],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
        )
    codes = []
    for p in procs:
        out, _ = p.communicate()
        codes.append(out.decode("utf-8", "replace").strip())
    return codes


def body(port, path, timeout=10):
    """One GET, response body returned whole — for content assertions."""
    import subprocess

    url = "https://127.0.0.1:%d%s" % (port, path)
    out = subprocess.run(
        ["curl", "-s", "-k", "--max-time", str(timeout), url],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    return out.stdout.decode("utf-8", "replace")
