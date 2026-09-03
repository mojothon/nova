"""数据模型与请求契约.



``Todo`` 是 ORM 模型:一张 ``todos`` 表。``TodoIn`` 是 POST 请求体的

"形状",nova 用它对 JSON 做结构化解析与字段校验。

"""

from std.python import Python, PythonObject



from nova.orm import NovaModel

from nova.validation import Schema, Field

from nova.serialization.body import Validatable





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





struct TodoIn(Defaultable, Movable, Validatable, Deinitable):

    var title: String



    def __init__(out self):

        self.title = ""



    def schema(self) raises -> Schema:

        """声明字段规则:title 必填且至少 1 个字符."""

        var s = Schema()

        var f = Field.required()

        f.min_length(1)

        s.field("title", f)

        return s^

