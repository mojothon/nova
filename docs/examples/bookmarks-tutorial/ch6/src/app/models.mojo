"""书签应用的数据模型.

``User`` 与 ``Bookmark`` 都是 nova ORM 模型:一个 struct 对应一张表。
建表时列类型由 struct 的字段类型推断(Int -> INTEGER, String -> TEXT)。

Bookmark.user_id 指向 users.id——教程里用它演示「按当前用户过滤」。
"""

from std.python import Python, PythonObject

from nova.orm import NovaModel


struct User(NovaModel):
    """一张 users 表:id、用户名、邮箱、密码哈希."""

    var id: Int
    var username: String
    var email: String
    var password_hash: String

    def __init__(out self):
        self.id = 0
        self.username = ""
        self.email = ""
        self.password_hash = ""

    @staticmethod
    def table_name() -> String:
        return "users"

    @staticmethod
    def columns() raises -> PythonObject:
        """INSERT 用到的列(排除自增 id)。"""
        var cols = Python.list()
        _ = cols.append(PythonObject("username"))
        _ = cols.append(PythonObject("email"))
        _ = cols.append(PythonObject("password_hash"))
        return cols

    def values(self) raises -> PythonObject:
        """与 columns() 一一对应的值。"""
        var vals = Python.list()
        _ = vals.append(PythonObject(self.username))
        _ = vals.append(PythonObject(self.email))
        _ = vals.append(PythonObject(self.password_hash))
        return vals


struct Bookmark(NovaModel):
    """一张 bookmarks 表:归属用户 + 标题 + URL."""

    var id: Int
    var user_id: Int
    var title: String
    var url: String

    def __init__(out self):
        self.id = 0
        self.user_id = 0
        self.title = ""
        self.url = ""

    @staticmethod
    def table_name() -> String:
        return "bookmarks"

    @staticmethod
    def columns() raises -> PythonObject:
        var cols = Python.list()
        _ = cols.append(PythonObject("user_id"))
        _ = cols.append(PythonObject("title"))
        _ = cols.append(PythonObject("url"))
        return cols

    def values(self) raises -> PythonObject:
        var vals = Python.list()
        _ = vals.append(PythonObject(self.user_id))
        _ = vals.append(PythonObject(self.title))
        _ = vals.append(PythonObject(self.url))
        return vals
