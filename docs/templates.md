# 模板引擎

Nova 集成了 Flare 内置模板引擎和 Jinja2（通过 Python interop）两种模板方案。

## Flare 内置模板

使用 `TemplateRegistry` 编译和管理模板：

```mojo
from nova.http.template import TemplateRegistry

var tpl = TemplateRegistry()

# 从字符串编译模板
tpl.add("greeting", "Hello, {{ name }}!")

# 从文件编译模板
tpl.add_file("base", "templates/base.html")

# 渲染并返回 Response
var ctx = Python.evaluate("lambda: {'name': 'World', 'title': 'Home'}")()
var resp = tpl.render_response("greeting", ctx)   # text/html; charset=utf-8
```

**模板语法**：使用 `{{ variable }}` 进行变量替换，`{% if %}` / `{% for %}` 进行控制流，`{% block %}` 进行继承。

**变量替换**：
```html
<p>Hello, {{ name }}!</p>
```

**安全过滤**：
```html
<!-- 自动 HTML 转义 -->
<div>{{ user_input }}</div>

<!-- 禁用转义 -->
<div>{{ user_input | safe }}</div>
```

**条件渲染**：
```html
{% if user.is_admin %}
  <a href="/admin">管理面板</a>
{% else %}
  <a href="/profile">个人中心</a>
{% endif %}
```

**循环**：
```html
<ul>
{% for item in items %}
  <li>{{ item.name }}</li>
{% endfor %}
</ul>
```

**模板继承**：
```html
<!-- base.html -->
<html>
<head><title>{% block title %}默认标题{% endblock %}</title></head>
<body>{% block content %}{% endblock %}</body>
</html>

<!-- page.html -->
{% extends "base.html" %}
{% block title %}我的页面{% endblock %}
{% block content %}
  <h1>Hello, {{ user }}!</h1>
{% endblock %}
```

使用 `render_response_extending()` 渲染继承模板。

**批量加载**：

```mojo
var tpl = TemplateRegistry()
tpl.load_dir("templates/")   # 编译所有 .html 文件
```

## Jinja2 集成

需要安装 `jinja2` 包 —— **2026-09-20 起它不再随 nova 的分发包自动安装**，见
[V2-12](plans/roadmap-v2.md)（之前是 `run` 依赖，现降为 `run_constraints` 的
可选依赖）。缺它时 `TemplateResponse.jinja2` 会明确告诉你装什么，而不是丢一个
认不出原因的 500：

```bash
pip install jinja2
```

```mojo
from std.python import Python
from nova.http.template import TemplateResponse

var ctx = Python.evaluate("lambda: {'items': ['Apple', 'Banana']}")()
var resp = TemplateResponse.jinja2("templates/list.html", ctx)

# 或直接渲染字符串
var resp = TemplateResponse.jinja2_string("Hello, {{ name }}!", ctx)
```

Jinja2 支持完整的 Jinja2 语法，包括过滤器、宏、继承等。

## 选择建议

| 场景 | 推荐引擎 |
|------|----------|
| 简单模板、Mojo 原生 | Flare 内置模板 |
| 复杂模板、Jinja2 生态 | Jinja2（Python interop） |
| 高性能要求 | Flare 内置模板 |
| 已有 Jinja2 模板 | Jinja2 |
