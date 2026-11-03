"""``/api/todos`` 资源的路由处理器(第 3 章:列表 + 创建)."""

from std.collections import List

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json_response, json_response_list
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
