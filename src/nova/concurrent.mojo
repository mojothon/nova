"""Blocking-offload utilities for Nova handlers.

Nova's reactor is single-threaded per worker: any blocking syscall
(database query, disk I/O, synchronous upstream fetch) performed
directly inside a handler stalls every connection that worker is
serving.  :func:`run_blocking` escapes that by running the blocking
work on a fresh kernel thread via Flare's ``block_in_pool``.

Quick start::

    from nova.concurrent import run_blocking
    from nova.orm import sqlite  # or any blocking driver

    def handler(req) raises -> Response:
        var rows = run_blocking[List[Row]](
            lambda: db.query("SELECT ..."),
        )
        return json_response(rows)

Isolation model
---------------

``run_blocking`` moves the blocking *call* off the reactor thread onto
a fresh pthread, so the blocking syscall no longer freezes the worker's
thread structure and the work can run in parallel with other pool
calls.  The calling handler still waits for the result (Flare's
synchronous signature requires it — releasing the connection loop
entirely would need a "park this connection" reactor state, which
Flare lists as a future work item).

For connection-level isolation against *slow* handlers, pair
``run_blocking`` with Nova's multi-worker mode::

    nova serve --workers N

each worker is its own process with its own reactor (SO_REUSEPORT
distributes connections at the kernel), so a slow handler in one
worker never stalls requests served by the others.

The workers are ordinary runs of your app, so ``Nova.run`` decides the
socket option for them: a process carrying the worker mark binds with
``SO_REUSEPORT`` even though nothing in its own code asked for it. An
app that spawns its own children sets the mark with
:func:`nova.worker.spawn_workers`, which puts ``--worker`` on their
command line; ``NOVA_WORKER=1`` means the same thing for children whose
argv says nothing. Pass ``reuse_port=True`` explicitly if you bind the
port yourself and still want the port shared.

Thread-safety notes
-------------------

- The offload thread does **not** hold the Python GIL.  Work that
  touches ``PythonObject`` / Python interop must be run in a worker
  that re-acquires the GIL (Python-backed task runners such as
  ``nova.tasks.TaskRunner`` are the right tool there).  Prefer pure
  Mojo computation or FFI calls inside ``run_blocking``.
- The process-wide concurrency cap (``MAX_BLOCKING_POOL``) is shared
  with Flare's own pool callers, so a fan-out burst cannot
  thread-bomb the process.
- Per-call ``pthread_create`` overhead is ~30-50 us on Linux x86_64:
  target millisecond-scale blocking work, not per-request micro-tasks.

Errors
------

Exceptions raised inside ``work()`` propagate to the caller.  A
``cancel`` token that is already set (or flips mid-flight) makes
``run_blocking`` raise ``Error`` with the corresponding
``CancelReason`` rather than return a stale result.
"""

from flare.runtime import block_in_pool, MAX_POOL_SIZE
from nova.http.cancel import Cancel


comptime MAX_BLOCKING_POOL: Int = MAX_POOL_SIZE
"""Process-wide cap on concurrent offload threads.

Mirrors Flare's ``MAX_POOL_SIZE``: a call that would exceed the cap
raises ``Error("block_in_pool: pool saturated ...")`` instead of
spawning an over-limit thread.
"""


def run_blocking[T: Deinitable & Movable](
    work: def() raises thin -> T,
    cancel: Cancel,
) raises -> T:
    """Run ``work()`` on a fresh kernel thread and wait for its result.

    Args:
        work: A zero-argument closure producing the blocking work.
            Must be pure Mojo (or FFI) — see thread-safety notes.
        cancel: A ``Cancel`` token; when set, ``work`` is skipped and
            ``Error`` is raised.  ``Cancel.never()`` disables the check.

    Returns:
        The value ``work()`` returned.
    """
    return block_in_pool(work, cancel)


def run_blocking[T: Deinitable & Movable](
    work: def() raises thin -> T,
) raises -> T:
    """Run ``work()`` on a fresh kernel thread, no cancellation token.

    Convenience overload of :func:`run_blocking` that uses
    ``Cancel.never()``.
    """
    return block_in_pool(work, Cancel.never())
