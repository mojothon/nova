from std.ffi import c_int, external_call
from std.python import Python, PythonObject
from nova.utils.logging import Logger, LOG_LEVEL_INFO


def _system(cmd: String) -> Int:
    """Run *cmd* via libc ``system(3)`` (no Python hop).

    Returns the raw wait status, matching the previous ``os.system``
    semantics: ``0`` means the shell completed the command.  Mojo
    ``String`` buffers are NUL-terminated, so ``unsafe_ptr()`` can be
    passed straight to the C ABI without copying.
    """
    var rc = external_call["system", c_int](
        cmd.unsafe_ptr().unsafe_bitcast[NoneType]()
    )
    return Int(rc)


struct Runner:
    """Process manager for the Nova application server.

    Handles build, launch (single-worker subprocess), monitoring, and
    hot-reload of the compiled server binary.
    """
    var entry: String       # 入口文件，如 "src/main.mojo"
    var binary: String      # 编译产物，如 "nova_server"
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

        var cmd = "mojo build " + self.entry + " -o " + self.binary

        # Native libc system(3) — no Python hop for the build step.
        var ret = _system(cmd)

        if ret != 0:
            self.logger.info("Build FAILED. Server not restarted.")
            return False

        self.logger.info("Build SUCCESS -> ./" + self.binary)
        return True

    def start_workers(self, process_list: PythonObject) raises:
        """启动 N 个 Worker 进程，并将句柄存入 process_list."""
        var subprocess = Python.import_module("subprocess")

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
        """终止所有 Worker 进程."""
        var len_fn = Python.import_module("builtins").len
        var count = Int(py=len_fn(process_list))

        for i in range(count):
            var proc = process_list[i]
            proc.terminate()
            proc.wait()
            self.logger.info("Worker stopped (PID: " + String(proc.pid) + ")")

        # 清空列表
        process_list.clear()

    def run_once(self) raises:
        """
        生产模式：编译一次，启动 N 个 Worker，阻塞直到手动退出.
        """
        if not self.build():
            return

        var subprocess = Python.import_module("subprocess")
        var builtins   = Python.import_module("builtins")
        var processes  = Python.list()

        self.start_workers(processes)

        self.logger.info(
            "Nova is running on http://"
            + self.host + ":" + String(self.port)
            + " with " + String(self.workers) + " worker(s). "
            + "Press Ctrl+C to stop."
        )

        # 阻塞：等待所有子进程退出
        var len_fn = builtins.len
        var count = Int(py=len_fn(processes))
        for i in range(count):
            processes[i].wait()

    def run_with_reload(self) raises:
        """
        开发模式：监听 src/ 目录，文件变化时自动重新编译并重启 Worker.
        依赖：pip install watchdog.
        """
        var time     = Python.import_module("time")
        var sys      = Python.import_module("sys")

        # 【修复】：将 src/ 加入 Python 模块搜索路径，
        # 这样才能 import 到 src/nova_reload_handler.py
        sys.path.insert(0, "src")

        var watchdog_observers = Python.import_module("watchdog.observers")

        # 【修复】：直接 import 静态 Python 文件，不再使用 builtins.exec()
        var reload_mod  = Python.import_module("nova_reload_handler")
        var handler_cls = reload_mod.NovaReloadHandler

        # 先做一次初始编译
        if not self.build():
            self.logger.info("Initial build failed. Fix errors and save to retry.")

        var processes  = Python.list()
        self.start_workers(processes)

        self.logger.info(
            "Nova dev server on http://"
            + self.host + ":" + String(self.port)
            + " | Watching src/ for changes... (Ctrl+C to stop)"
        )

        # 用一个 Python list 作为跨语言信号量
        var signal_box = Python.list()
        signal_box.append(False)

        var handler  = handler_cls(signal_box)
        var observer = watchdog_observers.Observer()
        observer.schedule(handler, path="src", recursive=True)
        observer.start()

        # 主循环：每 500ms 检查一次信号
        var keep_running = True
        while keep_running:
            time.sleep(0.5)
            if signal_box[0].__bool__():
                signal_box[0] = False
                self.logger.info("Reloading...")
                self.stop_workers(processes)

                if self.build():
                    self.start_workers(processes)
                    self.logger.info("Reload complete! Server is back online.")
                else:
                    self.logger.info("Build failed. Waiting for next file save...")

                # 【新增】重载后清空信号，防止编译产物触发二次重载
                time.sleep(1.5)
                signal_box[0] = False

        observer.stop()
        observer.join()
        self.stop_workers(processes)