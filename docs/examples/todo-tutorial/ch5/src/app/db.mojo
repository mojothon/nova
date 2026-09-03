"""数据库引导 —— 连接、建表,并把连接句柄钉在 Python sys 模块上.



为什么钉在 ``sys`` 上?Mojo 1.0 不允许模块级可变 ``var``(没有进程级

全局变量)。但 Python 模块是可变对象——把 SQLite 连接存成 ``sys`` 的

一个属性,任何 handler 都能取回它,这是官方认可的 workaround。



WAL 模式与外键由 ``SQLiteDriver.connect()`` 自动开启。

"""

from std.python import Python, PythonObject



from nova.orm import Engine, SQLiteDriver



from app.models import Todo





def init_db(dsn: String = "sqlite:///todo.db") raises:

    """启动时调用一次:连接、开启自动提交、建表、钉住连接."""

    var engine = Engine.connect(dsn)

    # isolation_level = None 表示 autocommit:每条 SQL 立即落盘,

    # 避免 Python sqlite3 驱动默认的隐式事务悬挂问题。

    engine.driver._conn.isolation_level = Python.none()



    # 幂等:内部使用 CREATE TABLE IF NOT EXISTS。

    engine.create_all[Todo]()



    var sys_mod = Python.import_module("sys")

    sys_mod._todo_conn = engine.driver._conn

    sys_mod._todo_path = engine.driver._db_path





def get_engine() raises -> Engine:

    """从全局连接重建一个轻量 Engine(零连接泄漏)."""

    var sys_mod = Python.import_module("sys")

    var conn = sys_mod._todo_conn

    var db_path = String(sys_mod._todo_path)

    return Engine(SQLiteDriver(db_path, conn))

