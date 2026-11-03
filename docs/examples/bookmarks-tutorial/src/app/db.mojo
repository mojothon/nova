"""数据库引导 —— 连接、建表,并把 dsn 钉在 Python sys 模块上。

为什么钉在 ``sys`` 上?Mojo 1.0 不允许模块级可变 ``var``(没有进程级
全局变量),而 handler 需要知道该连哪个库 —— dsn 是字符串,能进 Python
模块,这就够了。

WAL 模式与外键由 ``Engine.connect()`` 自动开启。bookmarks 表带
显式外键约束:先建 users 表,再以 ``create_table_with_fks`` 建 bookmarks。
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.orm import Engine, SQLiteFFIDriver
from nova.orm.rowvalue import DbValue

from app.models import User, Bookmark


def init_db(dsn: String = "sqlite:///bookmarks.db") raises:
    """启动时调用一次:建表,并把 dsn 钉住供 handler 复用。"""
    var engine = Engine.connect(dsn)


    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。
    engine.create_all[User]()

    # 唯一索引:username 全库唯一。ORM 从 struct 推断列,不表达约束语义,
    # 「用户名不重复」这种业务规则用原生 SQL 声明(幂等:IF NOT EXISTS)。
    _ = engine.driver.execute(
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_users_username ON users(username)",
        List[DbValue](),
    )

    var fks = Python.list()
    _ = fks.append(PythonObject("FOREIGN KEY (user_id) REFERENCES users(id)"))
    engine.create_table_with_fks[Bookmark](fks)

    var sys_mod = Python.import_module("sys")
    # 连接本身进不了 Python(FFI 驱动的句柄是 Mojo 侧的
    # ArcPointer),但 dsn 是字符串 —— 钉住它就够了。
    sys_mod._bmk_dsn = dsn


def get_engine() raises -> Engine[SQLiteFFIDriver]:
    """用 init_db 钉住的 dsn 重开一条连接。

    FFI 驱动的拷贝共享同一连接,最后一份析构时 close,所以调用方
    把它当局部变量用完即弃 —— 不会累积连接。
    """
    var sys_mod = Python.import_module("sys")
    return Engine.connect(String(sys_mod._bmk_dsn))
