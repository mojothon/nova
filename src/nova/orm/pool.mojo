# ── ConnectionPool ───────────────────────────────────────────────────
# Database connection pool for Nova ORM.
#
# Wraps Python's thread-safe connection pooling primitives behind a
# unified ``ConnectionPool`` API.  Supports SQLite (queue-based pool
# built on ``queue.Queue``) and PostgreSQL (via ``psycopg2.pool``).
#
# The design keeps the Mojo layer minimal: the pool itself lives in
# Python, acquired connections are raw Python connection objects, and
# drivers wrap/unwrap them as needed.  This avoids the complexity of
# generic dispatch across ``SQLiteDriver`` / ``PostgresDriver`` in
# Mojo 1.0b2.
#
# Usage::
#
#     # SQLite pool
#     var pool = ConnectionPool.connect(
#         "sqlite:///app.db", min_size=2, max_size=5,
#     )
#     var eng = Engine.from_pool(pool)
#     eng.save(user)
#     pool.close()
#
#     # PostgreSQL pool
#     var pg_pool = ConnectionPool.connect(
#         "postgresql://user:pass@localhost:5432/db", min_size=2, max_size=10,
#     )
#     var pg_eng = Engine.from_pool(pg_pool)
#     pg_eng.save(user)
#     pg_pool.close()

from std.python import Python, PythonObject
from nova.core.optional_deps import require_python_module

# Borrow / return for the SQLite pool, injected once instead of being
# recompiled from source on every acquire(). The queue alone cannot grow,
# so this is where max_size is honoured; and a connection still inside a
# transaction is rolled back here, before it can be handed to somebody else.
comptime _SQLITE_POOL_HELPERS = "def acquire_fn(d):\n    q = d['queue']\n    t = d['timeout']\n    if q.qsize() > 0:\n        if t and t > 0:\n            return q.get(block=True, timeout=t)\n        return q.get(block=True)\n    if d['created'] < d['max_size']:\n        d['created'] = d['created'] + 1\n        c = d['factory'](d['db_path'])\n        c.execute('PRAGMA journal_mode=WAL')\n        c.execute('PRAGMA foreign_keys=ON')\n        return c\n    if t and t > 0:\n        return q.get(block=True, timeout=t)\n    return q.get(block=True)\n\ndef release_fn(d, c):\n    if c.in_transaction:\n        c.rollback()\n    d['queue'].put(c, block=False)\n"


struct ConnectionPool(Copyable, ImplicitlyCopyable):
    """Thread-safe database connection pool via Python interop.

    ``Copyable`` / ``ImplicitlyCopyable`` because ``PythonObject``
    is reference-counted — copies share the same underlying pool.
    """

    var _pool: PythonObject     # Python pool / queue.Queue instance
    var _dialect: String        # "sqlite" | "postgresql"
    var _db_url: String         # original connection URL
    var _closed: Bool

    # ── Constructors ───────────────────────────────────────────────

    def __init__(
        out self,
        pool: PythonObject,
        dialect: String,
        db_url: String,
    ):
        self._pool = pool
        self._dialect = dialect
        self._db_url = db_url
        self._closed = False

    @staticmethod
    def connect(
        url: String,
        min_size: Int = 2,
        max_size: Int = 5,
        timeout: Float64 = 30.0,
    ) raises -> ConnectionPool:
        """Create a connection pool from a database URL.

        Recognised URL schemes:

        * ``sqlite:///path/to/db.sqlite`` — queue‑based pool
        * ``postgresql://user:pass@host:port/dbname`` — psycopg2.pool

        Args:
            url: Database URL (same format as driver ``connect()``).
            min_size: Connections opened up front; the SQLite pool
                      starts with this many.
            max_size: Maximum total connections. The SQLite pool grows
                      from *min_size* towards this on demand instead of
                      stalling once every initial connection is out.
            timeout: Connection acquisition timeout in seconds
                     (SQLite only — 0 or negative blocks forever).

        Returns:
            A ready-to-use ``ConnectionPool``.

        Raises:
            Error: If the URL scheme is unsupported.
        """
        if url.startswith("sqlite:///"):
            return ConnectionPool._create_sqlite_pool(
                url, min_size, max_size, timeout,
            )
        if url.startswith("postgresql://"):
            return ConnectionPool._create_postgres_pool(
                url, min_size, max_size,
            )
        # Not a scheme URL: treat it as a libpq conninfo string
        # (``host=/var/run/postgresql dbname=app``) -- the only form that
        # reaches peer-auth unix sockets and non-default socket dirs.
        # The driver is still PostgreSQL unless it is obviously sqlite;
        # anything psycopg2 rejects surfaces at first connect.
        if not url.startswith("mysql://"):
            return ConnectionPool._create_postgres_pool(
                url, min_size, max_size,
            )
        raise Error(
            "ConnectionPool.connect: unsupported URL scheme.  "
            "Expected sqlite:///..., postgresql://..., or a libpq "
            "conninfo string, got: "
            + url,
        )

    # ── SQLite pool (queue.Queue) ──────────────────────────────────

    @staticmethod
    def _create_sqlite_pool(
        url: String,
        min_size: Int,
        max_size: Int,
        timeout: Float64,
    ) raises -> ConnectionPool:
        """Build a queue‑based pool for SQLite connections.

        Each connection opens in WAL mode with foreign keys enabled
        and ``isolation_level=None``, matching ``SQLiteDriver.connect()``.
        """
        # Parse db_path from URL
        var prefix = "sqlite:///"
        var db_path = _url_to_path(url, prefix)

        # Normalise relative paths
        if not db_path.startswith("/") and db_path != ":memory:":
            db_path = "./" + db_path

        var queue_mod = Python.import_module("queue")
        var sqlite3_mod = Python.import_module("sqlite3")

        # Create a thread-safe Queue
        var py_max = PythonObject(max_size)
        var q = queue_mod.Queue(maxsize=py_max)

        # Factory: creates a new SQLite connection.  ``partial`` binds the
        # keyword arguments so the stored factory is still a one-arg
        # callable (the helpers call it as ``factory(path)``).
        var sqlite3 = Python.import_module("sqlite3")
        var functools = Python.import_module("functools")
        var factory = functools.partial(
            sqlite3.connect,
            timeout=PythonObject(5.0),
            isolation_level=Python.none(),
        )
        # Seed the pool with min_size connections
        for _ in range(min_size):
            var conn = factory(db_path)
            _ = conn.execute("PRAGMA journal_mode=WAL")
            _ = conn.execute("PRAGMA foreign_keys=ON")
            _ = q.put(conn, block=False)

        # Store everything in a Python dict for the pool
        var pool_info = Python.dict()
        _ = pool_info.__setitem__(PythonObject("queue"), value=q)
        _ = pool_info.__setitem__(PythonObject("factory"), value=factory)
        _ = pool_info.__setitem__(
            PythonObject("db_path"), value=PythonObject(db_path)
        )
        _ = pool_info.__setitem__(
            PythonObject("timeout"), value=PythonObject(timeout)
        )
        _ = pool_info.__setitem__(
            PythonObject("max_size"), value=PythonObject(max_size)
        )
        _ = pool_info.__setitem__(
            PythonObject("dialect"), value=PythonObject("sqlite")
        )
        _ = pool_info.__setitem__(
            PythonObject("created"), value=PythonObject(min_size)
        )

        # Compile the pool helpers into a fresh namespace and keep the
        # namespace itself (that is what ``(exec(src, g), g)[1]`` did).
        var helpers = Python.dict()
        _ = Python.import_module("builtins").exec(
            _SQLITE_POOL_HELPERS, helpers
        )
        _ = pool_info.__setitem__(
            PythonObject("acquire_fn"), value=helpers["acquire_fn"]
        )
        _ = pool_info.__setitem__(
            PythonObject("release_fn"), value=helpers["release_fn"]
        )

        return ConnectionPool(pool_info, "sqlite", url)

    # ── PostgreSQL pool (psycopg2.pool) ────────────────────────────

    @staticmethod
    def _create_postgres_pool(
        url: String,
        min_size: Int,
        max_size: Int,
    ) raises -> ConnectionPool:
        """Build a pool using ``psycopg2.pool.ThreadedConnectionPool``.

        Each connection has ``autocommit=False``, matching
        ``PostgresDriver.connect()``.
        """
        # Pass the caller's string through untouched: a scheme URL stays a
        # scheme URL, and a libpq conninfo string (peer-auth unix sockets)
        # is parsed by psycopg2 with libpq's own rules.  The old
        # strip-then-reprepend round trip was an identity for URLs and a
        # mangler for conninfo strings.
        var full_conn_str = url

        var psycopg2_pool = require_python_module(
        "psycopg2.pool",
        "pooled PostgreSQL connections",
        "pip install psycopg2-binary (or: pixi add psycopg2-binary)",
    )
        var py_min = PythonObject(min_size)
        var py_max = PythonObject(max_size)

        var pool = psycopg2_pool.ThreadedConnectionPool(
            py_min, py_max, full_conn_str,
        )

        # Pre‑seed: open min_size connections with autocommit=False
        var setattr_fn = Python.import_module("builtins").setattr
        for _ in range(min_size):
            var conn = pool.getconn()
            _ = setattr_fn(
                conn, PythonObject("autocommit"), PythonObject(False)
            )
            _ = pool.putconn(conn, close=False)

        return ConnectionPool(pool, "postgresql", url)

    # ── Acquire / Release ──────────────────────────────────────────

    def acquire(self) raises -> PythonObject:
        """Borrow a raw Python connection from the pool.

        Returns:
            A Python connection object (``sqlite3.Connection`` or
            ``psycopg2.connection``).

        Raises:
            Error: If the pool is closed or exhausted (SQLite timeout).
        """
        if self._closed:
            raise Error("ConnectionPool.acquire: pool is closed")

        if self._dialect == "sqlite":
            return self._acquire_sqlite()
        if self._dialect == "postgresql":
            return self._acquire_postgres()
        raise Error(
            "ConnectionPool.acquire: unsupported dialect: "
            + self._dialect,
        )

    def _acquire_sqlite(self) raises -> PythonObject:
        """Acquire from the SQLite queue‑based pool.

        Hands back an idle connection when there is one; otherwise opens
        a new one with the factory, up to ``max_size``. Only once that
        many exist does this block on the queue the way it always did.
        """
        var acquire_fn = self._pool["acquire_fn"]
        return acquire_fn(self._pool)

    def _acquire_postgres(self) raises -> PythonObject:
        """Acquire from the psycopg2 pool."""
        var pool = self._pool
        return pool.getconn()

    def release(self, conn: PythonObject) raises:
        """Return a borrowed connection to the pool.

        Args:
            conn: The Python connection previously obtained from
                  ``acquire()``.

        Raises:
            Error: If the pool is already closed.
        """
        if self._closed:
            raise Error("ConnectionPool.release: pool is closed")

        if self._dialect == "sqlite":
            self._release_sqlite(conn)
        elif self._dialect == "postgresql":
            self._release_postgres(conn)
        else:
            raise Error(
                "ConnectionPool.release: unsupported dialect: "
                + self._dialect,
            )

    def _release_sqlite(self, conn: PythonObject) raises:
        """Return a connection to the SQLite queue.

        A connection still inside a transaction is rolled back first. The
        transaction belongs to the work that opened it, not to whoever
        borrows the connection next — returning it open hands the next
        borrower somebody else's uncommitted writes and their row locks.
        """
        var release_fn = self._pool["release_fn"]
        _ = release_fn(self._pool, conn)

    def _release_postgres(self, conn: PythonObject) raises:
        """Return a connection to the psycopg2 pool.

        ``putconn`` does not roll back, so an abandoned transaction would
        ride along into the next borrower's work and hold its locks. Same
        rule as SQLite: the connection goes back clean.

        A backend that died *while it was leased* -- server restart,
        pgbouncer eviction, a network blip, ``pg_terminate_backend`` --
        fails that ``rollback()``.  It used to propagate, which meant a
        request that had already survived the outage then died in
        ``release()`` with an error pointing at the wrong place.  A dead
        connection is now discarded instead: the failure belongs to the
        outage, not to the caller, and putting it back would only hand it
        to the next request.
        """
        try:
            _ = conn.rollback()
        except:
            # Dead.  Hand it back closed so psycopg2 drops it and opens a
            # fresh one for the next borrower.  A failure here too is the
            # same dead socket talking, so there is nothing left to report.
            try:
                _ = self._pool.putconn(conn, close=True)
            except:
                pass
            return
        _ = self._pool.putconn(conn, close=False)

    # ── Lifecycle ──────────────────────────────────────────────────

    def close(mut self):
        """Close the pool and all managed connections.

        Covenant: idempotent (the ``_closed`` flag guards re-entry) and
        never raises (a backend close failure is swallowed).  After
        calling ``close()``, ``acquire()`` and ``release()`` will raise
        ``Error``.

        Ownership: the pool owns its managed connections exclusively
        (``Movable``); call ``close()`` explicitly once the pool is no
        longer shared.
        """
        if self._closed:
            return
        self._closed = True

        if self._dialect == "sqlite":
            try:
                self._close_sqlite()
            except:
                pass
        elif self._dialect == "postgresql":
            try:
                self._close_postgres()
            except:
                pass

    def _close_sqlite(self) raises:
        """Drain and close all SQLite connections in the queue."""
        var queue = self._pool.__getitem__(PythonObject("queue"))
        var idle_conns = Python.list()
        try:
            var pending = Int(py=Python.int(queue.qsize()))
            for _ in range(pending):
                _ = idle_conns.append(queue.get_nowait())
            for i in range(len(idle_conns)):
                var conn = idle_conns[i]
                _ = conn.close()
        except:
            pass  # queue empty or already drained

    def _close_postgres(self) raises:
        """Close the psycopg2 pool."""
        _ = self._pool.closeall()

    # ── Introspection ──────────────────────────────────────────────

    def dialect(self) -> String:
        """Return the driver dialect (``"sqlite"`` or ``"postgresql"``)."""
        return String(self._dialect)

    def db_url(self) -> String:
        """Return the original connection URL."""
        return String(self._db_url)

    def is_closed(self) -> Bool:
        """Return True if ``close()`` has been called."""
        return self._closed


# ── Helpers ───────────────────────────────────────────────────────────


def _url_to_path(url: String, prefix: String) raises -> String:
    """Strip the scheme prefix from *url* and return the remainder.

    ``sqlite:///abs/path.db`` → ``/abs/path.db``
    ``postgresql://user:pass@host/db`` → ``user:pass@host/db``
    """
    var path_start = prefix.byte_length()
    var raw_slice = url[byte=path_start:]
    return String(raw_slice)
