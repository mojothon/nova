"""Nova Layer 3.5: Middleware Pipeline (Onion Model)."""

from flare.http import Response
from std.collections import List
from std.memory import Pointer
from std.memory.alloc import unsafe_alloc
from nova.core.request import NovaRequest


# ── MiddlewareHandler ──────────────────────────────────────────────────────
# Mojo 1.0b2 不允许将函数类型直接放入 List 泛型参数（编译器将
# ``def(NovaRequest, Pipeline) raises -> Response`` 解析为 trait 类型而
# 非具体 struct）。用 MiddlewareHandler 包装函数指针——与
# RouteHandler / FnHandler 相同的模式。
#
# 中间件函数签名（供实现者参考）:
#   def my_mw(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
#       # before …
#       var resp = pipeline.next(req^)
#       # after …
#       return resp
#
# 必须使用 ``raises thin``（具体函数指针类型），不能使用裸 ``raises``（trait）。
struct MiddlewareHandler(Movable, Copyable):
    var f: def(var NovaRequest, Pipeline) raises thin -> Response

    @always_inline
    def __init__(
        out self,
        f: def(var NovaRequest, Pipeline) raises thin -> Response,
    ):
        self.f = f


# ── Pipeline ───────────────────────────────────────────────────────────────

struct Pipeline(Movable):
    """
    中间件洋葱管道.

    将 ``middlewares`` 链与最终 ``handler`` 串联：依次调用每个中间件，
    到达洋葱核心时直接调用 handler 函数。

    ``index_ptr`` 是堆分配的 ``Int``：Mojo 1.0b2 只有 ``def``，
    ``def`` 不支持非 ``self`` 参数的可变借用，因此将可变索引放在
    ``UnsafePointer`` 上——通过指针解引用即可在读借用的 Pipeline
    上安全递增。
    """
    var middlewares: List[MiddlewareHandler]
    var handler: def(NovaRequest) raises thin -> Response
    var index_ptr: Pointer[Int, MutUntrackedOrigin]

    def __init__(
        out self,
        var middlewares: List[MiddlewareHandler],
        handler: def(NovaRequest) raises thin -> Response,
    ):
        self.middlewares = middlewares^
        self.handler = handler
        self.index_ptr = unsafe_alloc[Int](1)
        self.index_ptr[] = 0

    def next(self, var req: NovaRequest) raises -> Response:
        """执行下一个中间件，或者到达洋葱核心（最终 handler）."""
        if self.index_ptr[] < len(self.middlewares):
            var idx = self.index_ptr[]
            self.index_ptr[] = idx + 1
            # 直接访问 list 元素的 f 字段，不额外拷贝 MiddlewareHandler
            return self.middlewares[idx].f(req^, self)
        # 中间件执行完毕，直接调用最终 handler
        return self.handler(req^)

    def __deinit__(deinit self):
        # 释放 UnsafePointer 分配的内存，防止内存泄漏
        self.index_ptr.unsafe_free()
