"""第 6 章:用 TestClient 从进程内完整验证 Todo API.



运行: pixi run test

不需要真的启动 HTTP 服务器——TestClient 直接在内存里驱动应用。

"""

from std.collections import List

from std.python import Python, PythonObject



from nova.testing import TestClient, body_text

from nova.testing.check import check



from main import build_app





def _str_to_bytes(s: String) raises -> List[UInt8]:

    """把请求体字符串变成 HTTP 层要的字节列表."""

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

    # 每个测试进程一个干净数据库。

    _remove_if_exists("test_todo.db")

    var app = build_app("sqlite:///test_todo.db")

    var client = TestClient.from_app(app)



    # 1. 健康检查

    var r0 = client.get("/health")

    check(r0.status == 200, "/health 应该 200")

    check(body_text(r0).find('"status": "ok"') >= 0, "/health 响应体")



    # 2. 空列表

    var r1 = client.get("/api/todos")

    check(r1.status == 200, "GET /api/todos 应该 200")

    check(body_text(r1).find("[]") >= 0, "初始列表为空")



    # 3. 创建

    var r2 = client.post("/api/todos", body=_str_to_bytes('{"title": "buy milk"}'))

    check(r2.status == 201, "POST 应返回 201")

    var b2 = body_text(r2)

    check(b2.find('"id": 1') >= 0, "创建结果带自增 id=1")

    check(b2.find('"title": "buy milk"') >= 0, "创建结果回显 title")



    # 4. 列表现在有数据了

    var r3 = client.get("/api/todos")

    check(body_text(r3).find('"title": "buy milk"') >= 0, "列表包含新创建的待办")



    # 5. 查单条

    var r4 = client.get("/api/todos/1")

    check(r4.status == 200, "GET /api/todos/1 应该 200")

    check(body_text(r4).find('"done": false') >= 0, "done 默认是 false")



    # 6. 不存在的 id -> 404

    var r5 = client.get("/api/todos/999")

    check(r5.status == 404, "查不到应返回 404")



    # 7. 空标题 -> 422(被 TodoIn 的 schema 拦下)

    var r6 = client.post("/api/todos", body=_str_to_bytes('{"title": ""}'))

    check(r6.status == 422, "空 title 应 422")



    # 8. 删除后再查 -> 404

    var r7 = client.delete("/api/todos/1")

    check(r7.status == 200, "DELETE 应该 200")

    var r8 = client.get("/api/todos/1")

    check(r8.status == 404, "删除后应 404")



    print("教程冒烟测试全部通过 ✓")

