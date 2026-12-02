"""Mock OpenAI-compatible ``/chat/completions`` server for agent + LLM tests.

Simulates an LLM with configurable behavior (``mode``):

- ``tool`` (default): first request (no ``role="tool"`` message) returns
  a tool call for the tool named by ``--tool``; once a tool result is in
  the history it answers with a final string echoing the result.
- ``peer``: first request calls the ``call_agent`` tool (multi-agent
  routing); once the peer result is in the history it answers
  "Peer echoed: <tool result>".
- ``direct``: always answers immediately without tool calls.
- ``unknown``: requests a tool that no MCP client provides.
- ``loop``: always requests a tool call (never answers) — used to test
  the ``max_turns`` guard.
- ``parallel``: the first request returns TWO tool calls at once (``add``
  and ``greet``, OpenAI parallel function calling); once both tool
  results are in the history it answers "Parallel: <result1> | <result2>"
  — used to test the agent's parallel tool executor.
- ``tool_bad``: like ``tool`` but the first request calls ``add`` with the
  ``bad`` flag, so the MCP mock returns output that violates ``add``'s
  declared integer outputSchema — used to test the agent's tool-result
  schema-validation payload.
- ``fail``: always answers with HTTP 500 — used as the primary endpoint
  when testing the agent's backup-endpoint failover.

LLM provider additions (native-HTTP ``OpenAIProvider`` tests):

- Requests with ``"stream": true`` get an SSE sequence: two content-delta
  chunks, a finish-reason chunk, then ``data: [DONE]`` (the stream text is
  fixed so tests can assert the joined deltas).
- ``--require-key <key>``: when present, every request must carry
  ``Authorization: Bearer <key>``; anything else gets a 401.  Without it
  auth is not checked, so older agent tests keep working unchanged.

Prints its listening port on stdout for the test harness.

Usage::

    python openai_mock_server.py [port] [mode] [tool] [--require-key KEY]
"""

import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from mock_watchdog import start_parent_watchdog


class _State:
    mode = "tool"
    tool_name = "add"
    tool_args = '{"a": 1, "b": 2}'
    require_key = ""
    require_tools = False
    no_usage = False


STREAM_TEXT = "Hello from streaming mock!"


def _json_response(handler, status, payload):
    data = json.dumps(payload).encode("utf-8")
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(data)))
    handler.end_headers()
    handler.wfile.write(data)


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        if self.path != "/v1/chat/completions":
            self.send_error(404, f"unknown path {self.path}")
            return

        if _State.require_key:
            auth = self.headers.get("Authorization", "")
            if auth != "Bearer " + _State.require_key:
                _json_response(
                    self,
                    401,
                    {
                        "error": {
                            "message": "Invalid authentication credentials",
                            "type": "invalid_request_error",
                        }
                    },
                )
                return

        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length)
        try:
            body = json.loads(raw.decode("utf-8"))
        except Exception:
            self.send_error(400, "bad JSON body")
            return

        if _State.require_tools and "tools" not in body:
            _json_response(
                self,
                400,
                {
                    "error": {
                        "message": "request carries no tools schema",
                        "type": "invalid_request_error",
                    }
                },
            )
            return

        if _State.mode == "fail":
            _json_response(
                self,
                500,
                {
                    "error": {
                        "message": "simulated upstream failure",
                        "type": "server_error",
                    }
                },
            )
            return

        if body.get("stream"):
            self._send_stream(body)
            return

        messages = body.get("messages", [])
        has_tool_result = any(m.get("role") == "tool" for m in messages)

        if _State.mode == "peer":
            if has_tool_result:
                tool_msgs = [
                    m.get("content", "") for m in messages if m.get("role") == "tool"
                ]
                result_text = tool_msgs[0] if tool_msgs else ""
                finish = "stop"
                message = {
                    "role": "assistant",
                    "content": "Peer echoed: " + str(result_text),
                }
            else:
                finish = "tool_calls"
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_peer",
                            "type": "function",
                            "function": {
                                "name": "call_agent",
                                "arguments": (
                                    '{"peer":"researcher",'
                                    '"message":"summarize the docs"}'
                                ),
                            },
                        }
                    ],
                }
        elif _State.mode == "direct":
            finish = "stop"
            message = {"role": "assistant", "content": "Hello, Nova agent!"}
        elif _State.mode == "echo":
            # Reply with the LAST user message VERBATIM: lets callers pin
            # the exact text an agent-as-tool forwarded (a dict-args flip
            # would forward a dict repr instead of the message field).
            finish = "stop"
            user_texts = [
                m.get("content", "") for m in messages if m.get("role") == "user"
            ]
            message = {
                "role": "assistant",
                "content": user_texts[-1] if user_texts else "",
            }
        elif _State.mode == "unknown":
            finish = "tool_calls"
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_9",
                        "type": "function",
                        "function": {
                            "name": "ghost_tool",
                            "arguments": "{}",
                        },
                    }
                ],
            }
        elif _State.mode == "loop":
            finish = "tool_calls"
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_loop",
                        "type": "function",
                        "function": {
                            "name": _State.tool_name,
                            "arguments": _State.tool_args,
                        },
                    }
                ],
            }
        elif _State.mode == "tool_bad":
            # First request calls add with the "bad" flag so the MCP mock
            # returns non-JSON ("not-a-number") that violates add's declared
            # integer outputSchema — proving the agent feeds back a
            # schema-mismatch payload instead of raw text, then answers.
            if has_tool_result:
                finish = "stop"
                message = {
                    "role": "assistant",
                    "content": "The sum of 1 and 2 is 3.",
                }
            else:
                finish = "tool_calls"
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_bad_1",
                            "type": "function",
                            "function": {
                                "name": "add",
                                "arguments": '{"a": 1, "b": 2, "bad": true}',
                            },
                        }
                    ],
                }
        elif _State.mode == "parallel":
            if has_tool_result:
                tool_msgs = [
                    str(m.get("content", "")) for m in messages if m.get("role") == "tool"
                ]
                finish = "stop"
                message = {
                    "role": "assistant",
                    "content": "Parallel: " + " | ".join(tool_msgs),
                }
            else:
                finish = "tool_calls"
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_par_1",
                            "type": "function",
                            "function": {
                                "name": "add",
                                "arguments": '{"a": 1, "b": 2}',
                            },
                        },
                        {
                            "id": "call_par_2",
                            "type": "function",
                            "function": {
                                "name": "greet",
                                "arguments": '{"name": "World"}',
                            },
                        },
                    ],
                }
        elif _State.mode == "parallel_unknown":
            # Mixed batch: one parallelizable MCP tool + one unknown
            # name.  The batch must come back empty (sequential
            # fallback), add executes there, then the unknown tool
            # surfaces its error.
            if has_tool_result:
                finish = "stop"
                message = {
                    "role": "assistant",
                    "content": "Mixed batch done.",
                }
            else:
                finish = "tool_calls"
                message = {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": "call_mix_1",
                            "type": "function",
                            "function": {
                                "name": "add",
                                "arguments": '{"a": 1, "b": 2}',
                            },
                        },
                        {
                            "id": "call_mix_2",
                            "type": "function",
                            "function": {
                                "name": "ghost_tool",
                                "arguments": "{}",
                            },
                        },
                    ],
                }
        elif has_tool_result:
            # The model saw the tool result and now answers.
            finish = "stop"
            message = {
                "role": "assistant",
                "content": "The sum of 1 and 2 is 3.",
            }
        else:
            # The model decides to call the first available tool.
            finish = "tool_calls"
            message = {
                "role": "assistant",
                "content": None,
                "tool_calls": [
                    {
                        "id": "call_1",
                        "type": "function",
                        "function": {
                            "name": _State.tool_name,
                            "arguments": _State.tool_args,
                        },
                    }
                ],
            }

        payload = {
            "id": "chatcmpl-mock",
            "object": "chat.completion",
            "model": body.get("model", "mock-gpt"),
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
        }
        # --no-usage omits the usage block entirely: the provider then
        # reports tokens as -1, driving the engine loop's estimate
        # fallback (the only path that exercises prompt/completion
        # token estimation).
        if not _State.no_usage:
            payload["usage"] = {
                "prompt_tokens": 12, "completion_tokens": 6, "total_tokens": 18,
            }
        data = json.dumps(payload).encode("utf-8")

        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_stream(self, body):
        """SSE-encode a streamed completion.

        In tool-calling modes (before a tool result is in the history)
        the tool call streams as split fragments — id/type, then name,
        then arguments in two pieces — so tests exercise the
        fragment-reassembly path.  Otherwise two content-delta chunks
        (split mid-text), a finish chunk and the ``[DONE]`` sentinel
        (text is fixed so tests can assert the joined deltas).
        """
        messages = body.get("messages", [])
        has_tool_result = any(m.get("role") == "tool" for m in messages)

        def frame(delta, finish):
            obj = {
                "id": "chatcmpl-mock-stream",
                "object": "chat.completion.chunk",
                "model": body.get("model", "mock-gpt"),
                "choices": [
                    {"index": 0, "delta": delta, "finish_reason": finish}
                ],
            }
            return ("data: " + json.dumps(obj) + "\n\n").encode("utf-8")

        resp = b""
        if _State.mode in ("tool", "loop", "unknown") and not has_tool_result:
            resp += frame(
                {"tool_calls": [{"index": 0, "id": "call_stream_1", "type": "function"}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"name": _State.tool_name}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"arguments": '{"a": 1'}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"arguments": ', "b": 2}'}}]},
                None,
            )
            resp += frame({}, "tool_calls")
        elif _State.mode == "parallel" and not has_tool_result:
            resp += frame(
                {"tool_calls": [{"index": 0, "id": "call_par_1", "type": "function"}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"name": "add"}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"arguments": '{"a": 1'}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 0, "function": {"arguments": ', "b": 2}'}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 1, "id": "call_par_2", "type": "function"}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 1, "function": {"name": "greet"}}]},
                None,
            )
            resp += frame(
                {"tool_calls": [{"index": 1, "function": {"arguments": '{"name": "World"}'}}]},
                None,
            )
            resp += frame({}, "tool_calls")
        else:
            text = STREAM_TEXT
            half = len(text) // 2
            if half > 0:
                resp += frame({"content": text[:half]}, None)
                resp += frame({"content": text[half:]}, None)
            else:
                resp += frame({"content": text}, None)
            resp += frame({}, "stop")
        resp += b"data: [DONE]\n\n"

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)

    def log_message(self, fmt, *args):  # silence request logging
        pass


def main():
    start_parent_watchdog()
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    if len(sys.argv) > 2:
        _State.mode = sys.argv[2]
    if (
        len(sys.argv) > 3
        and sys.argv[3] != "--require-key"
        and sys.argv[3] != "--require-tools"
    ):
        _State.tool_name = sys.argv[3]
        _State.tool_args = '{"a": 1, "b": 2}'
    _State.no_usage = "--no-usage" in sys.argv
    if "--require-key" in sys.argv:
        idx = sys.argv.index("--require-key")
        if idx + 1 < len(sys.argv):
            _State.require_key = sys.argv[idx + 1]
    if "--require-tools" in sys.argv:
        _State.require_tools = True
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
