"""``/api/todos`` 资源的路由处理器(第 3 章:列表 + 创建)."""

from std.python import Python, PythonObject



from nova.core.request import NovaRequest

from nova.http import Response

from nova.http.responses import json

from nova.serialization.body import parse_body



from app.db import get_engine

from app.models import Todo, TodoIn





def _py_json() raises -> PythonObject:

    """获取 Python json 模块(import_module 本身有缓存,开销可忽略)."""

    return Python.import_module("json")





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

    return String(_py_json().dumps(v, ensure_ascii=False))





def list_todos(req: NovaRequest) raises -> Response:

    """GET /api/todos —— 返回全部待办."""

    var engine = get_engine()

    var rows = engine.find_all[Todo]()

    return json(_dumps(_to_list(rows)) + "\n")





def create_todo(req: NovaRequest) raises -> Response:

    """POST /api/todos —— 新建一条待办.



    请求体经 ``TodoIn`` 校验;不合规则自动返回 422。

    """

    var result = parse_body[TodoIn](req)

    if result.is_err():

        return result.error_response()



    var input = result.unwrap()

    var todo = Todo()

    todo.title = input.title  # done 保持默认 False



    var engine = get_engine()

    var new_id = engine.save[Todo](todo)



    var body = (

        '{"id": ' + String(new_id)

        + ', "title": ' + String(_py_json().dumps(PythonObject(todo.title), ensure_ascii=False))

        + ', "done": false}\n'

    )

    return json(body, 201)

