"""``nova.openapi`` — OpenAPI 3.0 spec generation + Swagger UI.

Provides:

- ``RouteDesc`` — route descriptor with optional request body schema.
- ``emit_openapi_json()`` — generate a complete OpenAPI 3.0 JSON document.
- ``swagger_ui_html()`` — return the Swagger UI HTML page that loads
  ``/openapi.json``.

Usage in ``main.mojo``::

    from nova.openapi import RouteDesc, emit_openapi_json, swagger_ui_html

    # Build route descriptors with schema info.
    var routes = List[RouteDesc]()
    # ... populate routes ...

    # Register /openapi.json endpoint.
    def openapi_json(req) raises -> Response:
        return json(emit_openapi_json(routes, "Nova API", "1.0.0"))

    # Register /docs endpoint.
    def docs(req) raises -> Response:
        return html(swagger_ui_html())

    app.get("/openapi.json", openapi_json)
    app.get("/docs", docs)
"""

from nova.openapi.gen import (
    emit_openapi_json,
    RouteDesc,
    auto_route_descs,
    emit_openapi_from_router,
)


def swagger_ui_html() -> String:
    """Return a complete Swagger UI HTML page.

    Loads swagger-ui-dist from CDN (unpkg) and points it at
    ``/openapi.json``.  No external assets needed — the page is
    fully self-contained except for the CDN scripts.
    """
    return String("""<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Nova API — Swagger UI</title>
  <link rel="stylesheet" href="https://unpkg.com/swagger-ui-dist@5/swagger-ui.css">
  <style>
    html { box-sizing: border-box; overflow: -moz-scrollbars-vertical; overflow-y: scroll; }
    *, *:before, *:after { box-sizing: inherit; }
    body { margin: 0; background: #fafafa; }
    .swagger-ui .topbar { background-color: #1b1b1f; }
    .swagger-ui .topbar .download-url-wrapper .select-label { display: flex; align-items: center; }
    .swagger-ui .info .title { color: #1b1b1f; font-size: 36px; }
    .swagger-ui .opblock-tag { font-size: 24px; }
  </style>
</head>
<body>
  <div id="swagger-ui"></div>
  <script src="https://unpkg.com/swagger-ui-dist@5/swagger-ui-bundle.js" crossorigin></script>
  <script src="https://unpkg.com/swagger-ui-dist@5/swagger-ui-standalone-preset.js" crossorigin></script>
  <script>
    window.onload = function() {
      SwaggerUIBundle({
        url: "/openapi.json",
        dom_id: "#swagger-ui",
        deepLinking: true,
        presets: [SwaggerUIBundle.presets.apis, SwaggerUIStandalonePreset],
        plugins: [SwaggerUIBundle.plugins.DownloadUrl],
        layout: "StandaloneLayout",
        defaultModelsExpandDepth: 1,
        defaultModelExpandDepth: 1,
        docExpansion: "list",
        filter: true,
        showExtensions: true,
        showCommonExtensions: true,
      });
    };
  </script>
</body>
</html>""")
