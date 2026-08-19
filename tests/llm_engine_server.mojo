"""MAX Engine demo server — Nova + 进程内 LLM 推理 + SSE 流式渲染.

方向二的端到端演示:在 Nova 进程内直接驱动 MAX Engine 推理,无需
任何外部推理服务(FastAPI→vLLM IPC 全部消除)。

运行::

    pixi run mojo run -I src examples/llm_engine_server.mojo

或构建后运行::

    pixi run mojo build -I src examples/llm_engine_server.mojo -o llm_engine_server
    ./llm_engine_server --port 8080

端点:
- ``GET /`` — 带输入框的演示页(浏览器打开即用,fetch 流式渲染 SSE)
- ``POST /v1/chat`` — ``{"prompt": "...", "max_tokens": 64}``,返回 SSE 流

模型:默认 ``/tmp/qwen2.5-0.5b-f32``(bf16→float32 转换的本地副本),
可用环境变量 ``NOVA_LLM_MODEL_PATH`` 覆盖。在具备 CUDA 12.1+ 驱动
的机器上改 ``MaxEngineProvider(quantization_encoding=...)`` 即走 GPU。
"""

from std.collections import List
from std.python import Python

from flare.http import Response
from nova import Nova
from nova.core.request import NovaRequest
from nova.http.responses import html
from nova.http.sse import stream_sse_response
from nova.llm import MaxEngineProvider, Message, ChatRequest


def _model_path() raises -> String:
    """Model path from ``NOVA_LLM_MODEL_PATH`` env, else the default."""
    var os = Python.import_module("os")
    var p = os.getenv("NOVA_LLM_MODEL_PATH")
    var is_none = Int(py=Python.evaluate("lambda x: x is None")(p))
    if is_none == 1:
        return "/tmp/qwen2.5-0.5b-f32"
    return String(p)


def handle_chat(req: NovaRequest) raises -> Response:
    """POST /v1/chat — parse prompt, run MAX Engine, stream as SSE."""
    var body = req.json()
    var prompt = ""
    var max_tokens = 64
    if body.is_object():
        var keys = body.object_keys()
        for i in range(len(keys)):
            if keys[i] == "prompt":
                prompt = body.get("prompt")
            elif keys[i] == "max_tokens":
                max_tokens = Int(body.get("max_tokens"))
    if prompt == "":
        prompt = "The capital of France is"

    var msgs = List[Message]()
    msgs.append(Message.user(prompt))
    var engine = MaxEngineProvider(model_path=_model_path())
    var ch = engine.chat_to_sse(
        ChatRequest(messages=msgs, max_tokens=max_tokens)
    )
    return stream_sse_response(ch^)


def handle_index(req: NovaRequest) raises -> Response:
    """GET / — minimal demo page that streams the SSE reply inline."""
    var page = String(
        """<!DOCTYPE html>
<html lang="zh">
<head>
<meta charset="utf-8">
<title>Nova × MAX Engine</title>
<style>
  body { font-family: system-ui, sans-serif; max-width: 720px; margin: 3rem auto; padding: 0 1rem; }
  textarea { width: 100%; min-height: 80px; font-size: 1rem; }
  button { font-size: 1rem; padding: .5rem 1.2rem; margin-top: .5rem; }
  #out { white-space: pre-wrap; border: 1px solid #ccc; border-radius: 8px;
         padding: 1rem; margin-top: 1rem; min-height: 120px; }
</style>
</head>
<body>
<h1>Nova × MAX Engine(进程内推理 + SSE 流式)</h1>
<p>模型:Qwen2.5-0.5B-Instruct(float32, CPU)</p>
<textarea id="inp" placeholder="输入提示词...">The capital of France is</textarea>
<br>
<button onclick="go()">生成</button>
<div id="out"></div>
<script>
async function go() {
  const out = document.getElementById('out');
  out.textContent = '';
  const res = await fetch('/v1/chat', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({prompt: document.getElementById('inp').value, max_tokens: 96})
  });
  const reader = res.body.getReader();
  const dec = new TextDecoder();
  let buf = '';
  while (true) {
    const {done, value} = await reader.read();
    if (done) break;
    buf += dec.decode(value, {stream: true});
    const lines = buf.split('\\n');
    buf = lines.pop();
    for (const ln of lines) {
      const t = ln.trim();
      if (t.startsWith('data:')) out.textContent += t.slice(5).trim();
    }
  }
  out.textContent += '\\n[完成]';
}
</script>
</body>
</html>"""
    )
    return html(page)


def main() raises:
    var app = Nova()
    app.get("/", handle_index)
    app.post("/v1/chat", handle_chat)
    print("MAX Engine demo: http://127.0.0.1:8080/")
    app.run(host="127.0.0.1", port=8080)
