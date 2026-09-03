"""第二章:页面渲染开始.

渲染上下文 ctx 是 Python dict,Jinja2 直接消费。首页文案目前是英文
硬编码在模板里——第 6 章会把它们整体外置成 i18n 词条。
"""

from std.python import Python, PythonObject

from nova.core.request import NovaRequest
from nova.http import Response
from nova.http.template import TemplateResponse


def _dict_set(d: PythonObject, k: String, v: PythonObject) raises:
    """往 Python dict 里放一个键值。"""
    _ = Python.evaluate("lambda d, k, v: d.__setitem__(k, v)")(
        d, PythonObject(k), v
    )


def _render(name: String, ctx: PythonObject, status: Int = 200) raises -> Response:
    """渲染 templates/ 下的 Jinja2 模板为响应。"""
    return TemplateResponse.jinja2(name, ctx, status=status)


def _ctx(page: String) raises -> PythonObject:
    var d = Python.dict()
    _dict_set(d, "page", PythonObject(page))
    return d


def index_page(req: NovaRequest) raises -> Response:
    """GET / —— 首页。"""
    var d = _ctx("index")
    return _render("templates/index.html", d)
