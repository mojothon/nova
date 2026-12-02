"""Internationalization middleware for Nova — locale negotiation + catalog.

Mount with :func:`mount_i18n` (mirrors the ``nova.session`` independent-package
pattern: nothing is imported by the core package; applications opt in).  A
*catalog* is a Python dict ``{locale: {key: message}}`` supplied by the
application; messages may contain ``{name}`` placeholders.

Usage::

    from nova.app import Nova
    from nova.http import Response
    from nova.http.responses import text
    from nova.core.request import NovaRequest
    from nova.i18n import mount_i18n, locale, t, translate

    var app = Nova()

    var catalog = Python.dict()
    var en = Python.dict()
    en["greeting"] = PythonObject("Hello, {name}!")
    catalog["en"] = en
    var zh = Python.dict()
    zh["greeting"] = PythonObject("你好, {name}!")
    catalog["zh"] = zh

    var locales = List[String]()
    locales.append("en")
    locales.append("zh")
    mount_i18n(app, locales, "en", catalog, query_param="lang")

    def _hello(req: NovaRequest) raises -> Response:
        var params = Python.dict()
        params["name"] = PythonObject("World")
        return text(t(req, "greeting", params))

Per-request negotiation order: ``query_param`` > ``cookie`` >
``Accept-Language`` > ``default_locale``.  The resolved locale is exposed
through :func:`locale` and used by :func:`t`; :func:`i18n_context` returns a
Python dict with ``t(key, **kw)`` bound for Jinja2 template contexts.
"""
from std.collections import List
from std.python import Python, PythonObject

from nova.app import Nova
from nova.middlewares.pipeline import MiddlewareHandler, Pipeline
from nova.core.request import NovaRequest
from nova.http import Response
from nova.i18n.core import resolve_locale, translate as _core_translate
from nova.middlewares.configs import I18nConfig, middleware_config_i18n


# ── process-wide state (sys slot pattern: Mojo has no module globals) ─────


def _sys() raises -> PythonObject:
    return Python.import_module("sys")


def _catalog() raises -> PythonObject:
    try:
        return _sys()._nova_i18n_catalog
    except:
        return Python.dict()


def _default() raises -> String:
    try:
        return String(_sys()._nova_i18n_default)
    except:
        return ""


def _supported_list() raises -> List[String]:
    """Supported locales, read back from the process-wide mount.

    The count is parked next to the locale list at mount time: asking
    Python for ``len()`` meant compiling a lambda per request.
    """
    var out = List[String]()
    try:
        var sys_mod = _sys()
        var py = sys_mod._nova_i18n_locales
        var n = Int(py=Python.int(sys_mod._nova_i18n_locales_count))
        for i in range(n):
            out.append(String(py[i]))
    except:
        pass
    return out^


def _supported_locale(locale: String) raises -> String:
    """Canonical supported tag for *locale* (``""`` when unsupported)."""
    var items = _supported_list()
    var idx = _find_s(items, locale)
    if idx >= 0:
        return items[idx]
    return ""


def _find_s(items: List[String], s: String) raises -> Int:
    var target = s.lower()
    for i in range(len(items)):
        if items[i].lower() == target:
            return i
    return -1


def _list_to_python(items: List[String]) raises -> PythonObject:
    """Convert to a Python list (mount time, not per request)."""
    var py = Python.list()
    for i in range(len(items)):
        _ = py.append(PythonObject(items[i]))
    return py


def _di_set(di: PythonObject, key: String, value: PythonObject) raises:
    """``di[key] = value`` — direct call; no per-request lambda compile."""
    _ = di.__setitem__(PythonObject(key), value=value)


# ── middleware ─────────────────────────────────────────────────────────────


def _i18n_fn(var req: NovaRequest, pipeline: Pipeline) raises -> Response:
    """Negotiate the request locale and stash it in ``req.di``."""
    var config = pipeline.cfg().value()[].i18n.copy()
    var cookie_name = config.cookie_name
    var query_param = config.query_param

    var selected = ""

    # 1. explicit override via query parameter
    if query_param != "":
        var qv = req.query(query_param)
        if qv != "":
            selected = _supported_locale(qv)

    # 2. locale pinned in a cookie
    if selected == "" and cookie_name != "":
        var cv = req.cookies().get(cookie_name)
        if cv != "":
            selected = _supported_locale(cv)

    # 3. standard Accept-Language negotiation
    if selected == "":
        var accept = req.header("Accept-Language")
        if accept != "":
            selected = resolve_locale(
                accept, _supported_list(), _default()
            )

    if selected == "":
        selected = _default()

    _di_set(req.di_ensure(), "_nova_i18n_locale", PythonObject(selected))
    return pipeline.next(req^)


def mount_i18n(
    mut app: Nova,
    locales: List[String],
    default_locale: String,
    catalog: PythonObject,
    cookie_name: String = "",
    query_param: String = "",
) raises -> MiddlewareHandler:
    """Register the locale-negotiation middleware on ``app``.

    ``locales`` lists the supported locale tags (e.g. ``["en", "zh"]``);
    ``default_locale`` is used when negotiation finds nothing and must be in
    ``locales``.  ``catalog`` is a Python dict ``{locale: {key: message}}``;
    messages with ``{name}`` placeholders are interpolated by :func:`t` /
    :func:`translate` / the template context from :func:`i18n_context`.

    ``cookie_name`` optionally pins the locale in a cookie across requests;
    ``query_param`` optionally lets ``?<query_param>=<locale>`` override both
    the cookie and ``Accept-Language``.

    Negotiation order: ``query_param`` > ``cookie`` > ``Accept-Language`` >
    ``default_locale``.  Unsupported values from the query param or cookie are
    ignored and fall through to the next source.
    """
    var locales_py = _list_to_python(locales)

    # Mount-time validation, done in Mojo: ``len(locales)`` is a Mojo
    # length and the two Python questions are plain ``builtins`` /
    # ``operator`` attributes, so mounting compiles no source.
    var valid = len(locales) > 0
    if valid:
        var has_default = False
        for i in range(len(locales)):
            if locales[i] == default_locale:
                has_default = True
        valid = has_default
    if valid:
        var builtins = Python.import_module("builtins")
        var operator = Python.import_module("operator")
        var dict_type = builtins.dict
        var i = 0
        while valid and i < len(locales):
            var tag = PythonObject(locales[i])
            if Int(py=Python.int(operator.contains(catalog, tag))) == 0:
                valid = False
            elif (
                Int(
                    py=Python.int(
                        builtins.isinstance(catalog[tag], dict_type)
                    )
                )
                == 0
            ):
                valid = False
            i += 1
    if not valid:
        raise Error(
            "i18n: invalid mount — 'locales' must be non-empty, "
            + "'default_locale' must be in 'locales', and every locale must "
            + "have a dict bucket in 'catalog'"
        )

    var sys_mod = _sys()
    sys_mod._nova_i18n_catalog = catalog
    sys_mod._nova_i18n_default = PythonObject(default_locale)
    sys_mod._nova_i18n_locales = locales_py
    sys_mod._nova_i18n_locales_count = Python.int(len(locales))

    # The two readings above (cookie name, query param) travel with the
    # handler. The catalog below does not: it is still process-wide state on
    # ``sys``, because it *is* the translations — two mounts with different
    # catalogs in one process remain last-write-wins. Narrowing that means
    # moving the catalog into Mojo too, which is a separate change.
    var cfg = middleware_config_i18n(I18nConfig(cookie_name, query_param))
    app.add_middleware(MiddlewareHandler(_i18n_fn, cfg.copy()))
    return MiddlewareHandler(_i18n_fn, cfg^)


# ── handler-side API ───────────────────────────────────────────────────────


def locale(req: NovaRequest) raises -> String:
    """Resolved locale for this request (the default when no negotiation)."""
    try:
        var value = req.di["_nova_i18n_locale"]
        return String(value)
    except:
        return _default()


def t(
    req: NovaRequest,
    key: String,
    var params: Optional[PythonObject] = None,
) raises -> String:
    """Translate *key* for this request's locale.

    Falls back to the default locale, then to *key* itself.  ``{name}``
    placeholders are interpolated from *params* (a Python dict) when given.
    """
    return _core_translate(_catalog(), locale(req), _default(), key, params)


def translate(
    locale_: String,
    key: String,
    var params: Optional[PythonObject] = None,
) raises -> String:
    """Translate *key* for an explicit locale (no request needed)."""
    return _core_translate(_catalog(), locale_, _default(), key, params)


def _context_factory() raises -> PythonObject:
    """The ``{'t': ...}`` builder — compiled once per process, not per call.

    ``t`` has to be a *Python* callable accepting ``**kwargs``, because
    Jinja2 renders ``{{ t('greeting', name='World') }}`` and no
    ``builtins`` attribute has that shape — ``dict`` takes a mapping and
    ``str.format`` takes a fixed format string.  So this one piece of
    Python source is unavoidable; what matters is that it is compiled
    here rather than per request, where a ``Python.evaluate`` costs
    ~19 µs of pure parsing on every call.
    """
    try:
        return _sys()._nova_i18n_ctx_factory
    except:
        pass
    var builder = Python.evaluate(
        "lambda cat, defl, loc: {'t': lambda key, **kw: "
        "(lambda s: s.format_map("
        "type('_NovaMissing', (dict,), "
        "{'__missing__': lambda self, k: '{' + k + '}'})(kw)) "
        "if s else key)("
        "cat.get(loc, {}).get(key) or cat.get(defl, {}).get(key) or '')}"
    )
    var sys_mod = _sys()
    sys_mod._nova_i18n_ctx_factory = builder
    return builder


def i18n_context(req: NovaRequest) raises -> PythonObject:
    """Python dict with ``t(key, **kw)`` bound to this request's locale.

    Merge it into a Jinja2 template context so templates can render
    ``{{ t('greeting', name='World') }}``.  Missing placeholders are left
    as-is; unknown keys return the key itself.
    """
    var loc = locale(req)
    return _context_factory()(_catalog(), _default(), PythonObject(loc))
