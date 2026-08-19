from std.python import Python, PythonObject


def printk(message: String) raises:
    """Print a message to the console."""
    print("Nova:", message)


def panic(message: String) raises:
    """Print a message to the console and exit.
    """
    printk("PANIC: " + message)
    from std.sys import exit
    exit(1)


# ─── Log levels ────────────────────────────────────────────────────────


comptime LOG_LEVEL_NONE: Int = 0
comptime LOG_LEVEL_ERROR: Int = 1
comptime LOG_LEVEL_WARN: Int = 2
comptime LOG_LEVEL_INFO: Int = 3
comptime LOG_LEVEL_DEBUG: Int = 4


struct Logger:
    """A simple logger for Mojo.

    Provides leveled logging (none, error, warn, info, debug) that outputs
    through printk. The log level can be configured at compile time
    or runtime.
    """
    var _level: Int
    var _tag: String

    def __init__(out self, tag: String, level: Int = LOG_LEVEL_INFO):
        self._tag = tag
        self._level = level

    def error(self, message: String) raises:
        """Log an error message (always printed)."""
        printk("[" + self._tag + "] ERROR: " + message)

    def warn(self, message: String) raises:
        """Log a warning (if level >= WARN)."""
        if self._level >= LOG_LEVEL_WARN:
            printk("[" + self._tag + "] WARN: " + message)

    def info(self, message: String) raises:
        """Log an info message (if level >= INFO)."""
        if self._level >= LOG_LEVEL_INFO:
            printk("[" + self._tag + "] INFO: " + message)

    def debug(self, message: String) raises:
        """Log a debug message (if level >= DEBUG)."""
        if self._level >= LOG_LEVEL_DEBUG:
            printk("[" + self._tag + "] DEBUG: " + message)



