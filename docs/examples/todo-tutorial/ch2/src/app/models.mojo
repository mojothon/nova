"""第 2 章:Todo 模型(一张 todos 表)."""

from std.python import Python, PythonObject



from nova.orm import NovaModel





struct Todo(NovaModel):

    var id: Int

    var title: String

    var done: Bool



    def __init__(out self):

        self.id = 0

        self.title = ""

        self.done = False



    @staticmethod

    def table_name() -> String:

        return "todos"



    @staticmethod

    def columns() raises -> PythonObject:

        """INSERT 用到的列(排除自增 id)."""

        var cols = Python.list()

        _ = cols.append(PythonObject("title"))

        _ = cols.append(PythonObject("done"))

        return cols



    def values(self) raises -> PythonObject:

        """与 columns() 一一对应的值."""

        var vals = Python.list()

        _ = vals.append(PythonObject(self.title))

        _ = vals.append(PythonObject(Bool(self.done)))

        return vals

