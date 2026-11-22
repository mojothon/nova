"""Logger — object-oriented alias over the structured NDJSON logger.

Nova historically shipped two logging systems: this module's plain
``print``-based ``Logger`` and ``nova.observability.logger`` (structured
NDJSON).  Since v0.9.0 the structured logger is the single source of
truth: every record is NDJSON on stderr, ready for ELK/Loki ingestion.

This module is now a thin adapter that keeps the familiar
``Logger(tag, level)`` / ``logger.info(...)`` object API — used by the
CLI, the WebSocket app, the demo app middlewares and ``main.mojo`` —
while delegating to :func:`nova.observability.logger.log_json`.  The
level filter still short-circuits *before* any Python call, so a
``debug`` call on a WARN-level logger costs one integer compare.

``printk`` and ``panic`` remain plain console utilities outside the
structured log pipeline.
"""

from nova.observability.logger import log_json, fields_of_str


def printk(message: String) raises:
    """Print a message to the console."""
    print("Nova:", message)


def panic(message: String) raises:
    """Print a message to the console and exit."""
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
    """Leveled logger emitting structured NDJSON records.

    The object API mirrors the legacy ``utils.logging.Logger`` but
    delegates to :func:`nova.observability.logger.log_json`; ``tag`` is
    attached as a structured field so records stay greppable by source
    component.
    """
    var _level: Int
    var _tag: String

    def __init__(out self, tag: String, level: Int = LOG_LEVEL_INFO):
        self._tag = tag
        self._level = level

    def set_level(mut self, level: Int):
        """Re-threshold this logger at runtime.

        One of the ``LOG_LEVEL_*`` constants. Lower means quieter here:
        ``LOG_LEVEL_ERROR`` silences info/warn chatter but keeps errors.
        The CLI runner's tests use this to silence a startup-failure
        path whose legitimate messages read "Build FAILED" /
        "Startup FAILED" — text that must not be mistaken for a test
        failure by anything grepping the output.
        """
        self._level = level

    def error(self, message: String) raises:
        """Log an error message (always emitted)."""
        log_json("error", message, fields_of_str("tag", self._tag))

    def warn(self, message: String) raises:
        """Log a warning (if level >= WARN)."""
        if self._level >= LOG_LEVEL_WARN:
            log_json("warn", message, fields_of_str("tag", self._tag))

    def info(self, message: String) raises:
        """Log an info message (if level >= INFO)."""
        if self._level >= LOG_LEVEL_INFO:
            log_json("info", message, fields_of_str("tag", self._tag))

    def debug(self, message: String) raises:
        """Log a debug message (if level >= DEBUG)."""
        if self._level >= LOG_LEVEL_DEBUG:
            log_json("debug", message, fields_of_str("tag", self._tag))
