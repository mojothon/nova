# ── Migration scripts — versioned SQL files on disk ────────────────
# Alembic-style versions directory: each migration lives as a pair of
# ``<NNN>_<slug>.up.sql`` / ``<NNN>_<slug>.down.sql`` files so schema
# changes are reviewable, orderable and replayable from plain text.
#
# Usage::
#
#     var mgr = MigrationManager(engine)
#     var n = mgr.autogenerate_to_dir[*User, Post]("migrations")
#     var applied = mgr.migrate_dir("migrations")
#     var rolled = mgr.rollback_dir("migrations", target="001_init")
#
# File layout (``NNN`` is a zero-padded integer, ``slug`` is a safe
# lowercase identifier)::
#
#     migrations/001_init.up.sql
#     migrations/001_init.down.sql
#     migrations/002_add_email.up.sql
#     migrations/002_add_email.down.sql
#
# Up/down bodies are plain SQL statements separated by ``;``.  A
# migration file pair shares the same ``version`` (its base name), so
# the version recorded in ``_nova_migrations`` matches the files on
# disk and rollback can find the matching ``down`` script.

from std.python import Python, PythonObject
from std.collections import Optional

from nova.core.fsio import read_file_text, write_file_text


# ── MigrationScript — one versioned migration on disk ───────────────


struct MigrationScript(ImplicitlyCopyable):
    """A versioned migration script backed by ``.up.sql`` / ``.down.sql``.

    ``version`` must be ``<NNN>_<slug>`` (e.g. ``"001_init"``); the
    leading number drives ordering, the slug names the change.  The
    script knows how to serialise itself to a directory and how to
    read the pair back as a :class:`Migration`-shaped Python dict.
    """

    var version: String
    """Script version — the file base name (``001_init``)."""
    var description: String
    """Human-readable change description."""

    def __init__(out self, version: String, description: String = ""):
        self.version = version
        self.description = description

    # ── Path helpers ──────────────────────────────────────────────

    def up_filename(self) raises -> String:
        """Return the ``.up.sql`` file name for this version."""
        return self.version + ".up.sql"

    def down_filename(self) raises -> String:
        """Return the ``.down.sql`` file name for this version."""
        return self.version + ".down.sql"

    # ── Write ─────────────────────────────────────────────────────

    def write(
        mut self,
        dir_path: String,
        up: PythonObject,
        down: PythonObject,
    ) raises -> String:
        """Write the up/down SQL statement lists into *dir_path*.

        Creates the directory when missing.  Statements are joined
        with ``;`` + newline so each line is one statement — this is
        the format :func:`load_migration_dir` parses back.  Returns
        the script base name (``NNN_<slug>``).
        """
        _fs_makedirs(dir_path)
        var up_path = _join_path(dir_path, self.up_filename())
        var down_path = _join_path(dir_path, self.down_filename())
        _fs_write_text(up_path, _stmts_to_text(up))
        _fs_write_text(down_path, _stmts_to_text(down))
        return self.version

    # ── Read ──────────────────────────────────────────────────────

    def read(self, dir_path: String) raises -> PythonObject:
        """Read the script's up/down statement lists back from disk.

        Returns a Python dict with keys ``version``, ``description``,
        ``up`` and ``down`` (the shape :class:`MigrationManager`
        methods consume).
        """
        var up_path = _join_path(dir_path, self.up_filename())
        var down_path = _join_path(dir_path, self.down_filename())
        var d = Python.dict()
        _ = d.__setitem__("version", value=PythonObject(self.version))
        _ = d.__setitem__("description", value=PythonObject(self.description))
        _ = d.__setitem__("up", value=_text_to_stmts(_fs_read_text(up_path)))
        _ = d.__setitem__("down", value=_text_to_stmts(_fs_read_text(down_path)))
        return d


# ── Directory helpers ────────────────────────────────────────────────


def load_migration_dir(dir_path: String) raises -> PythonObject:
    """Load every ``*.up.sql`` script in *dir_path*, sorted by version.

    Returns a Python list of dicts (``version`` / ``description`` /
    ``up`` / ``down``) ordered by version — ``NNN`` zero-padding makes
    lexicographic order equal to numeric order.  Scripts whose
    ``.down.sql`` twin is missing are still loaded (``down`` will be an
    empty list; rollback then skips them).
    """
    var names = _fs_listdir(dir_path)
    var scripts = Python.list()
    for i in range(len(names)):
        var name = String(names[i])
        if not name.endswith(".up.sql"):
            continue
        # strip the ".up.sql" suffix (byte slice: migration names are ASCII)
        var version = String(name[byte=0 : name.byte_length() - 7])
        var script = MigrationScript(version)
        _ = scripts.append(script.read(dir_path))
    var versions = Python.list()
    for i in range(len(scripts)):
        _ = versions.append(scripts[i]["version"])
    var b = Python.import_module("builtins")
    var ordered = b.sorted(versions)
    var result = Python.list()
    for i in range(len(ordered)):
        var ver = String(ordered[i])
        for j in range(len(scripts)):
            if String(scripts[j]["version"]) == ver:
                _ = result.append(scripts[j])
                break
    return result


def next_migration_number(dir_path: String) raises -> Int:
    """Return the next migration number for *dir_path*.

    Scans existing ``*.up.sql`` files and returns ``max(NNN) + 1``,
    or ``1`` when the directory has no scripts (or does not exist).
    """
    var os_path = Python.import_module("os").path
    var exists = Int(py=Python.int(os_path.isdir(PythonObject(dir_path))))
    if exists == 0:
        return 1
    var names = _fs_listdir(dir_path)
    var max_num = 0
    for i in range(len(names)):
        var name = String(names[i])
        if not name.endswith(".up.sql"):
            continue
        var digits = "0"
        if name.byte_length() >= 3:
            var head = String(name[byte=0:3])
            var b0 = ord(String(head[byte = 0:1]))
            var b1 = ord(String(head[byte = 1:2]))
            var b2 = ord(String(head[byte = 2:3]))
            if (b0 >= 48 and b0 <= 57) and (b1 >= 48 and b1 <= 57) and (\
                b2 >= 48 and b2 <= 57
            ):
                digits = head
        var num = Int(py=Python.int(PythonObject(digits)))
        if num > max_num:
            max_num = num
    return max_num + 1


# ── Internal file helpers ────────────────────────────────────────────


def _fs_makedirs(path: String) raises:
    """Create a directory (and parents) when missing."""
    _ = Python.import_module("os").makedirs(path, exist_ok=True)


def _fs_listdir(path: String) raises -> PythonObject:
    """List directory entries via ``os.listdir``."""
    return Python.import_module("os").listdir(path)


def _join_path(dir_path: String, name: String) raises -> String:
    """Join a directory path with a file name via ``os.path.join``."""
    return String(
        Python.import_module("os").path.join(PythonObject(dir_path), PythonObject(name))
    )


def _fs_write_text(path: String, content: String) raises:
    """Write UTF-8 text to *path*."""
    write_file_text(path, content)


def _fs_read_text(path: String) raises -> String:
    """Read UTF-8 text from *path*."""
    return read_file_text(path)


def _stmts_to_text(stmts: PythonObject) raises -> String:
    """Join a Python list of SQL statements into file text (``;`` per line)."""
    var b = Python.import_module("builtins")
    var strs = Python.list()
    for i in range(len(stmts)):
        _ = strs.append(b.str(stmts[i]))
    return String(PythonObject(";\n").join(strs)) + ";"


def _text_to_stmts(text: String) raises -> PythonObject:
    """Split file text back into a Python list of non-empty SQL statements."""
    var b = Python.import_module("builtins")
    var parts = PythonObject(text).split(PythonObject(";"))
    var out = Python.list()
    for i in range(len(parts)):
        var s = parts[i].strip()
        if Int(py=Python.int(b.len(s))) > 0:
            _ = out.append(s)
    return out
