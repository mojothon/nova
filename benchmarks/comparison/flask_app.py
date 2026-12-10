"""Flask counterpart of nova_app.mojo (served by waitress, one thread)."""

from flask import Flask, jsonify

app = Flask(__name__)


@app.get("/health")
def health():
    return jsonify(status="ok")


@app.get("/api/items")
def items():
    return jsonify(
        [
            {"id": 1, "title": "alpha"},
            {"id": 2, "title": "beta"},
            {"id": 3, "title": "gamma"},
        ]
    )
