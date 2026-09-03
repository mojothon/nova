"""``/api/todos`` 资源的路由处理器(第 2 章:只有列表)."""

from std.python import Python, PythonObject



from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json



from app.db import get_engine

from app.models import Todo





def _to_list(rows: PythonObject) raises -> PythonObject:

    """把 SQLite 的行(元组)变成带列名的 dict 列表.



    整个转换交给 Python 一行 lambda:干净、避免手写 JSON 转义。

    """

    var convert = Python.evaluate(

        "lambda rows: [{'id': r[0], 'title': r[1], 'done': bool(r[2])} for r in rows]"

    )

    return convert(rows)





def _dumps(v: PythonObject) raises -> String:

    """Python json.dumps:自动处理转义与 Unicode."""

    return String(Python.import_module("json").dumps(v, ensure_ascii=False))





def list_todos(req: NovaRequest) raises -> Response:

    """GET /api/todos —— 返回全部待办."""

    var engine = get_engine()

    var rows = engine.find_all[Todo]()

    return json(_dumps(_to_list(rows)) + "\n")

