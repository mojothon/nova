"""``/api/todos`` 资源的路由处理器.

每个处理器是一个普通函数:接收 ``NovaRequest``,返回 ``Response``。
"""

from std.collections import List
from std.python import Python

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, json_response, json_response_list
from nova.serialization.body import parse_body

from app.db import get_engine
from app.models import Todo, TodoIn


def list_todos(req: NovaRequest) raises -> Response:
    """GET /api/todos —— 返回全部待办.

    ``find_all`` 给的是**原生行**(``List[Row]``),不是 Python 元组:按列名取值,
    再由 ``json_response_list`` 按结构体字段序列化 —— 转义交给框架,不手拼字符串。
    """
    var engine = get_engine()
    var rows = engine.find_all[Todo]()
    var todos = List[Todo]()
    for i in range(len(rows)):
        var row = rows[i].copy()
        var todo = Todo()
        todo.id = row.get("id").as_int()
        todo.title = row.get("title").as_text()
        todo.done = row.get("done").as_bool()
        todos.append(todo^)
    return json_response_list(todos)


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
    todo.id = engine.save[Todo](todo)
    return json_response(todo, 201)


def _parse_id(raw: String) raises -> Int:
    """把路径参数转成 Int;不是整数时抛错(handler 转 400)."""
    return Int(py=Python.int(raw))


def get_todo(req: NovaRequest) raises -> Response:
    """GET /api/todos/{id} —— 返回单条待办或 404.

    查不到时 ``find_by_id`` 返回**空行**(``len(row) == 0``),不是 Python 的
    ``None`` —— 「没有这一行」与「行里字段是空」因此不会被混为一谈。
    """
    var tid: Int
    try:
        tid = _parse_id(req.param("id"))
    except:
        return json('{"error": "id must be an integer"}', 400)
    var engine = get_engine()
    var row = engine.find_by_id[Todo](tid)
    if len(row) == 0:
        return json('{"error": "todo not found"}', 404)
    var todo = Todo()
    todo.id = row.get("id").as_int()
    todo.title = row.get("title").as_text()
    todo.done = row.get("done").as_bool()
    return json_response(todo)


def delete_todo(req: NovaRequest) raises -> Response:
    """DELETE /api/todos/{id} —— 删除一条待办."""
    var tid: Int
    try:
        tid = _parse_id(req.param("id"))
    except:
        return json('{"error": "id must be an integer"}', 400)
    var engine = get_engine()
    var deleted = engine.delete_by_id[Todo](tid)
    if deleted == 0:
        return json('{"error": "todo not found"}', 404)
    return json('{"ok": true}\n')
