"""进程内冒烟：用 TestClient 验证 starter 模板的健康检查与 CRUD."""

from std.collections import List
from std.python import Python, PythonObject

from nova.testing import TestClient, body_text
from nova.testing.check import check

from main import build_app

def _str_to_bytes(s: String) raises -> List[UInt8]:
    """请求体字符串转 HTTP 层字节列表."""
    var out = List[UInt8]()
    var p = s.unsafe_ptr()
    for i in range(s.byte_length()):
        out.append(p.unsafe_offset(i)[])
    return out^

def _remove_if_exists(path: String) raises:
    _ = Python.evaluate(
        "lambda p: __import__('os').remove(p) if __import__('os').path.exists(p) else None"
    )(PythonObject(path))

def main() raises:
    _remove_if_exists("test_starter.db")
    var app = build_app("sqlite:///test_starter.db")
    var client = TestClient.from_app(app)

    var r0 = client.get("/health")
    check(r0.status == 200, "GET /health 应该 200")
    check(body_text(r0).find('"status":"ok"') >= 0, "健康检查响应体")

    var r1 = client.get("/api/items")
    check(r1.status == 200, "GET /api/items 应该 200")
    check(body_text(r1).find("[]") >= 0, "初始列表为空")

    var r2 = client.post("/api/items", body=_str_to_bytes('{"title":"first"}'))
    check(r2.status == 201, "POST 应返回 201")
    check(body_text(r2).find('"id":1') >= 0, "创建结果带自增 id")
    check(body_text(r2).find('"title":"first"') >= 0, "创建结果回显 title")

    var r3 = client.get("/api/items")
    check(body_text(r3).find('"title":"first"') >= 0, "列表包含新条目")

    var r4 = client.get("/api/items/1")
    check(r4.status == 200, "GET /api/items/1 应该 200")
    check(body_text(r4).find('"title":"first"') >= 0, "单条查询返回正确标题")

    var r5 = client.get("/api/items/999")
    check(r5.status == 404, "不存在的 id 应 404")

    var r6 = client.post("/api/items", body=_str_to_bytes('{"title":""}'))
    check(r6.status == 422, "空 title 应 422")

    var r7 = client.delete("/api/items/1")
    check(r7.status == 200, "DELETE 应该 200")
    var r8 = client.get("/api/items/1")
    check(r8.status == 404, "删除后应 404")

    print("starter smoke passed")
