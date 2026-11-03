"""``/api/todos`` 资源的路由处理器(第 2 章:只有列表)."""

from std.collections import List

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json_response_list

from app.db import get_engine
from app.models import Todo


def list_todos(req: NovaRequest) raises -> Response:
    """GET /api/todos —— 返回全部待办."""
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
