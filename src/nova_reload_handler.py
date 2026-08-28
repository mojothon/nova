# src/nova_reload_handler.py
"""
Nova hot-reload file watcher.
Includes debounce logic to prevent multiple rapid-fire reload triggers.
"""
import time
from watchdog.events import FileSystemEventHandler


class NovaReloadHandler(FileSystemEventHandler):
    """
    Watches for .mojo file changes and sets a signal flag.
    Uses a debounce window to coalesce multiple rapid events
    (e.g. editor atomic-save) into a single reload trigger.
    """
    # Debounce window: rapid events within 1s coalesce into a single trigger
    DEBOUNCE_SECONDS = 1.0

    def __init__(self, signal_box: list):
        super().__init__()
        self._box = signal_box
        self._last_trigger = 0.0   # timestamp of the last trigger

    def _should_trigger(self, path: str) -> bool:
        """Whether this path should trigger a reload (debounced)."""
        if not path.endswith('.mojo'):
            return False
        now = time.monotonic()
        if now - self._last_trigger < self.DEBOUNCE_SECONDS:
            return False   # within the cooldown window — ignore
        self._last_trigger = now
        return True

    def on_modified(self, event):
        if event.is_directory:
            return
        if self._should_trigger(str(event.src_path)):
            print(f'\nNova: [NovaCLI] File changed: {event.src_path}')
            self._box[0] = True

    def on_created(self, event):
        if event.is_directory:
            return
        if self._should_trigger(str(event.src_path)):
            print(f'\nNova: [NovaCLI] File created: {event.src_path}')
            self._box[0] = True
