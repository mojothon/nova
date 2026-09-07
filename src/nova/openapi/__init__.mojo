"""``nova.openapi`` — OpenAPI 3.0 spec generation + Swagger UI.

Provides:

- ``RouteDesc`` — route descriptor with optional request/response
  JSON-Schema fragments and per-route security-scheme overrides.
- ``SecurityScheme`` — declaration of extra ``components/securitySchemes``
  (``http``/``apiKey``) beyond the built-in ``bearerAuth``.
- ``struct_json_schema[T]()`` — auto-derive a JSON-Schema object
  fragment from a Mojo struct's fields (compile-time reflection).
- ``emit_openapi_json()`` / ``emit_openapi_from_router()`` — generate a
  complete OpenAPI 3.0 JSON document (customisable ``servers`` URL).
- ``swagger_ui_html()`` — return the Swagger UI HTML page that loads
  ``/openapi.json``.

Nova applications get this out of the box — ``run()`` mounts
``/openapi.json`` + ``/docs`` automatically (see
``Nova.mount_openapi_docs`` / ``Nova.disable_openapi_docs`` /
``Nova.set_openapi_docs``).  Endpoints the application registered
itself under those paths are always kept.

Typical usage in ``main.mojo``::

    var app = Nova()
    app.set_openapi_docs("My API", "1.0.0", "API description")
    app.get("/users", list_users)
    app.run("127.0.0.1", 8080)  # serves /openapi.json + /docs

Only reach for the manual pieces below when you need full control
(custom spec endpoint, hand-built schema, extra security schemes)::

    from nova.openapi import RouteDesc, emit_openapi_json, swagger_ui_html

    var routes = List[RouteDesc]()
    # ... populate routes ...
    app.get("/openapi.json", lambda req: json(emit_openapi_json(routes^, "Nova API", "1.0.0")))
    app.get("/docs", lambda req: html(swagger_ui_html()))
"""

from nova.openapi.gen import (
    emit_openapi_json,
    RouteDesc,
    SecurityScheme,
    SchemaComponent,
    schema_component,
    auto_route_descs,
    emit_openapi_from_router,
    struct_json_schema,
    path_tag,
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
