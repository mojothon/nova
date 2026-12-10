"""Nova starter —— 最小 JSON API：健康检查 + SQLite CRUD.

把整个 `starter/` 目录复制到你的项目位置，然后：

    pixi install
    pixi run dev

服务监听 http://127.0.0.1:8000 ，`GET /health` 返回 `{"status":"ok"}`.

所有逻辑都在本文件里，方便第一次接触 Nova 时一眼看全.
"""

from std.collections import List
from std.python import Python, PythonObject

from nova.app import Nova
from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.responses import json, json_response, json_response_list
from nova.orm import Engine, NovaModel, SQLiteFFIDriver
from nova.serialization.body import Validatable, parse_body
from nova.validation import Field, Schema

struct Item(NovaModel):
    """一张 `items` 表：自增 id + 标题."""

    var id: Int
    var title: String

    def __init__(out self):
        self.id = 0
        self.title = ""

    @staticmethod
    def table_name() -> String:
        return "items"

    @staticmethod
    def columns() raises -> PythonObject:
        """INSERT 用到的列（排除自增 id）."""
        var cols = Python.list()
        _ = cols.append(PythonObject("title"))
        return cols

    def values(self) raises -> PythonObject:
        """与 columns() 一一对应的值."""
        var vals = Python.list()
        _ = vals.append(PythonObject(self.title))
        return vals

struct ItemIn(Defaultable, Movable, Validatable, Deinitable):
    """POST 请求体契约：title 必填且至少 1 个字符."""

    var title: String

    def __init__(out self):
        self.title = ""

    def schema(self) raises -> Schema:
        var s = Schema()
        var f = Field.required()
        f.min_length(1)
        s.field("title", f)
        return s^

def init_db(dsn: String) raises:
    """建表并把 dsn 钉在 Python sys 模块上，供 handler 重开连接."""
    var engine = Engine.connect(dsn)
    engine.create_all[Item]()
    var sys_mod = Python.import_module("sys")
    sys_mod._nova_starter_dsn = dsn

def get_engine() raises -> Engine[SQLiteFFIDriver]:
    """用 init_db 钉住的 dsn 重开一条连接，用完即弃."""
    var sys_mod = Python.import_module("sys")
    return Engine.connect(String(sys_mod._nova_starter_dsn))

def health(req: NovaRequest) raises -> Response:
    """GET /health —— 部署探针."""
    return json('{"status":"ok"}')

def list_items(req: NovaRequest) raises -> Response:
    """GET /api/items —— 列出全部条目."""
    var engine = get_engine()
    var rows = engine.find_all[Item]()
    var items = List[Item]()
    for i in range(len(rows)):
        var row = rows[i].copy()
        var item = Item()
        item.id = row.get("id").as_int()
        item.title = row.get("title").as_text()
        items.append(item^)
    return json_response_list(items)

def create_item(req: NovaRequest) raises -> Response:
    """POST /api/items —— 新建条目，返回 201."""
    var result = parse_body[ItemIn](req)
    if result.is_err():
        return result.error_response()
    var input = result.unwrap()
    var item = Item()
    item.title = input.title
    var engine = get_engine()
    item.id = engine.save[Item](item)
    return json_response(item, 201)

def _parse_id(raw: String) raises -> Int:
    """路径参数转整数；非整数时抛错，handler 转 400."""
    return Int(py=Python.int(raw))

def get_item(req: NovaRequest) raises -> Response:
    """GET /api/items/{id} —— 单条查询或 404."""
    var iid: Int
    try:
        iid = _parse_id(req.param("id"))
    except:
        return json('{"error":"id must be an integer"}', 400)
    var engine = get_engine()
    var row = engine.find_by_id[Item](iid)
    if len(row) == 0:
        return json('{"error":"item not found"}', 404)
    var item = Item()
    item.id = row.get("id").as_int()
    item.title = row.get("title").as_text()
    return json_response(item)

def delete_item(req: NovaRequest) raises -> Response:
    """DELETE /api/items/{id} —— 删除条目."""
    var iid: Int
    try:
        iid = _parse_id(req.param("id"))
    except:
        return json('{"error":"id must be an integer"}', 400)
    var engine = get_engine()
    if engine.delete_by_id[Item](iid) == 0:
        return json('{"error":"item not found"}', 404)
    return json('{"ok":true}\n')

def build_app(dsn: String = "sqlite:///starter.db") raises -> Nova:
    """组装应用；dsn 参数化让测试指向自己的临时库."""
    init_db(dsn)
    var app = Nova()
    app.get("/health", health)
    app.get("/api/items", list_items)
    app.post("/api/items", create_item)
    app.get("/api/items/{id}", get_item)
    app.delete("/api/items/{id}", delete_item)
    return app^

def main() raises:
    var app = build_app()
    print("Nova starter 运行在 http://127.0.0.1:8000 (GET /health)")
    app.run(host="127.0.0.1", port=8000)
