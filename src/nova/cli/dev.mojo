"""Hot-reload development server for Nova.

Watches source files for changes and automatically restarts the Nova
server process. Uses Python ``os.stat`` polling (lightweight, no external
dependencies) with a configurable poll interval.

Usage via CLI::

    nova dev app.mojo --reload --poll-interval 1.0

Usage in code::

    from nova.cli.dev import DevServer
    var dev = DevServer(cmd=["nova", "serve", "app.mojo"], watch_dirs=["src/"])
    dev.start()
"""

from std.python import Python, PythonObject
from std.collections import List


struct FileSnapshot(Movable, Copyable):
    """Snapshot of a single file's mtime + size for change detection."""
    var path: String
    var mtime: Float64
    var size: Int

    def __init__(out self, path: String, mtime: Float64, size: Int):
        self.path = path
        self.mtime = mtime
        self.size = size


struct DevServer(Movable):
    """Hot-reload development server.

    Monitors source directories for file changes and restarts the
    application process when detected. Uses polling-based file watching
    via Python ``os.stat`` — no inotify/watchdog dependency required.
    """

    var _cmd: List[String]           # command to run (e.g. ["nova", "serve", "app.mojo"])
    var _watch_dirs: List[String]    # directories to watch
    var _poll_interval: Float64      # seconds between polls
    var _exclude_patterns: List[String]  # file name patterns to ignore
    var _snapshots: PythonObject     # Python dict: path → (mtime, size)
    var _process: PythonObject       # running subprocess.Popen or None

    def __init__(
        out self,
        var cmd: List[String],
        var watch_dirs: List[String],
    ) raises:
        self._cmd = cmd^
        self._watch_dirs = watch_dirs^
        self._poll_interval = 1.0
        self._exclude_patterns = List[String]()
        self._snapshots = Python.dict()
        # Initialize process as Python None
        var _none_fn = Python.evaluate("lambda: None")
        self._process = _none_fn()

    @staticmethod
    def from_cmd(
        var cmd: List[String], var watch_dirs: List[String],
    ) raises -> Self:
        """Create a DevServer from command-line arguments."""
        var self_ = Self(cmd^, watch_dirs^)
        return self_^

    def set_poll_interval(mut self, seconds: Float64):
        """Set the file polling interval (default 1.0s)."""
        self._poll_interval = seconds

    def add_exclude(mut self, pattern: String):
        """Add a file name pattern to exclude (e.g. ``*.pyc``, ``__pycache__``)."""
        self._exclude_patterns.append(pattern)

    # ── File watching ──────────────────────────────────────────────────

    def _scan_directory(self, dir_path: String) raises:
        """Recursively scan a directory and record file snapshots."""
        var _listdir = Python.evaluate(
            "lambda d: __import__('os').listdir(d)"
        )
        var _join = Python.evaluate(
            "lambda d, n: __import__('os').path.join(d, n)"
        )
        var _isfile = Python.evaluate(
            "lambda p: __import__('os').path.isfile(p)"
        )
        var _isdir = Python.evaluate(
            "lambda p: __import__('os').path.isdir(p)"
        )
        var _stat = Python.evaluate(
            "lambda p: __import__('os').stat(p)"
        )

        var entries = _listdir(PythonObject(dir_path))
        var _len = Python.evaluate("lambda x: len(x)")
        var n = Int(py=Python.int(_len(entries)))
        for i in range(n):
            var name = String(entries[PythonObject(i)])
            var full_path = String(_join(PythonObject(dir_path), PythonObject(name)))

            # Skip excluded patterns
            var skip = False
            for j in range(len(self._exclude_patterns)):
                if name.find(self._exclude_patterns[j]) != -1:
                    skip = True
                    break
            if skip:
                continue

            var is_file = Int(py=Python.int(_isfile(PythonObject(full_path)))) != 0
            var is_dir = Int(py=Python.int(_isdir(PythonObject(full_path)))) != 0

            if is_file:
                try:
                    var st = _stat(PythonObject(full_path))
                    var mtime = Float64(py=Python.float(st.st_mtime))
                    var size = Int(py=Python.int(st.st_size))
                    # Store as (mtime, size) Python tuple
                    var _store = Python.evaluate(
                        "lambda d,k,m,s: d.__setitem__(k, (float(m), int(s)))"
                    )
                    _ = _store(self._snapshots, full_path, Python.float(mtime), Python.int(size))
                except:
                    pass
            elif is_dir:
                self._scan_directory(full_path)

    def _build_snapshot(mut self) raises:
        """Build baseline file snapshot of all watched directories."""
        self._snapshots = Python.dict()
        for i in range(len(self._watch_dirs)):
            try:
                self._scan_directory(self._watch_dirs[i])
            except:
                pass

    def _has_changes(self) raises -> Bool:
        """Check if any watched file has been modified since last snapshot."""
        var _listdir = Python.evaluate(
            "lambda d: __import__('os').listdir(d)"
        )
        var _join = Python.evaluate(
            "lambda d, n: __import__('os').path.join(d, n)"
        )
        var _isfile = Python.evaluate(
            "lambda p: __import__('os').path.isfile(p)"
        )
        var _isdir = Python.evaluate(
            "lambda p: __import__('os').path.isdir(p)"
        )
        var _stat = Python.evaluate(
            "lambda p: __import__('os').stat(p)"
        )
        var _get = Python.evaluate("lambda d, k: d.get(k)")

        for di in range(len(self._watch_dirs)):
            var entries = _listdir(PythonObject(self._watch_dirs[di]))
            var _len = Python.evaluate("lambda x: len(x)")
            var n = Int(py=Python.int(_len(entries)))
            for i in range(n):
                var name = String(entries[PythonObject(i)])
                var full_path = String(_join(
                    PythonObject(self._watch_dirs[di]),
                    PythonObject(name),
                ))

                var is_file = Int(py=Python.int(_isfile(PythonObject(full_path)))) != 0

                if is_file:
                    try:
                        var st = _stat(PythonObject(full_path))
                        var mtime = Float64(py=Python.float(st.st_mtime))
                        var size = Int(py=Python.int(st.st_size))

                        var prev = _get(self._snapshots, PythonObject(full_path))
                        var prev_is_none = Python.evaluate("lambda v: v is None")(prev)
                        var is_none = Int(py=Python.int(prev_is_none)) != 0
                        if is_none:
                            return True  # new file

                        var prev_mtime = Float64(py=Python.float(prev[PythonObject(0)]))
                        var prev_size = Int(py=Python.int(prev[PythonObject(1)]))

                        var mtime_changed = mtime != prev_mtime
                        var size_changed = size != prev_size

                        if mtime_changed or size_changed:
                            return True
                    except:
                        pass
        return False

    # ── Process management ─────────────────────────────────────────────

    def _start_process(mut self) raises:
        """Start the application process via Python subprocess.Popen."""
        var _popen = Python.evaluate(
            "lambda cmd: __import__('subprocess').Popen("
            "cmd, stdout=None, stderr=None"
            ")"
        )
        self._process = _popen(self._cmd_to_py_list())

    def _stop_process(self) raises:
        """Gracefully terminate the running process."""
        var _is_running = Python.evaluate(
            "lambda p: p is not None and p.poll() is None"
        )
        var running = Int(py=Python.int(_is_running(self._process)))
        if running != 0:
            var _terminate = Python.evaluate("lambda p: p.terminate()")
            _ = _terminate(self._process)
            var _wait = Python.evaluate("lambda p, t: p.wait(timeout=t)")
            try:
                _ = _wait(self._process, Python.float(10.0))
            except:
                var _kill = Python.evaluate("lambda p: p.kill()")
                _ = _kill(self._process)

    def _cmd_to_py_list(self) raises -> PythonObject:
        """Convert internal command list to Python list."""
        var py_cmd = Python.list()
        for i in range(len(self._cmd)):
            _ = py_cmd.append(PythonObject(self._cmd[i]))
        return py_cmd

    # ── Main loop ──────────────────────────────────────────────────────

    def start(mut self) raises:
        """Start the hot-reload dev server.

        This method blocks indefinitely — it watches for changes,
        restarts the process, and logs status messages.
        """
        var _print = Python.evaluate(
            "lambda s: __import__('sys').stdout.write(s + '\\n')"
        )
        var _sleep = Python.evaluate(
            "lambda s: __import__('time').sleep(s)"
        )

        _ = _print(PythonObject("[nova-dev] Building initial file snapshot..."))
        self._build_snapshot()

        _ = _print(PythonObject("[nova-dev] Starting application..."))
        self._start_process()

        _ = _print(PythonObject("[nova-dev] Watching for changes. Press Ctrl+C to stop."))

        var iteration_count = 0
        while True:
            try:
                _ = _sleep(Python.float(self._poll_interval))
                iteration_count += 1

                # Check if process is still alive
                var _poll = Python.evaluate("lambda p: p.poll()")
                var exit_code = _poll(self._process)
                var exit_is_none = Python.evaluate("lambda v: v is None")(exit_code)
                var is_none = Int(py=Python.int(exit_is_none))
                if is_none == 0:
                    # Process exited/crashed — check if we should restart
                    var code = Int(py=Python.int(exit_code))
                    if code != 0:
                        var _py_str = Python.evaluate("lambda v: str(v)")
                        _ = _print(PythonObject(
                            "[nova-dev] Process exited with code "
                            + String(_py_str(exit_code))
                            + ". Checking for changes before restart..."
                        ))
                    self._build_snapshot()  # rescan after crash
                    self._start_process()
                    _ = _print(PythonObject("[nova-dev] Process restarted."))
                    continue

                # Check for file changes every 5 iterations (reduce stat overhead)
                if iteration_count % 5 == 0:
                    if self._has_changes():
                        _ = _print(PythonObject("[nova-dev] File changes detected. Restarting..."))
                        self._stop_process()
                        self._build_snapshot()
                        self._start_process()
                        _ = _print(PythonObject("[nova-dev] Restart complete. Watching..."))

            except:
                _ = _print(PythonObject("[nova-dev] Interrupted. Shutting down..."))
                self._stop_process()
                raise Error("[nova-dev] Hot-reload stopped.")


def nova_dev(
    cmd: List[String],
    watch_dirs: List[String],
    poll_interval: Float64 = 1.0,
) raises:
    """Convenience function: start hot-reload dev server.

    Args:
        cmd: Command to run as application (e.g. ["nova", "serve", "app.mojo"]).
        watch_dirs: Directories to watch for changes.
        poll_interval: Seconds between file checks (default 1.0).
    """
    var dev = DevServer.from_cmd(cmd.copy(), watch_dirs.copy())
    dev.add_exclude("__pycache__")
    dev.add_exclude(".pyc")
    dev.add_exclude(".db")
    dev.add_exclude(".db-shm")
    dev.add_exclude(".db-wal")
    dev.set_poll_interval(poll_interval)
    dev.start()
