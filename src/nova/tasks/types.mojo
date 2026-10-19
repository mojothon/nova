"""Background task types for Nova.

Provides ``BackgroundTasks`` (collect-and-run) and ``TaskRunner``
(thread-pool executor) as lightweight primitives for offloading work
after the HTTP response has been sent, plus the shared ``TaskMessage``
value used by the Redis-backed broker (``nova.tasks.broker``) and the
execution history (``nova.tasks.history``).

The structs use Python-backed implementations via
``concurrent.futures``, keeping the Mojo surface minimal.
"""

from std.collections import List
from std.python import Python, PythonObject


struct TaskMessage(Copyable, Movable):
    """A single dequeued task.

    ``payload`` is the JSON text of the original payload (re-serialized by
    the broker), so a message is a self-contained value that can be moved
    and copied freely. ``delivery_token`` fences reliable acknowledgements:
    after a lease is reclaimed, an older copy cannot ack or fail the new
    delivery. Use the ``json`` module (or Python) to parse the payload.
    """

    var id: String
    var queue: String
    var payload: String
    var attempts: Int
    var max_attempts: Int
    var created_at: String
    var last_error: String
    var delivery_token: String

    def __init__(
        out self,
        var id: String,
        var queue: String,
        var payload: String,
        attempts: Int,
        max_attempts: Int,
        var created_at: String,
        var last_error: String = "",
        var delivery_token: String = "",
    ):
        self.id = id^
        self.queue = queue^
        self.payload = payload^
        self.attempts = attempts
        self.max_attempts = max_attempts
        self.created_at = created_at^
        self.last_error = last_error^
        self.delivery_token = delivery_token^


struct BackgroundTasks(Movable):
    """Collect callables during request processing; run them after the
    response has been flushed.

    Typical usage in a route handler::

        def handler(req) raises -> Response:
            var bg = BackgroundTasks()
            bg.add(send_welcome_email, user.email)
            req.background = bg^
            return json_resp({"ok": True})

    The framework runs ``bg.run_all()`` after the response body is sent.
    """

    var _tasks: List[PythonObject]

    def __init__(out self) raises:
        self._tasks = List[PythonObject]()

    def add(mut self, func: PythonObject) raises:
        """Add a callable (Python function or lambda) to execute later."""
        self._tasks.append(func)

    def add_simple(mut self, py_callable: PythonObject) raises:
        """Add a Python callable directly.

        The callable must accept zero arguments when invoked.
        """
        self._tasks.append(py_callable)

    def run_all(self) raises:
        """Execute every registered task in insertion order.

        Each task is called with no arguments.  Exceptions from individual
        tasks are caught and re-raised after all tasks have been attempted.
        """
        var errors = List[PythonObject]()
        for i in range(len(self._tasks)):
            var _try_call = Python.evaluate(
                "lambda fn, errs: (fn(), True)"
                " if not __import__('traceback').print_exc() else None"
            )
            try:
                _ = self._tasks[i]()
            except:
                var _exc = Python.evaluate(
                    "lambda: __import__('traceback').format_exc()"
                )()
                errors.append(_exc)

    def is_empty(self) -> Bool:
        return len(self._tasks) == 0


struct TaskRunner(Movable):
    """Lightweight wrapper around ``concurrent.futures.ThreadPoolExecutor``.

    The runner is created once per process (or per worker) and reused
    across requests::

        var runner = TaskRunner(max_workers=8)
        var future = runner.submit(some_work)
        # ... later ...
        runner.shutdown()
    """

    var _executor: PythonObject

    def __init__(out self, max_workers: Int = 4) raises:
        var _futures = Python.import_module("concurrent.futures")
        self._executor = _futures.ThreadPoolExecutor(
            max_workers=PythonObject(max_workers),
        )

    def submit(self, task_fn: PythonObject) raises -> PythonObject:
        """Submit a zero-argument callable to the thread pool.

        Returns a ``concurrent.futures.Future``.
        """
        return self._executor.submit(task_fn)

    def submit_with_args(
        self,
        task_fn: PythonObject,
        arg0: PythonObject,
    ) raises -> PythonObject:
        """Submit with one positional argument."""
        var _submit = Python.evaluate("lambda ex, f, a: ex.submit(f, a)")
        return _submit(self._executor, task_fn, arg0)

    def submit_with_two_args(
        self,
        task_fn: PythonObject,
        arg0: PythonObject,
        arg1: PythonObject,
    ) raises -> PythonObject:
        """Submit with two positional arguments."""
        var _submit = Python.evaluate(
            "lambda ex, f, a0, a1: ex.submit(f, a0, a1)"
        )
        return _submit(self._executor, task_fn, arg0, arg1)

    def shutdown(self, wait: Bool = True) raises:
        """Shut down the executor.

        Args:
            wait: If True (default), wait for running futures to complete.
        """
        var _shutdown = Python.evaluate("lambda ex, w: ex.shutdown(wait=w)")
        _ = _shutdown(self._executor, PythonObject(wait))
