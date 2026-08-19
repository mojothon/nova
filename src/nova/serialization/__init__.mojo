"""Nova request-body serialization — FastAPI-style typed deserialization."""

from nova.serialization.body import (
    parse_body,
    BodyResult,
    Validatable,
    BodyParser,
)
