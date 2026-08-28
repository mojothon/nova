"""Nova HTTP layer — request parsing, response building, SSE support.

``nova.http`` is the **single public window onto the HTTP stack**: every
HTTP primitive (``Request``/``Response``, ``HttpClient``, ``HeaderMap``,
``Cancel``, ``ChunkSource``, cookies, forms, content encodings, auth,
URL parsing, server entry points) is re-exported here from Flare.
Application and framework code must import from ``nova.http`` — never
``flare.http`` directly — so a future Flare swap touches only this
package.
"""
from nova.http.auth import Auth, BasicAuth, BearerAuth
from nova.http.body import Body, ChunkSource, InlineBody, ChunkedBody
from nova.http.cancel import Cancel, CancelCell, CancelReason
from nova.http.client import HttpClient, HttpDownload, get, post, put, delete, head
from nova.http.cookie import (
    Cookie, CookieJar, SameSite, parse_cookie_header, parse_set_cookie_header,
)
from nova.http.encoding import Encoding, compress_gzip, compress_brotli
from nova.http.error import HttpError, TooManyRedirects
from nova.http.form import FormData, parse_form_urlencoded, urlencode, urldecode
from nova.http.handler import Handler, FnHandler, CancelHandler, ViewHandler
from nova.http.headers import HeaderMap, HeaderInjectionError
from nova.http.multipart import MultipartPart, MultipartForm, parse_multipart_form_data
from nova.http.request import Request, Method
from nova.http.response import Response, Status, stream_response
from nova.http.server import HttpServer, ServerConfig, not_found
from nova.http.url import Url, UrlParseError

from nova.http.responses import (
    json,
    html,
    text,
    redirect,
    set_cookie,
    json_response,
    json_response_list,
    negotiate,
    negotiate_response,
)
from nova.http.static import StaticFiles
from nova.http.template import TemplateResponse, TemplateRegistry
from nova.http.streaming import (
    BackgroundStreamSource,
    background_stream_response,
    ndjson_response,
    StreamingResponse,
)
