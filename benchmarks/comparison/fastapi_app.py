"""FastAPI counterpart of nova_app.mojo (no docs routes, no middleware)."""

from fastapi import FastAPI

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/api/items")
def items():
    return [
        {"id": 1, "title": "alpha"},
        {"id": 2, "title": "beta"},
        {"id": 3, "title": "gamma"},
    ]
