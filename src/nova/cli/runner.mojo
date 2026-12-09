from std.ffi import c_int, external_call
from std.os import path
from std.python import Python, PythonObject

from flare.tcp import TcpStream

from nova.cli.interpreter import link_flags
from nova.utils.logging import Logger, LOG_LEVEL_INFO

comptime READY_TIMEOUT_MS: Int = 10_000
"""How long the launcher waits for the app to accept connections."""
comptime READY_POLL_MS: Int = 100
"""Poll interval while waiting for the app to come up."""
comptime READY_PROBE_HOST: String = "127.0.0.1"
"""Loopback address used for the readiness probe."""


def _sleep_ms(ms: Int):
    """Sleep via libc ``usleep`` (no Python hop)."""
    _ = external_call["usleep", c_int, c_int](c_int(ms * 1000))


def _sleep_ms_yielding(ms: Int) raises:
    """Sleep through Python so the watchdog observer thread gets the GIL."""
    var time = Python.import_module("time")
    _ = time.sleep(PythonObject(ms) / PythonObject(1000))


def _probe_port(port: Int) -> Bool:
    """``True`` when the app is accepting connections on *port*.

    Outbound ``connect()`` only — the launcher never binds, so it
    cannot mask a port conflict or leave a listener behind.
    """
    try:
        _ = TcpStream.connect(READY_PROBE_HOST, UInt16(port))
        return True
    except:
        return False


def _exit_code_or_minus_one(poll_result: PythonObject) raises -> Int:
    """Normalise ``Popen.poll()`` / ``wait()`` to an ``Int``.

    ``None`` (still running) becomes ``-1``; anything else is the real
    exit status.  ``0`` is *not* treated as "running" — a worker that
    already exited successfully during startup is a failure here.
    """
    var b = Python.import_module("builtins")
    if b.id(poll_result) == b.id(Python.none()):
        return -1
    return Int(py=Python.int(poll_result))


def _system(mut cmd: String) -> Int:
    """Run *cmd* via libc ``system(3)`` (no Python hop).

    Returns the raw wait status, matching the previous ``os.system``
    semantics: ``0`` means the shell completed the command.  The
    command goes in as a ``CStringSpan``: a plain ``String.unsafe_ptr``
    is NOT NUL-terminated for an append-mutated buffer, and ``system``
    would happily read stale heap bytes past the logical end as extra
    shell input — a real corruption, seen when ``build()`` concatenated
    the link flags and ``ld`` received a stray ``}`` plus a whole
    garbage line after the version number.
    """
    var rc = external_call["system", c_int](cmd.as_c_string_span())
    return Int(rc)


struct Runner:
    """Process manager for the Nova application server.

    Handles build, launch (single-worker subprocess), monitoring, and
    hot-reload of the compiled server binary.
    """
    var entry: String       # entry file, e.g. "src/main.mojo"
    var binary: String      # build artifact, e.g. "nova_server"
    var host: String
    var port: Int
    var workers: Int
    var reload: Bool
    var logger: Logger

    def __init__(
        out self,
        entry: String = "src/main.mojo",
        binary: String = "nova_server",
        host: String = "127.0.0.1",
        port: Int = 8080,
        workers: Int = 1,
        reload: Bool = False,
    ):
        self.entry   = entry
        self.binary  = binary
        self.host    = host
        self.port    = port
        self.workers = workers
        self.reload  = reload
        self.logger  = Logger("NovaCLI", LOG_LEVEL_INFO)

    def build(self) raises -> Bool:
        """Compile the Mojo entry point (native libc ``system(3)``)."""
        self.logger.info("Building " + self.entry + " ...")

        var cmd = "mojo build"
        # Default Nova layout keeps the app packages under src/.
        if path.exists("src"):
            cmd += " -I src"
        cmd += " " + self.entry + " -o " + self.binary
        # Without this the link fails: Mojo does not put the embedded
        # interpreter's own lib dir on the linker search path, so every
        # build ends in "undefined reference to PyGILState_Ensure".
        cmd += link_flags()

        var ret = _system(cmd)

        if ret != 0:
            self.logger.info("Build FAILED. Server not restarted.")
            return False

        self.logger.info("Build SUCCESS -> ./" + self.binary)
        return True

    def start_workers(self, process_list: PythonObject) raises:
        """Start ``N`` worker processes and store their handles in ``process_list``."""
        var subprocess = Python.import_module("subprocess")
        var os_mod = Python.import_module("os")

        # How the host/port reach the app: children inherit this
        # environment, and a Nova entry reads NOVA_HOST / NOVA_PORT (see
        # src/main.mojo).  Passing them as argv instead would require
        # every entry to grow an argument parser.
        os_mod.environ["NOVA_HOST"] = PythonObject(self.host)
        os_mod.environ["NOVA_PORT"] = PythonObject(String(self.port))
        # The workers share one port, so each of them has to bind it
        # with SO_REUSEPORT. They cannot be told to — they are ordinary
        # `./app` runs whose argv says nothing about being a worker —
        # so leave them this mark and let Nova.run pick it up.
        os_mod.environ["NOVA_WORKER"] = PythonObject("1")

        for i in range(self.workers):
            var cmd = Python.list()
            cmd.append("./" + self.binary)

            var proc = subprocess.Popen(cmd)
            process_list.append(proc)
            self.logger.info(
                "Worker " + String(i + 1) + "/" + String(self.workers)
                + " started (PID: " + String(proc.pid) + ")"
            )

    def stop_workers(self, process_list: PythonObject) raises:
        """Terminate all worker processes."""
        var len_fn = Python.import_module("builtins").len
        var count = Int(py=len_fn(process_list))

        for i in range(count):
            var proc = process_list[i]
            proc.terminate()
            proc.wait()
            self.logger.info("Worker stopped (PID: " + String(proc.pid) + ")")

        # Clear the list
        process_list.clear()

    def _first_exit_code(self, processes: PythonObject) raises -> Int:
        """Exit status of the first worker that already died, else ``-1``."""
        var count = Int(py=Python.import_module("builtins").len(processes))
        for i in range(count):
            var rc = _exit_code_or_minus_one(processes[i].poll())
            if rc >= 0:
                return rc
        return -1

    def _await_ready(self, processes: PythonObject) raises -> Bool:
        """Wait until the app accepts connections — or a worker dies.

        This is the "the app really imported and bound" signal: the
        compiled binary binds only after ``Nova.run()`` has built the
        handler, so a refused connection means the app is not up yet.
        """
        var waited = 0
        while waited < READY_TIMEOUT_MS:
            if _probe_port(self.port):
                return True
            if self._first_exit_code(processes) >= 0:
                return False
            _sleep_ms(READY_POLL_MS)
            waited += READY_POLL_MS
        return _probe_port(self.port)

    def run_once(self) raises -> Int:
        """
        Production mode: compile once, start ``N`` workers, and block
        until the operator exits.

        Returns:
            ``0`` when the run ended on its own, otherwise the first
            non-zero worker exit status — so ``nova serve`` exits the
            way the application did.
        """
        if not self.build():
            return 1

        var builtins   = Python.import_module("builtins")
        var processes  = Python.list()

        self.start_workers(processes)

        # The ready line is a promise, so print it only once the app
        # has really imported and bound.  Printing it any earlier tells
        # the operator "up" while the worker may already be gone.
        if not self._await_ready(processes):
            var rc = self._first_exit_code(processes)
            if rc < 0:
                rc = 1
            self.logger.info(
                "Startup FAILED: " + READY_PROBE_HOST + ":"
                + String(self.port) + " never accepted a connection"
                + " (worker exit code: " + String(rc) + ")"
            )
            self.stop_workers(processes)
            if rc > 0:
                return rc
            return 1

        self.logger.info(
            "Nova is running on http://"
            + self.host + ":" + String(self.port)
            + " with " + String(self.workers) + " worker(s). "
            + "Press Ctrl+C to stop."
        )

        # Block: wait for every child process to exit
        var len_fn = builtins.len
        var count = Int(py=len_fn(processes))
        var exit_code = 0
        for i in range(count):
            var rc = _exit_code_or_minus_one(processes[i].wait())
            if rc != 0 and exit_code == 0:
                exit_code = rc
        return exit_code

    def run_with_reload(self) raises:
        """
        Dev mode: watch ``src/`` and recompile + restart workers on
        changes.  Requires: pip install watchdog.
        """
        var sys      = Python.import_module("sys")

        # Add src/ to the Python module search path so that
        # src/nova_reload_handler.py can be imported.
        sys.path.insert(0, "src")

        var watchdog_observers = Python.import_module("watchdog.observers")

        # Import the static Python module directly instead of using builtins.exec()
        var reload_mod  = Python.import_module("nova_reload_handler")
        var handler_cls = reload_mod.NovaReloadHandler

        # Initial compile on first start
        if not self.build():
            self.logger.info("Initial build failed. Fix errors and save to retry.")

        var processes  = Python.list()
        self.start_workers(processes)

        # Same contract as production: no "online" claim until the app
        # actually bound.  Dev mode keeps watching either way, so a
        # broken first start is reported and then waits for a fix.
        if self._await_ready(processes):
            self.logger.info(
                "Nova dev server on http://"
                + self.host + ":" + String(self.port)
                + " | Watching src/ for changes... (Ctrl+C to stop)"
            )
        else:
            self.logger.info(
                "Startup FAILED: " + READY_PROBE_HOST + ":"
                + String(self.port) + " never accepted a connection."
                + " Fix the error and save to retry."
            )

        # Use a Python list as a cross-language signal box
        var signal_box = Python.list()
        signal_box.append(False)

        var handler  = handler_cls(signal_box)
        var observer = watchdog_observers.Observer()
        observer.schedule(handler, path="src", recursive=True)
        observer.start()

        # Main loop: poll the signal every 500ms
        var keep_running = True
        while keep_running:
            _sleep_ms_yielding(500)
            if signal_box[0].__bool__():
                signal_box[0] = False
                self.logger.info("Reloading...")
                self.stop_workers(processes)

                if self.build():
                    self.start_workers(processes)
                    self.logger.info("Reload complete! Server is back online.")
                else:
                    self.logger.info("Build failed. Waiting for next file save...")

                # Clear the signal after a reload so the build artifact
                # cannot trigger a second reload
                _sleep_ms_yielding(1500)
                signal_box[0] = False

        observer.stop()
        observer.join()
        self.stop_workers(processes)