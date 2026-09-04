"""数据库引导 —— 连接、建表,并把连接句柄钉在 Python sys 模块上。

为什么钉在 ``sys`` 上?Mojo 1.0 不允许模块级可变 ``var``(没有进程级
全局变量)。但 Python 模块是可变对象——把连接存成 ``sys`` 的一个属性,
任何 handler 都能取回它。

WAL 模式与外键由 ``SQLiteDriver.connect()`` 自动开启。bookmarks 表带
显式外键约束:先建 users 表,再以 ``create_table_with_fks`` 建 bookmarks。
"""

from std.python import Python, PythonObject

from nova.orm import Engine, SQLiteDriver

from app.models import User, Bookmark


def init_db(dsn: String = "sqlite:///bookmarks.db") raises:
    """启动时调用一次:连接、建表、钉住连接。"""
    var engine = Engine.connect(dsn)

    # isolation_level = None 表示 autocommit:每条 SQL 立即落盘。
    engine.driver._conn.isolation_level = Python.none()

    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。
    engine.create_all[User]()

    # 唯一索引:username 全库唯一。ORM 从 struct 推断列,不表达约束语义,
    # 「用户名不重复」这种业务规则用原生 SQL 声明(幂等:IF NOT EXISTS)。
    _ = engine.driver.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_users_username ON users(username)",
        Python.list(),
    )

    var fks = Python.list()
    _ = fks.append(PythonObject("FOREIGN KEY (user_id) REFERENCES users(id)"))
    engine.create_table_with_fks[Bookmark](fks)

    var sys_mod = Python.import_module("sys")
    sys_mod._bmk_conn = engine.driver._conn
    sys_mod._bmk_path = engine.driver._db_path


def get_engine() raises -> Engine:
    """从钉住的连接重建一个轻量 Engine(零连接泄漏)。"""
    var sys_mod = Python.import_module("sys")
    var conn = sys_mod._bmk_conn
    var db_path = String(sys_mod._bmk_path)
    return Engine(SQLiteDriver(db_path, conn))
