# ── Agent — parallel tool executor (internal) ───────────────────────
# MCP ``tools/call`` fan-out over Python threads plus raw-byte helpers.
# Split out of ``agent.mojo`` (architecture debt #4: god-file cleanup).

from std.collections import List
from std.memory import unsafe_memcpy
from std.python import Python, PythonObject


comptime PARALLEL_MAX_WORKERS = 32
"""Upper bound on Python worker threads per fan-out batch.

The pool used to be sized ``len(reqs)`` — caller input — so a 200-call
batch started 200 threads.  ``http.client`` releases the GIL only during
socket I/O, so beyond a few dozen concurrent connections the extra
threads buy latency jitter rather than throughput.
"""


def _parallel_call_tools_code() -> String:
    """The Python source behind :func:`_parallel_call_tools`.

    Exposed separately so the test suite can pin the transport contract
    (scheme branch, auth header, worker-pool bound) without driving a live
    HTTPS server — a real TLS round-trip needs a certificate and is out of
    scope.

    The worker must mirror the sequential path (``mcp/client.mojo``):
    ``Authorization: Bearer`` when the endpoint carries a token, and
    ``HTTPSConnection`` for ``https://`` URLs — the parallel path used
    to do neither, so authenticated or TLS endpoints simply failed
    when ``parallel_tools=True``.
    """
    return String(
        "def _go(reqs, proto):\n"
        "    import http.client, json, time\n"
        "    from concurrent.futures import ThreadPoolExecutor\n"
        "    from urllib.parse import urlsplit\n"
        "\n"
        "    def _one(req):\n"
        "        cid, name, args_json, cfg = req\n"
        "        base = cfg['base']\n"
        "        sid = cfg.get('sid') or ''\n"
        "        timeout_ms = cfg.get('timeout_ms') or 0\n"
        "        bearer = cfg.get('bearer') or ''\n"
        "        timeout = (int(timeout_ms) / 1000.0) if timeout_ms else 10.0\n"
        "        p = urlsplit(base)\n"
        "        params = {'name': name, 'arguments': json.loads(args_json) if args_json else {}}\n"
        "        body = json.dumps({'jsonrpc': '2.0', 'id': 0, 'method': 'tools/call', 'params': params}, ensure_ascii=False)\n"
        "        headers = {\n"
        "            'Content-Type': 'application/json',\n"
        "            'Accept': 'application/json, text/event-stream',\n"
        "            'MCP-Protocol-Version': proto,\n"
        "        }\n"
        "        if sid:\n"
        "            headers['MCP-Session-Id'] = sid\n"
        "        if bearer:\n"
        "            headers['Authorization'] = 'Bearer ' + bearer\n"
        "        t0 = time.monotonic()\n"
        "        try:\n"
        "            if p.scheme == 'https':\n"
        "                conn = http.client.HTTPSConnection(p.hostname, p.port, timeout=timeout)\n"
        "            else:\n"
        "                conn = http.client.HTTPConnection(p.hostname, p.port, timeout=timeout)\n"
        "            conn.request('POST', p.path or '/', body=body, headers=headers)\n"
        "            resp = conn.getresponse()\n"
        "            raw = resp.read()\n"
        "            conn.close()\n"
        "            text = raw.decode('utf-8', 'replace').strip()\n"
        "            if text.startswith('data:'):\n"
        "                data = [ln[5:].strip() for ln in text.splitlines() if ln.startswith('data:')]\n"
        "                if data:\n"
        "                    text = data[-1]\n"
        "            obj = json.loads(text)\n"
        "            if 'error' in obj:\n"
        "                return [cid, False, json.dumps(obj['error'], ensure_ascii=False), int((time.monotonic() - t0) * 1000)]\n"
        "            res = obj.get('result', {})\n"
        "            content = ' '.join(b.get('text', '') for b in res.get('content', []))\n"
        "            if res.get('isError'):\n"
        "                return [cid, False, content, int((time.monotonic() - t0) * 1000)]\n"
        "            return [cid, True, content, int((time.monotonic() - t0) * 1000)]\n"
        "        except Exception as exc:\n"
        "            return [cid, False, str(exc), int((time.monotonic() - t0) * 1000)]\n"
        "\n"
        "    if not reqs:\n"
        "        return []\n"
        "    ex = ThreadPoolExecutor(max_workers=min(len(reqs), "
        + String(PARALLEL_MAX_WORKERS)
        + "))\n"
        "    try:\n"
        "        return list(ex.map(_one, reqs))\n"
        "    finally:\n"
        "        ex.shutdown(wait=True)\n"
    )


def _parallel_call_tools(requests: PythonObject, proto: String) raises -> PythonObject:
    """Run MCP ``tools/call`` requests concurrently over Python threads.

    *requests* is a Python list of ``[id, name, arguments_json, cfg]``
    where *cfg* is a dict ``{"base", "sid", "timeout_ms", "bearer"}``.
    Structured fields, not one delimited string: the endpoint used to
    travel as ``base_url|session_id|timeout_ms|bearer_token`` and be
    re-split here, so a server-controlled session id containing ``|``
    shifted every field after it — and the bearer token, also
    server-adjacent, had to be smuggled through the same string.
    Returns a Python list of ``[id, ok, text, duration_ms]`` aligned with
    *requests* (submission order preserved).  A worker never raises:
    failures are reported as ``ok=False`` with the error text so the
    caller can apply sequential-path failure semantics.

    Python's ``http.client`` releases the GIL during socket I/O, so the
    calls overlap instead of queueing — the only form of real
    concurrency Mojo 1.0 offers (no threads, no ``@python_embed``).
    """
    var ns = Python.dict()
    _ = Python.import_module("builtins").exec(
        PythonObject(_parallel_call_tools_code()), ns
    )
    return ns.__getitem__(PythonObject("_go"))(requests, PythonObject(proto))


def _str_to_bytes(s: String) raises -> List[UInt8]:
    """Convert a String to raw UTF-8 bytes."""
    var n = s.byte_length()
    var out = List[UInt8]()
    if n == 0:
        return out^
    out.resize(n, UInt8(0))
    var src = s.as_bytes()
    unsafe_memcpy(dest=out.unsafe_ptr(), src=src.unsafe_ptr(), count=n)
    return out^
