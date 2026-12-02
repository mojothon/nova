"""教程手写的两个中间件:兜底 recovery 与访问日志 logger.



中间件就是一个函数:``(NovaRequest, Pipeline) -> Response``。

``pipeline.next(req)`` 把请求继续往下传,返回值是最终响应。

"""

from std.python import Python

from std.time import perf_counter_ns



from nova.core.request import NovaRequest

from nova.middlewares.pipeline import Pipeline

from nova.http import Response

from nova.http.responses import json





def _s(v: Int) raises -> String:

    """Int -> String(经 Python str,避免手写)."""

    return String(Python.evaluate("lambda x: str(x)")(Python.int(v)))





def recovery_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:

    """最外层:任何未捕获异常都变成 500 JSON,而不是裸崩溃."""

    try:

        return pipeline.next(req^)

    except:

        print("[recovery] 未处理的异常 -> 返回 500")

        return json('{"error": "internal server error"}', 500)





def logger_middleware(var req: NovaRequest, pipeline: Pipeline) raises -> Response:

    """逐条记录访问日志(方法、路径、状态码、耗时)."""

    # req 会在 pipeline.next(req^) 中被转移,先把要用的字段拷出来。

    var method = req.method

    var url = req.url

    var t0 = perf_counter_ns()

    var resp = pipeline.next(req^)

    var ms = (perf_counter_ns() - t0) // 1_000_000

    print("[logger] " + method + " " + url + " -> " + _s(resp.status) + " (" + _s(ms) + " ms)")

    return resp^

